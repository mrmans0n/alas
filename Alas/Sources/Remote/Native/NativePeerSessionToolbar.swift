import SwiftUI

/// The peer session's toolbar: the session's MCP servers, goal and tasks as
/// the local `ACPToolbar` pills show them, read-only. Hidden when the host
/// sends none of them.
struct NativePeerSessionToolbar: View {
    let mcp: RemoteMCPStatus?
    let goal: RemoteSessionGoal?
    let plan: [ACPPlanItem]?
    let isTurnActive: Bool
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    /// Whether any pill has something to show.
    static func isEmpty(mcp: RemoteMCPStatus?, goal: RemoteSessionGoal?, plan: [ACPPlanItem]?) -> Bool {
        mcp == nil && goal == nil && ACPPlanPillState(items: plan, isTurnActive: false) == nil
    }

    var body: some View {
        if !Self.isEmpty(mcp: mcp, goal: goal, plan: plan) {
            HStack(spacing: scale.space[2]) {
                if let mcp { NativePeerMCPStatusPill(status: mcp) }
                if let goal {
                    ACPGoalPill(goal: ACPGoalState(
                        objective: goal.objective, status: goal.status, tokenBudget: goal.tokenBudget,
                        tokensUsed: goal.tokensUsed))
                }
                ACPPlanPillButton(items: plan, isTurnActive: isTurnActive)
                    .layoutPriority(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, scale.space[3])
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 38)
            .background(
                LinearGradient(
                    colors: [theme.color("bg-2").opacity(0.55), theme.color("bg-2").opacity(0.35)],
                    startPoint: .top, endPoint: .bottom
                )
            )
            .overlay(alignment: .bottom) {
                Rectangle().fill(theme.color("line")).frame(height: 0.5)
            }
        }
    }
}

/// A peer session's MCP pill: the local pill's look, listing the servers the
/// host requested or skipped. The host's settings are not changed from here.
private struct NativePeerMCPStatusPill: View {
    let status: RemoteMCPStatus
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var popoverOpen = false
    @State private var hovering = false

    private var isLit: Bool { hovering || popoverOpen }
    private var tint: Color { theme.color(status.needsAttention ? "warn" : "accent") }

    var body: some View {
        Button {
            popoverOpen.toggle()
        } label: {
            HStack(spacing: scale.space[1]) {
                Image(systemName: "server.rack")
                    .font(scale.meta.font(weight: .medium))
                Text("MCP \(status.requested)")
                    .font(scale.caption.font(weight: .semibold))
                if status.needsAttention {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(scale.glyphFont)
                }
            }
            .foregroundStyle(tint)
            .padding(.horizontal, scale.space[2])
            .frame(height: 24)
            .background(tint.opacity(isLit ? 0.22 : 0.10))
            .clipShape(RoundedRectangle(cornerRadius: scale.radius.small, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: scale.radius.small, style: .continuous)
                    .strokeBorder(tint.opacity(isLit ? 0.5 : 0.28), lineWidth: 0.5)
            }
        }
        .buttonStyle(.toolbarControl)
        .onHover { hovering = $0 }
        .help(Self.summary(status))
        .accessibilityLabel(Self.summary(status))
        .popover(isPresented: $popoverOpen, arrowEdge: .top) { popover }
    }

    static func summary(_ status: RemoteMCPStatus) -> String {
        status.skipped > 0
            ? "MCP: \(status.requested) requested, \(status.skipped) skipped"
            : "MCP: \(status.requested) requested"
    }

    private var popover: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("MCP servers")
                    .font(scale.meta.font(weight: .semibold))
                    .foregroundStyle(theme.color("fg"))
                Spacer()
                Text(Self.summary(status).replacingOccurrences(of: "MCP: ", with: ""))
                    .font(scale.caption.font(weight: .medium))
                    .foregroundStyle(theme.color("fg-muted"))
            }
            .padding(.horizontal, scale.space[3])
            .padding(.vertical, scale.space[2])
            if let warning = status.warning {
                HStack(alignment: .top, spacing: scale.space[2]) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(scale.caption.font(weight: .semibold))
                    Text(warning)
                        .font(scale.metaFont)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(theme.color("warn"))
                .padding(.horizontal, scale.space[3])
                .padding(.vertical, scale.space[2])
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.color("warn").opacity(0.10))
            }
            Divider()
            ForEach(Array(status.servers.enumerated()), id: \.offset) { _, server in
                HStack(spacing: scale.space[2]) {
                    Image(systemName: server.requested ? "checkmark.circle.fill" : "minus.circle")
                        .font(scale.caption.font(weight: .semibold))
                        .foregroundStyle(theme.color(server.requested ? "accent" : "warn"))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(server.name)
                            .font(scale.meta.font(weight: .medium))
                            .foregroundStyle(theme.color("fg"))
                        Text("\(server.transport) · \(server.detail)")
                            .font(scale.captionFont)
                            .foregroundStyle(theme.color("fg-muted"))
                            .lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, scale.space[3])
                .padding(.vertical, scale.space[1])
            }
        }
        .padding(.bottom, scale.space[2])
        .frame(width: 320)
    }
}
