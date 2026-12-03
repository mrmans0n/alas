import SwiftUI
import AppKit

struct TerminalTabView: View {
    @Bindable var state: AppState
    let worktreeId: String
    let tabId: TabID
    var owner: SessionOwnerID? = nil
    var allowsPaneFocus: Bool = true
    var onStartupRecoveryReady: () -> Void = {}

    @Environment(\.theme) var theme

    var body: some View {
        VStack(spacing: 0) {
            if let tab = currentTab() {
                AgentHookInstallNudgeBanner(appState: state, terminalTab: tab)
                PaneNodeView(
                    state: state,
                    worktreeId: worktreeId,
                    tabId: tabId,
                    owner: owner,
                    node: tab.root,
                    focusedLeafId: tab.focusedLeafId,
                    allowsPaneFocus: allowsPaneFocus,
                    inSplit: false
                )
            } else {
                TerminalRecoverPlaceholder(state: state, worktreeId: worktreeId, tabId: tabId)
            }
        }
        .coordinateSpace(.named(tabCoordinateSpace))
        .onPreferenceChange(LeafFramesKey.self) { frames in
            state.terminalLeafFrames[tabId] = frames
        }
        .task(id: tabId) {
            if let owner {
                _ = try? await state.restoreTerminalTabIfNeededAsync(owner: owner, tabId: tabId)
            } else {
                _ = try? await state.restoreTerminalTabIfNeededAsync(worktreeId: worktreeId, tabId: tabId)
            }
            onStartupRecoveryReady()
        }
        .background {
            let material = state.config.terminal.backgroundMaterial
            if material == .none {
                theme.color("bg-0")
            } else {
                // Ghostty's default background is transparent in this mode;
                // the theme tint comes from this layer instead.
                SidebarMaterialBackground(
                    choice: material,
                    backgroundOpacity: state.config
                        .contentMaterialOverride(forThemeId: state.themeStore.current.id)
                        .terminalBackgroundOpacity
                )
            }
        }
    }

    private var tabCoordinateSpace: String { "alas-tab-\(tabId)" }

    private func currentTab() -> TerminalTabState? {
        let sourceTabs = owner.map { state.tabs.tabs(for: $0) } ?? state.tabs.tabs(forWorktree: worktreeId)
        return sourceTabs.first(where: { $0.id == tabId }).flatMap {
            if case .terminal(let s) = $0 { return s } else { return nil }
        }
    }
}

private struct PaneNodeView: View {
    @Bindable var state: AppState
    let worktreeId: String
    let tabId: TabID
    let owner: SessionOwnerID?
    let node: PaneNode
    let focusedLeafId: String
    let allowsPaneFocus: Bool
    let inSplit: Bool

    var body: some View {
        switch node {
        case .leaf(let leaf):
            PaneLeafView(
                state: state,
                worktreeId: worktreeId,
                tabId: tabId,
                owner: owner,
                leaf: leaf,
                isFocused: leaf.id == focusedLeafId && allowsPaneFocus,
                showFocusBorder: inSplit
            )
        case .split(let split):
            SplitContainer(
                state: state,
                worktreeId: worktreeId,
                tabId: tabId,
                owner: owner,
                split: split,
                focusedLeafId: focusedLeafId,
                allowsPaneFocus: allowsPaneFocus
            )
        }
    }
}

private struct PaneLeafView: View {
    @Bindable var state: AppState
    let worktreeId: String
    let tabId: TabID
    let owner: SessionOwnerID?
    let leaf: PaneLeaf
    let isFocused: Bool
    let showFocusBorder: Bool

    @Environment(\.theme) var theme
    @State private var paneSize = CGSize.zero

    var body: some View {
        let session = state.terminal.registry.session(for: leaf.id)
        Group {
            // Look up by leaf.id (the stable identity used as the registry
            // key and zmx session name). leaf.sessionId is mirrored to id
            // for new state and normalized on decode for legacy state, so
            // both happen to be equal — but `id` is the canonical identity.
            if let session {
                terminalPane(session.surface)
                    .onAppear {
                        wireCwdHandler(session: session)
                        wireOpenURLHandler(session: session)
                        wireTitleHandler(session: session, leafId: leaf.id)
                    }
            } else {
                Color.clear
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { paneSize = $0 }
        .overlay(
            Rectangle()
                .strokeBorder(
                    showFocusBorder && isFocused ? theme.color("accent") : Color.clear,
                    lineWidth: 1
                )
        )
        .overlay(alignment: .top) {
            let restoreSize = resizeAction(for: session?.surface)
            if let host = state._peerConsoleHost, let peer = host.controllers[leaf.id] {
                // The console host only knows the controller's name.
                PeerConsoleControlBanner(
                    peerName: peer, peerIcon: state.peerIcon(named: peer), onResize: restoreSize
                ) { host.reclaim(leaf.id) }
            } else if let restoreSize {
                Button("Resize to Pane", action: restoreSize)
                    .controlSize(.small)
                    .padding(6)
                    .background(theme.color("bg-3"), in: RoundedRectangle(cornerRadius: 6))
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if let owner {
                _ = state.tabs.setFocusedLeaf(owner: owner, tabId: tabId, leafId: leaf.id)
                state.acknowledgeFocusedSessionAttention(worktreeID: worktreeId, owner: owner, tabID: tabId)
            } else {
                _ = state.tabs.setFocusedLeaf(worktreeId: worktreeId, tabId: tabId, leafId: leaf.id)
                state.acknowledgeFocusedSessionAttention(worktreeID: worktreeId, tabID: tabId)
            }
        }
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: LeafFramesKey.self,
                    value: [leaf.id: geo.frame(in: .named("alas-tab-\(tabId)"))]
                )
            }
        )
    }

