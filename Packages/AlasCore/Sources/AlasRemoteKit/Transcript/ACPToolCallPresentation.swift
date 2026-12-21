import Foundation

public struct ACPToolCallPresentation: Equatable, Sendable {
    public enum Style: Equatable, Sendable {
        case generic
        case webSearch
        case image
        case mcp
        case review
    }

    public let label: String
    public let iconSystemName: String
    public let style: Style

    /// A `visual_show` call: the rule `resolve` labels "Visual aid". The call's
    /// content and raw input carry the visual's HTML.
    public static func isVisualShow(_ toolCall: ACPToolCall) -> Bool {
        namesAlasTool("visual_show", toolCall)
    }

    /// The same match for fields that arrive outside a `ToolCall`, such as a
    /// permission request's tool call. A stable tool name decides on its own
    /// (any component of it may be the tool). The title is only consulted when
    /// the adapter sent no name, and then only its leading word counts, so an
    /// ordinary call whose title merely mentions `visual_show` (`rg visual_show
    /// Alas/`) is not mistaken for the visual tool.
    public static func isVisualShow(name: String?, title: String?) -> Bool {
        namesAlasTool("visual_show", name: name, title: title)
    }

    /// The child session a completed Alas `session_new` call started, MCP tool
    /// or `alas session new` CLI: the `sessionId` of the JSON line Alas
    /// replied with. Nil for any other call, or one that did not start a child.
    public static func delegatedChildSessionId(_ toolCall: ACPToolCall) -> String? {
        guard toolCall.status == "completed",
              namesAlasTool("session_new", toolCall) || mentions("alas session new", in: toolCall.title)
        else { return nil }
        return sessionId(in: toolCall.content) ?? toolCall.mcpResultText.flatMap(sessionId(in:))
    }

    /// Plain byte search: a transcript asks this of every shell command it shows.
    private static func mentions(_ phrase: String, in text: String) -> Bool {
        let phrase = Array(phrase.utf8)
        var text = text
        return text.withUTF8 { bytes in
            guard bytes.count >= phrase.count else { return false }
            return (0...(bytes.count - phrase.count)).contains { start in
                bytes[start] == phrase[0] && bytes[start..<(start + phrase.count)].elementsEqual(phrase)
            }
        }
    }

    private static func sessionId(in text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix("{") {
            if let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
               let id = object["sessionId"] as? String, !id.isEmpty {
                return id
            }
        }
        return nil
    }

    /// An MCP call whose tool the adapter named in its raw input is decided by
    /// that name alone; any other call by its name or title.
    private static func namesAlasTool(_ tool: String, _ toolCall: ACPToolCall) -> Bool {
        if let mcpTool = toolCall.mcpTool { return mcpTool == tool }
        return namesAlasTool(tool, name: toolCall.nonEmptyName, title: toolCall.title)
    }

    private static func namesAlasTool(_ tool: String, name: String?, title: String?) -> Bool {
        // Asked of every tool call on each transcript update, and a title can
        // be a whole shell script: read only the name or the title's first word.
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedName.isEmpty { return namesTool(tool, in: trimmedName) }
        return titleLeadsWithTool(tool, title ?? "")
    }

