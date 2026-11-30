import Foundation

/// What a published file is, which decides how the tab draws it.
public enum ArtifactKind: String, Codable, Sendable, CaseIterable {
    case html, markdown, image, other

    /// A kind this build does not know reads back as `.other`.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ArtifactKind(rawValue: raw) ?? .other
    }
}

/// The transcript row for one published Version. It holds no content.
public struct ACPArtifactReference: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    /// Relative to the Artifacts Folder.
    public let path: String
    public let version: Int
    public let title: String
    public let kind: ArtifactKind
    public let byteSize: Int
    public let publishedAt: Date
    /// The agent's id for the `artifact_publish` tool call, when the call named one.
    public let toolCallId: String?

    public init(
        id: UUID, path: String, version: Int, title: String, kind: ArtifactKind,
        byteSize: Int, publishedAt: Date, toolCallId: String? = nil
    ) {
        self.id = id
        self.path = path
        self.version = version
        self.title = title
        self.kind = kind
        self.byteSize = byteSize
        self.publishedAt = publishedAt
        self.toolCallId = toolCallId
    }

    public func withID(_ id: UUID) -> ACPArtifactReference {
        ACPArtifactReference(
            id: id, path: path, version: version, title: title, kind: kind,
            byteSize: byteSize, publishedAt: publishedAt, toolCallId: toolCallId)
    }

    /// One line for `session_read`/`session_search`: "artifact: <title> (v<N>, <path>)".
    public var transcriptSummary: String {
        "artifact: \(title) (v\(version), \(path))"
    }

    /// What a client without the row kind shows: "Artifact: <title> (v<N>)".
    public var fallbackText: String {
        "Artifact: \(title) (v\(version))"
    }
}
