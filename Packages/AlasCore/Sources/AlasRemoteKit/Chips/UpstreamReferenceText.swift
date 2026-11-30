import Foundation

/// Finds `#N` / `!N` references in prose. Pure UTF-16 scanning so ranges
/// line up with `NSAttributedString` storage.
public enum UpstreamReferenceText {
    public struct Match: Equatable, Sendable {
        public let range: NSRange
        public let reference: CodeHostReference

        public init(range: NSRange, reference: CodeHostReference) {
            self.range = range
            self.reference = reference
        }
    }

    private static let backtick: unichar = 0x60
    // Includes the backtick itself: an *unclosed* backtick run is literal
    // CommonMark text (see `codeRanges`), so it must still act as a boundary
    // for a reference that immediately follows it, e.g. "`#12".
    private static let leadingPunctuation = Set("([{\"'`".utf16)
    private static let trailingPunctuation = Set(".,;:!?)]}\"'`".utf16)

    public static func references(
        in text: String,
        host: CodeHostKind,
        precededBy: unichar? = nil,
        followedBy: unichar? = nil,
        unclosedRunsExtendToEnd: Bool = false
    ) -> [Match] {
        let string = text as NSString
        let length = string.length
        let code = codeRanges(in: string, unclosedRunsExtendToEnd: unclosedRunsExtendToEnd)
        var matches: [Match] = []
        var index = 0
        while index < length {
            guard let sigil = sigil(for: string.character(at: index), host: host) else {
                index += 1
                continue
            }
            let before: unichar? = index > 0 ? string.character(at: index - 1) : precededBy
            var end = index + 1
            while end < length, isASCIIDigit(string.character(at: end)) { end += 1 }
            let digitCount = end - index - 1
            let after: unichar? = end < length ? string.character(at: end) : followedBy
            if isLeadingBoundary(before),
               (1...9).contains(digitCount),
               string.character(at: index + 1) != 0x30, // no leading zero
               isTrailingBoundary(after),
               !code.contains(where: { NSLocationInRange(index, $0) }),
               let number = Int(string.substring(with: NSRange(location: index + 1, length: digitCount))) {
                matches.append(Match(
                    range: NSRange(location: index, length: end - index),
                    reference: CodeHostReference(sigil: sigil, number: number)
                ))
            }
            index = max(end, index + 1)
        }
        return matches
    }

    /// References chippable right now in the composer: every completed
    /// match, treating an unclosed fenced block as extending to the end of
    /// `text` (so an in-progress code block at the end of the message isn't
    /// chipped into), and skipping the token — if any — whose end sits
    /// exactly at `caret`, since the user may still be typing its digits.
    /// Shared by the late-resolution sweep (`chipUpstreamReferencesIfNeeded`)
    /// and by draft restore, which passes the end of the restored text as
    /// `caret` since a freshly restored draft has no real selection yet.
    /// A `nil` caret skips nothing: at send time the token is final.
    public static func chippableMatches(in text: String, host: CodeHostKind, caret: NSRange?) -> [Match] {
        references(in: text, host: host, unclosedRunsExtendToEnd: true)
            .filter { match in
                guard let caret else { return true }
                return !(caret.length == 0 && NSMaxRange(match.range) == caret.location)
            }
    }

