import SwiftUI

/// An HTML artifact drawn in the visual aid sandbox, sharing its page budget.
struct ArtifactHTMLView: View {
    let html: String
    var typography: ACPChatTypography = .default

    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var page: VisualAidWebPage?
    @State private var slot = UUID()
    @State private var evicted = false

    private var layoutVariables: [String: String] {
        VisualAidWebPolicy.layoutVariables(fontFamily: typography.fontFamily, fontSize: typography.paragraphSize)
    }

    var body: some View {
        surface
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear(perform: open)
            .onDisappear(perform: close)
            .onChange(of: theme) { page?.applyTheme(theme, layoutVariables: layoutVariables) }
            .onChange(of: typography) { page?.applyTheme(theme, layoutVariables: layoutVariables) }
    }

    @ViewBuilder private var surface: some View {
        if let page {
            switch page.status {
            case .sandboxFailed:
                placeholder("Couldn't set up the page's sandbox")
            case .stopped(let canReload):
                placeholder("Page stopped", button: canReload ? ("Reload", { page.reload() }) : nil)
            case .loading, .ready:
                VisualAidWebSurface(webView: page.webView)
            }
        } else {
            placeholder(evicted ? "Page paused to save memory" : "Page not loaded", button: ("Show page", open))
        }
    }

    private func placeholder(_ text: String, button: (String, () -> Void)? = nil) -> some View {
        VStack(spacing: scale.space[2]) {
            Text(text).foregroundStyle(theme.color("fg-muted"))
            if let button {
                Button(button.0, action: button.1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func open() {
        guard page == nil else { return }
        // A fragment gets the card frame's themed body. A full document has no
        // frame, so the page is drawn over the tab's theme background instead
        // of WebKit's white, where `--alas-text` would be unreadable in a dark theme.
        let presentation: ACPVisualAid.Presentation = RemoteVisualAidWebPolicy.isFullDocument(html) ? .embedded : .card
        page = VisualAidWebPage(
            visualID: UUID(), html: html, theme: theme, layoutVariables: layoutVariables,
            locksNetworkAfterLoad: false, presentation: presentation)
        evicted = false
        let pageBinding = $page
        let evictedBinding = $evicted
        VisualAidPageBudget.shared.admit(slot) {
            pageBinding.wrappedValue?.close()
            pageBinding.wrappedValue = nil
            evictedBinding.wrappedValue = true
        }
    }

    private func close() {
        page?.close()
        page = nil
        VisualAidPageBudget.shared.release(slot)
    }
}