    private func terminalPane(_ surface: AlasGhostty.SurfaceView) -> some View {
        let extent = surface.peerViewport.extent
        let overflow = CGSize(
            width: max(0, (extent?.width ?? 0) - paneSize.width),
            height: max(0, (extent?.height ?? 0) - paneSize.height)
        )
        return Group {
            if let extent {
                ScrollView([.horizontal, .vertical]) {
                    GhosttyHost(surface: surface, isFocused: isFocused)
                        .frame(width: extent.width, height: extent.height)
                }
            } else {
                GhosttyHost(surface: surface, isFocused: isFocused)
            }
        }
        .onChange(of: overflow, initial: true) {
            surface.enclosingScrollAxes = (overflow.width > 0, overflow.height > 0)
        }
    }

    private func resizeAction(for surface: AlasGhostty.SurfaceView?) -> (() -> Void)? {
        guard let surface, surface.hasDifferentPeerGrid(in: paneSize) else { return nil }
        return { surface.restoreHostGrid(in: paneSize) }
    }

    private func wireCwdHandler(session: TerminalSession) {
        session.surface.cwdHandler = { [worktreeId, owner, tabId, leafId = leaf.id] url in
            // OSC 7 from a remote shell is a real path; keep lastCwd in the
            // worktree's virtual namespace.
            let cwd = state.worktree(withId: worktreeId)
                .map { RemotePath.virtualizing(url.path, like: $0.path.path) } ?? url.path
            if let owner {
                _ = state.tabs.setLeafCwd(owner: owner, tabId: tabId, leafId: leafId, cwd: cwd)
            } else {
                _ = state.tabs.setLeafCwd(
                    worktreeId: worktreeId, tabId: tabId, leafId: leafId, cwd: cwd
                )
            }
        }
    }

    private func wireOpenURLHandler(session: TerminalSession) {
        session.surface.openURLHandler = { [weak state, sessionId = session.id] rawURL in
            guard let state else { return false }
            return state.routeTerminalOpenURL(rawURL: rawURL, sessionId: sessionId)
        }
    }

    private func wireTitleHandler(session: TerminalSession, leafId: String) {
        session.surface.titleHandler = { [weak state] title in
            guard let state, !title.isEmpty else { return }
            guard state.config.terminal.syncTabTitleWithTerminalTitle else { return }
            state.tabs.setTerminalRuntimeTitle(leafId: leafId, title: title)
        }
    }
}

private struct SplitContainer: View {
    @Bindable var state: AppState
    let worktreeId: String
    let tabId: TabID
    let owner: SessionOwnerID?
    let split: PaneSplit
    let focusedLeafId: String
    let allowsPaneFocus: Bool

    @Environment(\.theme) var theme

    private let dividerThickness: CGFloat = 4
    @State private var isDividerHovering = false
    @State private var dragState = TerminalSplitDragState()

    var body: some View {
        GeometryReader { geo in
            let total: CGFloat = split.axis == .vertical ? geo.size.width : geo.size.height
            let usable = max(0, total - dividerThickness)
            let fraction = dragState.currentFraction ?? split.fraction
            let firstSize = max(20, usable * fraction)
            let secondSize = max(20, usable - firstSize)
            let totalForFraction = usable
            content(firstSize: firstSize, secondSize: secondSize, totalForFraction: totalForFraction)
        }
    }

