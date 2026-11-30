import AlasCore

extension ArtifactKind {
    /// The SF Symbol an artifact of this kind shows next to its title.
    var iconName: String {
        switch self {
        case .html: "doc.richtext"
        case .markdown: "doc.text"
        case .image: "photo"
        case .other: "doc"
        }
    }

    var displayName: String {
        switch self {
        case .html: "HTML"
        case .markdown: "Markdown"
        case .image: "Image"
        case .other: "File"
        }
    }
}
