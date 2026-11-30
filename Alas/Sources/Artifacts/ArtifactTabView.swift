import AlasCore
import AppKit
import SwiftUI

/// A published artifact in a center tab, at the picked Version or the latest one.
struct ArtifactTabView: View {
    let state: AppState
    let tab: ArtifactTabState

    var body: some View {
        let library = state.host.artifacts.library(forOwnerKey: tab.ownerKey)
        if !library.isLoaded {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let artifact = library.artifact(path: tab.path) {
            ArtifactContentView(
                state: state, tab: tab, library: library, artifact: artifact,
                typography: ACPChatTypography(
                    fontFamily: state.config.agents.chatFontFamily,
                    fontSize: state.config.agents.chatFontSize
                ))
        } else {
            // A card mirrored from another instance can name an artifact this
            // library has not read yet.
            ArtifactUnavailableView()
                .task(id: tab.path) { await library.reload() }
        }
    }
}

private struct ArtifactContentView: View {
    let state: AppState
    let tab: ArtifactTabState
    let library: ArtifactLibrary
    let artifact: Artifact
    let typography: ACPChatTypography

    @Environment(\.designScale) private var scale
    @State private var showsSource = false
    @State private var content: Data?
    @State private var loadFailed = false

    private struct ContentKey: Hashable {
        let path: String
        let version: Int
    }

    var body: some View {
        if let number = tab.version, number > artifact.latest.number {
            // Published by another instance (a mirrored session's card) after
            // this library last read its index: read it again.
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .task(id: number) { await library.reload() }
        } else if let number = tab.version, artifact.version(number) == nil {
            ContentUnavailableView {
                Label("Version no longer kept", systemImage: "doc.richtext")
            } description: {
                Text("Alas keeps the newest 20 versions of an artifact.")
            } actions: {
                Button("Show latest") { setVersion(nil) }
            }
        } else {
            let shown = tab.version.flatMap(artifact.version) ?? artifact.latest
            VStack(spacing: 0) {
                header
                Divider()
                shownContent(shown)
            }
            .task(id: ContentKey(path: tab.path, version: shown.number)) {
                content = nil
                loadFailed = false
                do {
                    let data = try await library.data(path: tab.path, version: shown.number)
                    // A superseded load must not overwrite the Version picked since.
                    guard !Task.isCancelled else { return }
                    content = data
                } catch {
                    guard !Task.isCancelled else { return }
                    loadFailed = true
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: scale.space[3]) {
            Text(artifact.title)
                .fontWeight(.semibold)
                .lineLimit(1)
            Spacer()
            Picker("Version", selection: Binding(get: { tab.version }, set: { setVersion($0) })) {
                Text("Latest (v\(artifact.latest.number))").tag(Int?.none)
                ForEach(artifact.versions.reversed()) { version in
                    Text("v\(version.number) · \(version.publishedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened)))")
                        .tag(Int?.some(version.number))
                }
            }
            .labelsHidden()
            .fixedSize()
            if artifact.kind == .html || artifact.kind == .markdown {
                Toggle("Source", isOn: $showsSource)
                    .toggleStyle(.button)
            }
        }
        .padding(.horizontal, scale.space[3])
        .padding(.vertical, scale.space[2])
    }

    @ViewBuilder private func shownContent(_ shown: ArtifactVersion) -> some View {
        if loadFailed {
            ArtifactUnavailableView()
        } else if let content {
            let text = String(decoding: content, as: UTF8.self)
            if showsSource && (artifact.kind == .html || artifact.kind == .markdown) {
                ScrollView {
                    ACPSyntaxHighlightedText(text: text, sourcePath: tab.path)
                        .padding(scale.space[4])
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                switch artifact.kind {
                case .html:
                    ArtifactHTMLView(html: text, typography: typography)
                        .id(shown.sha256)
                case .markdown:
                    ScrollView {
                        ACPMarkdownText(raw: text, typography: typography)
                            .padding(scale.space[4])
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .image:
                    if let info = ImagePreviewInfo(data: content) {
                        ImagePreviewBody(info: info, name: tab.path)
                    } else {
                        ContentUnavailableView("This image can't be shown.", systemImage: "photo")
                    }
                case .other:
                    ContentUnavailableView(
                        "No preview",
                        systemImage: "doc",
                        description: Text(
                            "\(tab.path) · \(ByteCountFormatter.string(fromByteCount: Int64(shown.byteSize), countStyle: .file))")
                    )
                }
            }
        } else {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func setVersion(_ version: Int?) {
        state.tabs.setArtifactVersion(ownerKey: tab.ownerKey, tabId: tab.id, version: version)
    }
}

private struct ArtifactUnavailableView: View {
    var body: some View {
        ContentUnavailableView(
            "Artifact unavailable",
            systemImage: "doc.richtext",
            description: Text("This artifact is no longer in the store.")
        )
    }
}
