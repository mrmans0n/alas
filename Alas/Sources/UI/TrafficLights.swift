import SwiftUI
import AppKit

struct TrafficLights: View {
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Dot(color: .red,    hovering: hovering, symbol: "xmark")     { closeWindow() }
            Dot(color: .yellow, hovering: hovering, symbol: "minus")     { miniaturizeWindow() }
            Dot(color: .green,  hovering: hovering, symbol: "arrow.up.left.and.arrow.down.right") { zoomWindow() }
        }
        .onHover { hovering = $0 }
    }

    private func currentWindow() -> NSWindow? {
        NSApp.keyWindow ?? NSApp.windows.first
    }
    private func closeWindow()       { currentWindow()?.performClose(nil) }
    private func miniaturizeWindow() { currentWindow()?.miniaturize(nil) }
    private func zoomWindow() {
        guard let window = currentWindow() else { return }
        switch ZoomButtonAction.resolve(
            isFullScreen: window.styleMask.contains(.fullScreen),
            canEnterFullScreen: ZoomButtonAction.canEnterFullScreen(window),
            optionPressed: NSEvent.modifierFlags.contains(.option)
        ) {
        case .toggleFullScreen: window.toggleFullScreen(nil)
        case .zoom: window.performZoom(nil)
        }
    }

    private struct Dot: View {
        let color: Color
        let hovering: Bool
        let symbol: String
        let action: () -> Void
        var body: some View {
            Button(action: action) {
                ZStack {
                    Circle()
                        .fill(color)
                        .overlay(Circle().strokeBorder(.black.opacity(0.25), lineWidth: 0.5))
                        .frame(width: 12, height: 12)
                    if hovering {
                        Image(systemName: symbol)
                            .font(.system(size: 7, weight: .bold)) // design-literal: matches system traffic lights
                            .foregroundColor(.black.opacity(0.6))
                    }
                }
            }
            .buttonStyle(.plain)
        }
    }
}

/// What a click on the green traffic light does, matching the native button:
/// full screen by default, Option-click zooms, and a window that cannot go
/// full screen zooms instead.
enum ZoomButtonAction: Equatable {
    case toggleFullScreen
    case zoom

    static func resolve(isFullScreen: Bool, canEnterFullScreen: Bool, optionPressed: Bool) -> ZoomButtonAction {
        if isFullScreen { return .toggleFullScreen }
        return canEnterFullScreen && !optionPressed ? .toggleFullScreen : .zoom
    }

    /// AppKit makes a resizable window full-screen capable unless its
    /// collection behavior opts it out or marks it auxiliary.
    static func canEnterFullScreen(_ window: NSWindow) -> Bool {
        let behavior = window.collectionBehavior
        if behavior.contains(.fullScreenNone) || behavior.contains(.fullScreenAuxiliary) { return false }
        return behavior.contains(.fullScreenPrimary) || window.styleMask.contains(.resizable)
    }
}
