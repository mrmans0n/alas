import SwiftUI

/// The transcript row for one published artifact Version.
struct ACPArtifactCard: View {
    let reference: ACPArtifactReference
    /// Nil hides Open (a child, or a peer that does not send its artifacts).
    var onOpen: (() -> Void)? = nil
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: reference.kind.iconName)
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

    private var detail: String {
        [
            reference.kind.displayName,
            "v\(reference.version)",
            ByteCountFormatter.string(fromByteCount: Int64(reference.byteSize), countStyle: .file),
        ].joined(separator: " · ")
    }
}