    @ViewBuilder
    private func content(firstSize: CGFloat, secondSize: CGFloat, totalForFraction: CGFloat) -> some View {
        if split.axis == .vertical {
            HStack(spacing: 0) {
                PaneNodeView(state: state, worktreeId: worktreeId, tabId: tabId,
                             owner: owner,
                             node: split.children[0], focusedLeafId: focusedLeafId,
                             allowsPaneFocus: allowsPaneFocus, inSplit: true)
                    .frame(width: firstSize)
                    .clipped()
                dividerView(totalForFraction: totalForFraction)
                PaneNodeView(state: state, worktreeId: worktreeId, tabId: tabId,
                             owner: owner,
                             node: split.children[1], focusedLeafId: focusedLeafId,
                             allowsPaneFocus: allowsPaneFocus, inSplit: true)
                    .frame(width: secondSize)
                    .clipped()
            }
        } else {
            VStack(spacing: 0) {
                PaneNodeView(state: state, worktreeId: worktreeId, tabId: tabId,
                             owner: owner,
                             node: split.children[0], focusedLeafId: focusedLeafId,
                             allowsPaneFocus: allowsPaneFocus, inSplit: true)
                    .frame(height: firstSize)
                    .clipped()
                dividerView(totalForFraction: totalForFraction)
                PaneNodeView(state: state, worktreeId: worktreeId, tabId: tabId,
                             owner: owner,
                             node: split.children[1], focusedLeafId: focusedLeafId,
                             allowsPaneFocus: allowsPaneFocus, inSplit: true)
                    .frame(height: secondSize)
                    .clipped()
            }
        }
    }

    private func dividerView(totalForFraction: CGFloat) -> some View {
        let isVertical = split.axis == .vertical
        return Rectangle()
            .fill(theme.color("bg-3"))
            .frame(
                width: isVertical ? dividerThickness : nil,
                height: isVertical ? nil : dividerThickness
            )
            .contentShape(Rectangle())
            .onHover { nowHovering in
                guard nowHovering != isDividerHovering else { return }
                isDividerHovering = nowHovering
                if nowHovering {
                    if isVertical { NSCursor.resizeLeftRight.push() }
                    else          { NSCursor.resizeUpDown.push() }
                } else {
                    NSCursor.pop()
                }
            }
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        let delta: CGFloat = isVertical ? value.translation.width : value.translation.height
                        _ = dragState.changed(
                            persistedFraction: split.fraction,
                            translation: delta,
                            totalForFraction: totalForFraction
                        )
                    }
                    .onEnded { _ in
                        let finalFraction = dragState.ended(fallback: split.fraction)
                        if let owner {
                            _ = state.tabs.setSplitFraction(
                                owner: owner, tabId: tabId,
                                splitId: split.id, fraction: finalFraction
                            )
                        } else {
                            _ = state.tabs.setSplitFraction(
                                worktreeId: worktreeId, tabId: tabId,
                                splitId: split.id, fraction: finalFraction
                            )
                        }
                    }
            )
    }
}

struct TerminalSplitDragState {
    private var startFraction: Double?
    private(set) var currentFraction: Double?

    mutating func changed(
        persistedFraction: Double,
        translation: CGFloat,
        totalForFraction: CGFloat
    ) -> Double {
        let start = startFraction ?? Self.clamped(persistedFraction)
        startFraction = start

        guard totalForFraction > 0 else {
            currentFraction = start
            return start
        }

        let fraction = Self.clamped(start + Double(translation / totalForFraction))
        currentFraction = fraction
        return fraction
    }

    mutating func ended(fallback: Double) -> Double {
        let fraction = currentFraction ?? startFraction ?? Self.clamped(fallback)
        startFraction = nil
        currentFraction = nil
        return fraction
    }

    private static func clamped(_ fraction: Double) -> Double {
        max(0.1, min(0.9, fraction))
    }
}

private struct LeafFramesKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, b in b })
    }
}

private struct TerminalRecoverPlaceholder: View {
    @Environment(\.designScale) private var scale
    @Bindable var state: AppState
    let worktreeId: String
    let tabId: TabID
    @Environment(\.theme) var theme

    var body: some View {
        VStack(spacing: scale.space[3]) {
            Text("Terminal closed")
                .font(scale.bodyFont)
                .foregroundColor(theme.color("fg-muted"))
            AlasButton(title: "Open new terminal", style: .primary) {
                Task { _ = try? await state.restoreTerminalTabIfNeededAsync(worktreeId: worktreeId, tabId: tabId) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.color("bg-0"))
    }
}

/// Shown on the host while a paired Mac controls this console. Local input
/// is suppressed until the user reclaims it here or the peer releases it.
private struct PeerConsoleControlBanner: View {
    @Environment(\.designScale) private var scale
    let peerName: String
    let peerIcon: PeerIcon
    let onResize: (() -> Void)?
    let onReclaim: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: scale.space[2]) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .foregroundColor(theme.color("accent"))
            HStack(spacing: scale.space[1]) {
                PeerIconView(icon: peerIcon)
                Text("\(peerName) is controlling this console. Your typing is paused.")
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .foregroundColor(theme.color("fg"))
            Spacer(minLength: 0)
            if let onResize {
                Button("Resize to Pane", action: onResize)
                    .controlSize(.small)
            }
            Button("Reclaim", action: onReclaim)
                .controlSize(.small)
        }
        .font(scale.metaFont)
        .padding(.horizontal, scale.space[2])
        .padding(.vertical, scale.space[2])
        .background(theme.color("bg-3"))
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.color("line")).frame(height: 1)
        }
    }
}
