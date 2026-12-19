import SwiftUI

/// Compact task control in the ACP toolbar. It surfaces the current plan
/// and opens the full checklist in a popover.
///
/// Observes `ACPTranscript` directly rather than `ACPSession` so the pill
/// re-renders when only the plan changes (`apply(.plan)` mutates
/// `transcript.messages` only; `ACPSession` does not forward
/// `transcript.objectWillChange`).
struct ACPPlanPill: View {
    @ObservedObject var transcript: ACPTranscript

    var body: some View {
        ACPPlanPillButton(
            items: transcript.currentPlan,
            isTurnActive: transcript.streamingState == .sending || transcript.streamingState == .streaming)
    }
}

/// The task pill for a plan, wherever it comes from: a local transcript or a
/// peer session's.
struct ACPPlanPillButton: View {
    @Environment(\.designScale) private var scale
    let items: [ACPPlanItem]?
    let isTurnActive: Bool
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var popoverOpen = false
    @State private var hovering = false

    /// Lit while the pointer is over the pill or its popover is up, so the
    /// trigger stays visibly tied to the surface it opened.
    private var isLit: Bool { hovering || popoverOpen }

    var body: some View {
        Group {
            if let state = ACPPlanPillState(items: items, isTurnActive: isTurnActive) {
                pill(state: state)
            }
        }
        .onChange(of: items) { _, items in
            popoverOpen = ACPPlanPillState.popoverOpenAfterPlanChange(
                wasOpen: popoverOpen,
                items: items
            )
        }
    }

    @ViewBuilder
    private func pill(state: ACPPlanPillState) -> some View {
        Button {
            popoverOpen.toggle()
        } label: {
            HStack(spacing: scale.space[1]) {
                Text("Tasks")
                    .font(scale.caption.font(weight: .semibold))
                Text(state.progressText)
                    .font(scale.caption.font(weight: .semibold, design: .monospaced))
                Text("·")
                    .font(scale.caption.font(weight: .semibold))
                    .foregroundStyle(theme.color("fg-faint"))
                Text(state.currentStep)
                    .font(scale.captionFont)
                    .foregroundStyle(theme.color("fg"))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 220, alignment: .leading)
            }
            .foregroundStyle(theme.color("accent"))
            .padding(.horizontal, scale.space[2])
            .frame(minWidth: 300, alignment: .leading)
            .frame(height: 24)
            .background(theme.color("accent").opacity(isLit ? 0.22 : 0.10))
            .clipShape(RoundedRectangle(cornerRadius: scale.radius.small, style: .continuous))
            .overlay {
                taskOutline(state: state)
            }
        }
        .buttonStyle(.toolbarControl)
        .onHover { hovering = $0 }
        .help(state.accessibilityLabel)
        .accessibilityLabel(state.accessibilityLabel)
        .popover(isPresented: $popoverOpen, arrowEdge: .top) {
            if let items, !items.isEmpty {
                ACPPlanChecklist(items: items, isTurnActive: isTurnActive)
                    .frame(width: 320)
            }
        }
    }

    @ViewBuilder
    private func taskOutline(state: ACPPlanPillState) -> some View {
        let shape = RoundedRectangle(cornerRadius: scale.radius.small, style: .continuous)
        shape
            .strokeBorder(
                theme.color("accent").opacity(isLit ? 0.55 : (state.isAnimating ? 0.48 : 0.28)),
                lineWidth: state.isAnimating ? 0.75 : 0.5
            )

        if state.outlineIsAnimated(reduceMotion: reduceMotion) {
            TimelineView(.animation) { context in
                let cycleSeconds = 1.8
                let phase = context.date.timeIntervalSinceReferenceDate
                    .truncatingRemainder(dividingBy: cycleSeconds) / cycleSeconds
                shape
                    .strokeBorder(travelingGradient(phase: phase), lineWidth: 1.25)
            }
        }
    }

    private func travelingGradient(phase: Double) -> AngularGradient {
        let start = Angle.degrees(phase * 360)
        return AngularGradient(
            stops: [
                .init(color: .clear, location: 0.00),
                .init(color: .clear, location: 0.72),
                .init(color: theme.color("accent").opacity(0.20), location: 0.80),
                .init(color: theme.color("accent").opacity(0.65), location: 0.90),
                .init(color: theme.color("accent"), location: 0.97),
                .init(color: .clear, location: 1.00)
            ],
            center: .center,
            startAngle: start,
            endAngle: start + .degrees(360)
        )
    }
}