    private static func isToolNameCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "_")
    }

    private static func isToolNameComponent(_ component: Substring, tool: String) -> Bool {
        component == tool || component.hasSuffix("__" + tool)
    }

    /// True when a token of `text` is exactly `tool` or an MCP-qualified
    /// `…__tool`. Tokens split on every character outside `[a-z0-9_]`, so
    /// `alas.visual_show` matches while `visual_showcase` and `visual_show_backup` do not.
    private static func namesTool(_ tool: String, in text: String) -> Bool {
        text.lowercased()
            .split(whereSeparator: { !isToolNameCharacter($0) })
            .contains { isToolNameComponent($0, tool: tool) }
    }

    /// True when the title's first word is a qualified tool name, with or
    /// without trailing call syntax: `alas.visual_show`, `mcp__alas__visual_show`,
    /// `alas.visual_show({…})`. The qualifier may be separated by `.`, `/`, `:` or `-`.
    private static func titleLeadsWithTool(_ tool: String, _ title: String) -> Bool {
        let word = title.drop(while: \.isWhitespace)
            .prefix { !$0.isWhitespace }
            .lowercased()
        let qualified = word.prefix { isToolNameCharacter($0) || ".:/-".contains($0) }
        guard let last = qualified.split(whereSeparator: { ".:/-".contains($0) }).last else { return false }
        return isToolNameComponent(last, tool: tool)
    }

    public static func resolve(_ toolCall: ACPToolCall) -> ACPToolCallPresentation {
        // Only how the title starts matters, and it can be a whole shell script.
        let lowerTitle = toolCall.title.drop(while: \.isWhitespace).prefix(32)
            .lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = toolCall.kind?.lowercased()
        let name = toolCall.nonEmptyName

        if kind == "search" {
            if lowerTitle.hasPrefix("web search") {
                return .init(label: "Web Search", iconSystemName: "globe", style: .webSearch)
            }
            if lowerTitle.hasPrefix("open page") {
                return .init(label: "Opened Page", iconSystemName: "safari", style: .webSearch)
            }
            if lowerTitle.hasPrefix("find in page") {
                return .init(label: "Find", iconSystemName: "text.magnifyingglass", style: .webSearch)
            }
        }

        if lowerTitle.hasPrefix("image generation"),
           toolCall.hasImageAsset || rawOutputLooksLikeImageResult(toolCall.rawOutput) {
            return .init(label: "Image", iconSystemName: "photo", style: .image)
        }

        if name == "view_image" || (kind == "read" && toolCall.referencesImage) {
            return .init(label: "Viewed Image", iconSystemName: "photo.on.rectangle", style: .image)
        }

        if isVisualShow(toolCall) {
            return .init(label: "Visual aid", iconSystemName: "rectangle.on.rectangle", style: .mcp)
        }

        if toolCall.isMCPToolCall || name?.hasPrefix("mcp__") == true
            || lowerTitle.hasPrefix("mcp.") || lowerTitle.hasPrefix("mcp__") {
            return .init(
                label: "MCP",
                iconSystemName: "point.3.connected.trianglepath.dotted",
                style: .mcp
            )
        }

        // A subagent's row is a "think" call whose id names the child
        // (`ACPSubagentRowDescriptor.toolCallId`); a peer gets no metadata to tell it by.
        if toolCall.toolCallId.hasPrefix("subagent:") {
            return .init(label: "Subagent", iconSystemName: "person.2", style: .generic)
        }

        if kind == "think" || lowerTitle == "guardian review" {
            return .init(label: "Review", iconSystemName: "checkmark.shield", style: .review)
        }

        // Stable tool identifiers (ACP 1.22+) take priority over the
        // kind/title heuristics below: they're the SDK/adapter's own tool
        // names and don't drift when a title is reformatted. Adapters that
        // omit `name` (nil here) fall straight through unchanged.
        switch name {
        case "Bash", "exec_command", "write_stdin":
            return .init(label: "Ran", iconSystemName: "terminal", style: .generic)
        case "Edit", "MultiEdit", "Write":
            return .init(label: "Edit", iconSystemName: "pencil", style: .generic)
        case "Read":
            return .init(label: "Read", iconSystemName: "doc.text", style: .generic)
        default:
            break
        }

        switch kind {
        case "read":
            return .init(label: "Read", iconSystemName: "doc.text", style: .generic)
        case "search":
            return .init(label: "Searched", iconSystemName: "magnifyingglass", style: .generic)
        case "execute", "run":
            return .init(label: "Ran", iconSystemName: "terminal", style: .generic)
        case "edit":
            return .init(label: "Edit", iconSystemName: "pencil", style: .generic)
        default:
            return .init(label: toolCall.kind?.capitalized ?? "Tool", iconSystemName: "gearshape", style: .generic)
        }
    }

    /// What a one-line row names after the verb: the title without a
    /// leading copy of the verb, or the first location when the title adds
    /// nothing.
    public static func target(for toolCall: ACPToolCall, label: String) -> String? {
        let title = toolCall.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = label.lowercased() + " "
        let stripped = title.prefix(prefix.count).lowercased() == prefix ? String(title.dropFirst(prefix.count)) : title
        let target = stripped.trimmingCharacters(in: .whitespaces)
        if !target.isEmpty, target.prefix(label.count + 1).lowercased() != label.lowercased() { return target }
        return toolCall.locations.first { !$0.isEmpty }
    }

    private static func rawOutputLooksLikeImageResult(_ rawOutput: String?) -> Bool {
        guard let rawOutput else { return false }
        let lower = rawOutput.lowercased()
        return lower.contains("\"type\":\"image\"")
            || lower.contains("\"type\": \"image\"")
            || lower.contains("\"mimetype\":\"image/")
            || lower.contains("\"mimetype\": \"image/")
            || lower.contains("\"mime_type\":\"image/")
            || lower.contains("\"mime_type\": \"image/")
            || lower.contains("\"b64_json\"")
            || lower.contains("\"revised_prompt\"")
            || lower.contains("data:image/")
    }

    public init(label: String, iconSystemName: String, style: Style) {
        self.label = label
        self.iconSystemName = iconSystemName
        self.style = style
    }
}