    private static let urlCandidate = try! NSRegularExpression(pattern: #"https?://[^\s<>()\[\]{}"'`]+"#, options: [.caseInsensitive])
    private static let urlTrailingPunctuation = Set(".,;:!?".utf16)

    /// Exact PR / MR / issue URLs for `repository`, mapped to the
    /// reference they name: GitHub `/pull/N` and `/issues/N` to `#N`, GitLab
    /// `/-/merge_requests/N` to `!N` and `/-/issues/N` to `#N`. Anything
    /// more specific (extra path, query, fragment) stays a URL so the link
    /// to a file or comment isn't lost, as do other repositories' URLs and
    /// markdown link targets.
    public static func urlReferences(
        in text: String,
        repository: RemoteCodeHost,
        precededBy: unichar? = nil,
        followedBy: unichar? = nil
    ) -> [Match] {
        let string = text as NSString
        let code = codeRanges(in: string, unclosedRunsExtendToEnd: false)
        var matches: [Match] = []
        for result in urlCandidate.matches(in: text, range: NSRange(location: 0, length: string.length)) {
            var range = result.range
            while range.length > 0, urlTrailingPunctuation.contains(string.character(at: NSMaxRange(range) - 1)) {
                range.length -= 1
            }
            let before: unichar? = range.location > 0 ? string.character(at: range.location - 1) : precededBy
            let beforeThat: unichar? = range.location > 1 ? string.character(at: range.location - 2) : nil
            let after: unichar? = NSMaxRange(range) < string.length ? string.character(at: NSMaxRange(range)) : followedBy
            guard isLeadingBoundary(before),
                  !(before == 0x28 && beforeThat == 0x5D), // "](": a markdown link target
                  isTrailingBoundary(after),
                  !code.contains(where: { NSLocationInRange(range.location, $0) }),
                  let reference = reference(forURL: string.substring(with: range), repository: repository)
            else { continue }
            matches.append(Match(range: range, reference: reference))
        }
        return matches
    }

    private static func reference(forURL string: String, repository remote: RemoteCodeHost) -> CodeHostReference? {
        guard let components = URLComponents(string: string),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              components.host?.caseInsensitiveCompare(remote.host) == .orderedSame,
              components.query == nil, components.fragment == nil
        else { return nil }
        var path = components.path
        if path.hasSuffix("/") { path.removeLast() }
        let repoPath = remote.webURL.path
        guard path.lowercased().hasPrefix(repoPath.lowercased() + "/") else { return nil }
        let rest = path.dropFirst(repoPath.count + 1).split(separator: "/", omittingEmptySubsequences: false)
        let parsed: (sigil: CodeHostReference.Sigil, digits: Substring)? = switch (remote.kind, rest.count) {
        case (.github, 2) where rest[0] == "pull" || rest[0] == "issues": (.hash, rest[1])
        case (.gitlab, 3) where rest[0] == "-" && rest[1] == "merge_requests": (.bang, rest[2])
        case (.gitlab, 3) where rest[0] == "-" && rest[1] == "issues": (.hash, rest[2])
        default: nil
        }
        guard let parsed else { return nil }
        return CodeHostReference(spelling: "\(parsed.sigil.rawValue)\(parsed.digits)")
    }

    /// The token a single typed whitespace character completes. Chips form
    /// on whitespace only: intercepting punctuation would bypass the text
    /// view's delimiter pairing (a typed `)` skipping over an auto-inserted
    /// one). Punctuation typed between the digits and the caret is instead
    /// carried inside `replaceRange`, so the caller re-inserts it after the
    /// chip.
    public static func chipTarget(
        completingWith insertedText: String,
        at range: NSRange,
        in text: String,
        host: CodeHostKind
    ) -> (match: Match, replaceRange: NSRange)? {
        guard range.length == 0,
              insertedText.utf16.count == 1,
              let typed = insertedText.utf16.first,
              isWhitespace(typed)
        else { return nil }
        let string = text as NSString
        guard range.location <= string.length else { return nil }
        var tokenEnd = range.location
        while tokenEnd > 0, trailingPunctuation.contains(string.character(at: tokenEnd - 1)) { tokenEnd -= 1 }
        var digitsStart = tokenEnd
        while digitsStart > 0, isASCIIDigit(string.character(at: digitsStart - 1)) { digitsStart -= 1 }
        guard digitsStart > 0, digitsStart < tokenEnd else { return nil }
        let sigilIndex = digitsStart - 1
        let token = string.substring(with: NSRange(location: sigilIndex, length: tokenEnd - sigilIndex))
        let before: unichar? = sigilIndex > 0 ? string.character(at: sigilIndex - 1) : nil
        let after: unichar = tokenEnd < range.location ? string.character(at: tokenEnd) : typed
        guard let local = references(in: token, host: host, precededBy: before, followedBy: after).first,
              local.range == NSRange(location: 0, length: (token as NSString).length)
        else { return nil }
        let prefix = string.substring(to: range.location) as NSString
        guard !codeRanges(in: prefix, unclosedRunsExtendToEnd: true)
            .contains(where: { NSLocationInRange(sigilIndex, $0) })
        else { return nil }
        return (
            Match(range: NSRange(location: sigilIndex, length: local.range.length), reference: local.reference),
            NSRange(location: sigilIndex, length: range.location - sigilIndex)
        )
    }

    /// A reference the caret is typing, for the composer's `#`/`!` picker.
    /// `range` runs from the sigil to the end of the token, which can reach
    /// past the caret; `query` is what sits between the sigil and the caret.
    public struct ActiveToken: Equatable, Sendable {
        public let range: NSRange
        public let sigil: CodeHostReference.Sigil
        public let query: String

        public init(range: NSRange, sigil: CodeHostReference.Sigil, query: String) {
            self.range = range
            self.sigil = sigil
            self.query = query
        }
    }

    /// The `#…` (or on GitLab `!…`) token the caret is in: a sigil with a
    /// leading boundary, then letters, digits, `-` or `_` up to the caret,
    /// outside code. Digits search numbers and words search titles, so
    /// `#` alone, `#12` and `#auth` all qualify; `##` and `# ` do not.
    public static func activeToken(in text: NSString, caret: Int, host: CodeHostKind) -> ActiveToken? {
        guard caret > 0, caret <= text.length else { return nil }
        var queryStart = caret
        while queryStart > 0, isQueryCharacter(text.character(at: queryStart - 1)) { queryStart -= 1 }
        let sigilIndex = queryStart - 1
        guard sigilIndex >= 0, let sigil = sigil(for: text.character(at: sigilIndex), host: host),
              isLeadingBoundary(sigilIndex > 0 ? text.character(at: sigilIndex - 1) : nil)
        else { return nil }
        let prefix = text.substring(to: caret) as NSString
        guard !codeRanges(in: prefix, unclosedRunsExtendToEnd: true)
            .contains(where: { NSLocationInRange(sigilIndex, $0) })
        else { return nil }
        var end = caret
        while end < text.length, isQueryCharacter(text.character(at: end)) { end += 1 }
        return ActiveToken(
            range: NSRange(location: sigilIndex, length: end - sigilIndex),
            sigil: sigil,
            query: text.substring(with: NSRange(location: queryStart, length: caret - queryStart))
        )
    }

    private static func isQueryCharacter(_ character: unichar) -> Bool {
        guard character != 0x2D, character != 0x5F else { return true } // "-", "_"
        guard let scalar = Unicode.Scalar(character) else { return false }
        return CharacterSet.alphanumerics.contains(scalar)
    }

    /// Ranges enclosed by matching backtick runs. This covers inline code
    /// and fenced blocks alike, since a fence is a run of three closed by
    /// another run of three. An unclosed run is literal text in CommonMark,
    /// so it opens nothing, unless `unclosedRunsExtendToEnd`. The keystroke
    /// path sets that so a code span still being typed doesn't chip.
    public static func codeRanges(in text: NSString, unclosedRunsExtendToEnd: Bool) -> [NSRange] {
        let length = text.length
        var ranges: [NSRange] = []
        var index = 0
        while index < length {
            guard text.character(at: index) == backtick else {
                index += 1
                continue
            }
            let runEnd = endOfRun(in: text, from: index)
            let runLength = runEnd - index
            var probe = runEnd
            var closeEnd: Int?
            while probe < length {
                guard text.character(at: probe) == backtick else {
                    probe += 1
                    continue
                }
                let candidateEnd = endOfRun(in: text, from: probe)
                if candidateEnd - probe == runLength {
                    closeEnd = candidateEnd
                    break
                }
                probe = candidateEnd
            }
            if let closeEnd {
                ranges.append(NSRange(location: index, length: closeEnd - index))
                index = closeEnd
            } else if unclosedRunsExtendToEnd {
                ranges.append(NSRange(location: index, length: length - index))
                break
            } else {
                index = runEnd
            }
        }
        return ranges
    }

    private static func endOfRun(in text: NSString, from start: Int) -> Int {
        var end = start
        while end < text.length, text.character(at: end) == backtick { end += 1 }
        return end
    }

    private static func sigil(for character: unichar, host: CodeHostKind) -> CodeHostReference.Sigil? {
        switch character {
        case 0x23: return .hash // "#"
        case 0x21: return host == .gitlab ? .bang : nil // "!"
        default: return nil
        }
    }

    private static func isASCIIDigit(_ character: unichar) -> Bool {
        (0x30...0x39).contains(character)
    }

    private static func isWhitespace(_ character: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(character) else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    private static func isLeadingBoundary(_ character: unichar?) -> Bool {
        guard let character else { return true }
        return isWhitespace(character) || leadingPunctuation.contains(character)
    }

    private static func isTrailingBoundary(_ character: unichar?) -> Bool {
        guard let character else { return true }
        return isWhitespace(character) || trailingPunctuation.contains(character)
    }
}
