import SwiftUI

/// The transcript row for one published artifact Version.
struct ACPArtifactCard: View {
    let reference: ACPArtifactReference
    /// Nil hides Open (a child or a peer transcript).
    var onOpen: (() -> Void)? = nil
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: iconName)
                .font(scale.meta.font(weight: .semibold))
                .foregroundStyle(theme.color("accent"))
                .frame(width: 18, height: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(reference.title)
                    .font(scale.meta.font(weight: .semibold))
                    .lineLimit(1)
                Text(detail)
                    .font(scale.metaFont)
                    .foregroundStyle(theme.color("fg-muted"))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if let onOpen {
                Button("Open", action: onOpen)
                    .controlSize(.small)
            }
        }
        .padding(scale.space[3])
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.color("bg-2").opacity(0.5))
        .clipShape(.rect(cornerRadius: scale.radius.medium))
    }

    private var iconName: String {
        switch reference.kind {
        case .html: "doc.richtext"
        case .markdown: "doc.text"
        case .image: "photo"
        case .other: "doc"
        }
    }

    private var kindName: String {
        switch reference.kind {
        case .html: "HTML"
        case .markdown: "Markdown"
        case .image: "Image"
        case .other: "File"
        }
    }

    private var detail: String {
        [
            kindName,
            "v\(reference.version)",
            ByteCountFormatter.string(fromByteCount: Int64(reference.byteSize), countStyle: .file),
        ].joined(separator: " · ")
    }
}