private extension ACPToolCall {
    var hasImageAsset: Bool {
        assets.contains { $0.isImageReference }
    }

    var referencesImage: Bool {
        hasImageAsset
            || imagePath(title)
            || locations.contains(where: imagePath)
    }

    var isMCPToolCall: Bool {
        guard let root = metadataObject(metadata) else { return false }
        return boolValue(root["is_mcp_tool_call"]) == true
    }

    /// The tool `recordMCPTool(rawInput:)` kept for this call.
    var mcpTool: String? {
        metadataObject(metadataObject(metadata)?[mcpToolMetadataKey])?["tool"]?.value as? String
    }

    /// The text of the MCP result in `rawOutput`, `{result: {content: […]}, error}`.
    /// Codex reports an MCP call's result only there, with no `content`.
    var mcpResultText: String? {
        guard mcpTool != nil, let rawOutput,
              let object = try? JSONSerialization.jsonObject(with: Data(rawOutput.utf8)) as? [String: Any],
              let blocks = (object["result"] as? [String: Any])?["content"] as? [[String: Any]]
        else { return nil }
        return blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
    }
}

private let mcpToolMetadataKey = "mcpTool"

extension ACPToolCall {
    /// Keeps the server and tool of an MCP call from its raw input, which is
    /// where Codex names them: `{server, tool, arguments}`, with
    /// `_meta.is_mcp_tool_call`. Its title is display text whose form changed
    /// in codex-acp 2.13, from `mcp.<server>.<tool>` to `<server>: <tool>`.
    /// The stored `rawInput` is a bounded preview whose sorted keys put the
    /// server and tool after the arguments, so a large call, such as a visual
    /// with its HTML, would lose them. Call it after merging the update's
    /// metadata, which carries the MCP marker.
    public mutating func recordMCPTool(rawInput: AnyCodable?) {
        guard let input = metadataObject(rawInput), mcpTool == nil, isMCPToolCall,
              let server = input["server"]?.value as? String,
              let tool = input["tool"]?.value as? String
        else { return }
        var root = metadataObject(metadata) ?? [:]
        root[mcpToolMetadataKey] = AnyCodable(["server": AnyCodable(server), "tool": AnyCodable(tool)])
        metadata = AnyCodable(root)
    }
}

private extension ACPToolCallAsset {
    var isImageReference: Bool {
        kind == .image
            || mimeType?.lowercased().hasPrefix("image/") == true
            || uri.map(imagePath) == true
            || name.map(imagePath) == true
    }
}

