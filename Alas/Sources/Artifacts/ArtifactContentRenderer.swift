import AlasCore
import SwiftUI

/// An artifact Version's bytes drawn by kind: HTML in the visual aid sandbox,
/// Markdown as the transcript draws it, an image as an image, and any other
/// kind as its path and size. Shared by the artifact tab and the sheet a
/// paired Mac's artifact card opens.
struct ArtifactContentRenderer: View {
    let kind: ArtifactKind
    let content: Data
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
        let text = String(decoding: content, as: UTF8.self)
        if showsSource && (kind == .html || kind == .markdown) {
            ScrollView {
                ACPSyntaxHighlightedText(text: text, sourcePath: path)
                    .padding(scale.space[4])
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            switch kind {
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
                if let info = ImagePreviewInfo(data: content) {
                    ImagePreviewBody(info: info, name: path)
                } else {
                    ContentUnavailableView("This image can't be shown.", systemImage: "photo")
                }
            case .other:
                ContentUnavailableView(
                    "No preview",
                    systemImage: "doc",
                    description: Text(
                        "\(path) · \(ByteCountFormatter.string(fromByteCount: Int64(byteSize ?? content.count), countStyle: .file))")
                )
            }
        }
    }
}
