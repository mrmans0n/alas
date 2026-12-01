import AlasRemoteKit
import SwiftUI

/// The transcript row for one published artifact Version, as the Mac's `ACPArtifactCard`: title, kind,
/// Version and size. It opens the viewer only when the host serves `readArtifact`.
struct ArtifactCard: View {
    let reference: ACPArtifactReference
    let session: TranscriptSession?
    /// The Version tapped, so an open viewer keeps it when the row is republished.
    @State private var viewing: ACPArtifactReference?

    var body: some View {
        if let session, session.supportsArtifacts {
            Button { viewing = reference } label: { label(opens: true) }
                .buttonStyle(.plain)
                .accessibilityHint("Opens the artifact")
                .fullScreenCover(item: $viewing) { shown in
                    ArtifactViewer(reference: shown, session: session)
                }
        } else {
            label(opens: false)
        }
    }

    private func label(opens: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: reference.kind.iconName)
                .font(.body.weight(.semibold))
                .foregroundStyle(.tint)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(reference.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(reference.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if opens {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
        .card()
        .accessibilityElement(children: .combine)
    }
}

/// One artifact Version full screen: HTML in the visual-aid sandbox, Markdown as the transcript draws it,
/// an image in the image viewer, any other kind as its title and size. Its bytes live while it is open.
struct ArtifactViewer: View {
    let reference: ACPArtifactReference
    let session: TranscriptSession
    @Environment(\.dismiss) private var dismiss

    private var load: TranscriptSession.ArtifactLoad? {
        session.artifacts[TranscriptSession.ArtifactVersion(reference)]
    }

    var body: some View {
        // One view across the image swap, so its appear and disappear run once for the viewer.
        ZStack {
            if case .loaded(.image(let image)) = load {
                TranscriptImageViewer(image: image, label: reference.title)
            } else {
                NavigationStack {
                    content
                        .navigationTitle(reference.title)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Close") { dismiss() }
                            }
                        }
                }
            }
        }
        .onAppear { session.openArtifact(reference) }
        .onDisappear {
            session.closeArtifact(reference)
            MarkdownBlockCache.shared.remove(ids: [markdownID])
        }
    }

    /// Keys the Markdown's opened `<details>` sections while the viewer is open.
    private var markdownID: String { "artifact:\(reference.path):\(reference.version)" }

    @ViewBuilder private var content: some View {
        switch load {
        case nil, .loading:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded(.html(let html)):
            ArtifactHTMLPage(reference: reference, html: html)
        case .loaded(.markdown(let blocks)):
            ScrollView {
                AgentMarkdown(id: markdownID, text: "", session: session, sectionBlocks: blocks)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
        case .loaded(.image), .loaded(.file):
            message(reference.detail, detail: "This kind of artifact opens on the Mac.")
        case .unavailable(.tooLarge, let byteSize):
            let size = ByteCountFormatter.string(fromByteCount: Int64(byteSize ?? reference.byteSize), countStyle: .file)
            message("Too large to open here", detail: "This Version is \(size). Open it on the Mac.")
        case .unavailable(.notFound, _):
            message("No longer available", detail: "\(session.hostName) no longer keeps this Version.")
        case .unavailable(.unreadable, _):
            message("Couldn't open this artifact", detail: "\(session.hostName) couldn't read it.")
        }
    }

    private func message(_ title: String, detail: String) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: reference.kind.iconName)
        } description: {
            Text(detail)
        }
    }
}

/// An HTML artifact under the non-question visual-aid policy: scripts run, HTTPS resources load, no
/// network calls, links open in Safari. A full document draws over the screen as the Mac's artifact tab
/// draws it; a fragment sits in the visual-aid frame.
private struct ArtifactHTMLPage: View {
    let reference: ACPArtifactReference
    let html: String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var failure: VisualAidPage.Failure?
    @State private var generation = 0

    var body: some View {
        switch failure {
        case .blocked:
            notice("Blocked: it tried to leave the page.")
        case .sandbox:
            notice("Couldn't set up the artifact's sandbox.")
        case .stopped:
            ContentUnavailableView {
                Label("Artifact stopped", systemImage: reference.kind.iconName)
            } actions: {
                Button("Reload") {
                    failure = nil
                    generation += 1
                }
            }
        case nil:
            VisualAidWebView(
                visual: visual,
                themeVariables: VisualAidWebView.themeVariables(UITraitCollection { traits in
                    traits.userInterfaceStyle = colorScheme == .dark ? .dark : .light
                    traits.preferredContentSizeCategory = UIContentSizeCategory(dynamicTypeSize)
                }),
                selected: [],
                linksEnabled: RemoteVisualAidWebPolicy.allowsExternalLinks(hasQuestion: false, answer: nil),
                onHeight: { _ in },
                onChoice: { _ in },
                onFailure: { failure = $0 })
                .id(generation)
                .accessibilityLabel(reference.title)
        }
    }

    private var visual: ACPVisualAid {
        ACPVisualAid(
            id: reference.id, title: reference.title, html: html, question: nil,
            presentation: RemoteVisualAidWebPolicy.isFullDocument(html) ? .embedded : .card,
            createdAt: reference.publishedAt)
    }

    private func notice(_ text: String) -> some View {
        ContentUnavailableView(text, systemImage: reference.kind.iconName)
    }
}

private extension ACPArtifactReference {
    /// "HTML · v3 · 12 KB", as the Mac's card.
    var detail: String {
        [
            kind.displayName,
            "v\(version)",
            ByteCountFormatter.string(fromByteCount: Int64(byteSize), countStyle: .file),
        ].joined(separator: " · ")
    }
}

/// As the Mac's `ArtifactKind+Display`.
private extension ArtifactKind {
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