/// One exact patch as a tool or approval card shows it.
public struct ACPToolCallDiffSection: Equatable, Identifiable, Sendable {
    public enum Label: String, Sendable { case proposed = "Proposed", written = "Written" }
    public enum Body: Equatable, Sendable { case hunks(ParsedDiff), unavailable }

    /// The diff's index in the tool call's `diffs`.
    public let id: Int
    public let label: Label
    /// Relative to the worktree when the file is under it, else as sent.
    public let path: String
    /// The old name, displayed like `path`, when the patch renames the file.
    public let renamedFrom: String?
    public let change: GitFilePatch.Change?
    public let added: Int
    public let removed: Int
    public let body: Body

    /// What the header says about the file besides its path: "new file",
    /// "deleted" or "renamed from <old>"; nil for an edit in place.
    public var changeNote: String? {
        switch change {
        case .added: "new file"
        case .deleted: "deleted"
        case .renamed: renamedFrom.map { "renamed from \($0)" }
        case .modified, nil: nil
        }
    }

    public init(
        id: Int, label: Label, path: String, renamedFrom: String?, change: GitFilePatch.Change?,
        added: Int, removed: Int, body: Body
    ) {
        self.id = id
        self.label = label
        self.path = path
        self.renamedFrom = renamedFrom
        self.change = change
        self.added = added
        self.removed = removed
        self.body = body
    }
}

extension ACPToolCallPresentation {
    /// The sections a card draws for `diffs`, one per diff, in order. A
    /// section is `.written` only for a tool-call patch on a completed call;
    /// a started, failed or rejected call and every approval preview show
    /// `.proposed`. An invalid diff shows `.unavailable` with no counts.
    public static func diffSections(
        _ diffs: [ACPToolCallDiff], status: String, worktreeRoot: String?
    ) -> [ACPToolCallDiffSection] {
        diffs.enumerated().map { index, diff in
            let label: ACPToolCallDiffSection.Label =
                diff.source == .toolCall && status == "completed" ? .written : .proposed
            let path = displayPath(diff.path, worktreeRoot: worktreeRoot)
            guard let file = diff.parsed() else {
                return ACPToolCallDiffSection(
                    id: index, label: label, path: path, renamedFrom: nil, change: nil,
                    added: 0, removed: 0, body: .unavailable)
            }
            // Header names drop the path's leading slash; restore it so the
            // old name relativizes like the block path.
            let renamedFrom = file.change == .renamed ? file.oldPath.map { oldPath in
                displayPath(diff.path.hasPrefix("/") ? "/" + oldPath : oldPath, worktreeRoot: worktreeRoot)
            } : nil
            return ACPToolCallDiffSection(
                id: index, label: label, path: path, renamedFrom: renamedFrom, change: file.change,
                added: file.added, removed: file.removed, body: .hunks(file.diff))
        }
    }

    /// Whether a card that draws `diffs` as sections must also draw the
    /// flattened `content`: true when the content has parts the patches do
    /// not account for, such as a standard diff, text, or a fallback block
    /// (an approved Claude edit whose final patch could not be built, or one
    /// file of a Codex change). Content that is exactly the patches' own
    /// flattened text, or empty, is covered by the sections.
    public static func showsContent(_ content: String, alongside diffs: [ACPToolCallDiff]) -> Bool {
        guard !content.isEmpty else { return false }
        return content != diffs.map(\.flattenedText).joined(separator: "\n")
    }

    static func displayPath(_ path: String, worktreeRoot: String?) -> String {
        guard let worktreeRoot else { return path }
        var root = worktreeRoot
        while root.count > 1, root.hasSuffix("/") { root.removeLast() }
        let prefix = root + "/"
        guard root != "/", path.hasPrefix(prefix), path.count > prefix.count else { return path }
        return String(path.dropFirst(prefix.count))
    }
}
