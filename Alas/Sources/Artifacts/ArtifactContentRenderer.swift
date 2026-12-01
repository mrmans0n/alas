import AlasCore
import SwiftUI

/// A loaded artifact Version: its bytes and, for the kinds drawn from text,
/// the text, decoded once when the bytes load rather than on every render.
struct ArtifactContent: Equatable {
    let kind: ArtifactKind
    let data: Data
    /// The bytes as UTF-8 for HTML and Markdown; nil for every other kind.
    let text: String?

    init(kind: ArtifactKind, data: Data) {
        self.kind = kind
        self.data = data
        text = kind == .html || kind == .markdown ? String(decoding: data, as: UTF8.self) : nil
    }
}

/// An artifact Version drawn by kind: HTML in the visual aid sandbox,
/// Markdown as the transcript draws it, an image as an image, and any other
/// kind as its path and size. Shared by the artifact tab and the sheet a
/// paired Mac's artifact card opens.
struct ArtifactContentRenderer: View {
    let content: ArtifactContent
    /// Names the source and the image, and is what a kind without a preview shows.
    let path: String
    /// The Version's recorded size; the bytes' count when nil.
    var byteSize: Int? = nil
    /// HTML and Markdown as their highlighted source instead.
    var showsSource = false
    /// A new value rebuilds the HTML page.
    var pageID: AnyHashable? = nil
    let typography: ACPChatTypography

    @Environment(\.designScale) private var scale

    var body: some View {
        // Set for exactly the kinds that read it.
        let text = content.text ?? ""
        if showsSource && (content.kind == .html || content.kind == .markdown) {
            ScrollView {
                ACPSyntaxHighlightedText(text: text, sourcePath: path)
                    .padding(scale.space[4])
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            switch content.kind {
            case .html:
                ArtifactHTMLView(html: text, typography: typography)
                    .id(pageID)
            case .markdown:
                ScrollView {
                    ACPMarkdownText(raw: text, typography: typography)
                        .padding(scale.space[4])
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            case .image:
                if let info = ImagePreviewInfo(data: content.data) {
                    ImagePreviewBody(info: info, name: path)
                } else {
                    ContentUnavailableView("This image can't be shown.", systemImage: "photo")
                }
            case .other:
                ContentUnavailableView(
                    "No preview",
                    systemImage: "doc",
                    description: Text(
                        "\(path) · \(ByteCountFormatter.string(fromByteCount: Int64(byteSize ?? content.data.count), countStyle: .file))")
                )
            }
        }
    }
}
