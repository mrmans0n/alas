import SwiftUI

struct ProviderReviewPublishConfirmationView: View {
    @Environment(\.designScale) private var scale
    let providerName: String
    let reviewIdentity: String
    let commentCount: Int
    /// "3 from Codex · 1 from you", next to the comment count.
    var authorBreakdown: String? = nil
    let unpublishableMessages: [String]
    let allowedDecisions: [ProviderReviewDecision]
    @Binding var selectedDecision: ProviderReviewDecision
    @Binding var summaryBody: String
    let isPublishing: Bool
    let errorMessage: String?
    let onCancel: () -> Void
    let onConfirm: () -> Void
    /// The host login it posts as, for a paired host's review.
    var account: String? = nil

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: scale.space[3]) {
            Text("Publish review")
                .font(.system(size: 15, weight: .semibold)) // design-literal: the one dialog title
                .foregroundColor(theme.color("fg"))

            Text("\(providerName) \(reviewIdentity)")
                .font(scale.meta.font(weight: .medium))
                .foregroundColor(theme.color("fg-muted"))

            if let account {
                Text("Posts as \(account), the host's \(providerName) login.")
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-muted"))
            }

            Picker("Decision", selection: $selectedDecision) {
                ForEach(allowedDecisions, id: \.self) { decision in
                    Text(decision.displayName).tag(decision)
                }
            }
            .pickerStyle(.segmented)
            .disabled(isPublishing)
            .accessibilityIdentifier("provider-review-publish-decision")
            .background(
                DiffReviewAccessibilityMarker(
                    identifier: "provider-review-publish-decisions",
                    label: allowedDecisions.map(\.displayName).joined(separator: ", ")
                )
            )

            Text(authorBreakdown.map { "\(commentCountText): \($0)" } ?? commentCountText)
                .font(scale.metaFont)
                .foregroundColor(theme.color("fg"))

            if selectedDecision.requiresSummaryBody {
                VStack(alignment: .leading, spacing: scale.space[2]) {
                    Text("Review summary")
                        .font(scale.meta.font(weight: .semibold))
                        .foregroundColor(theme.color("fg-muted"))
                    PairedTextEditor(
                        text: $summaryBody,
                        font: .systemFont(ofSize: 12),
                        textColor: NSColor(theme.color("fg")),
                        isEnabled: !isPublishing,
                        codeBlockStyle: .standard(
                            theme: theme,
                            baseFont: .systemFont(ofSize: 12),
                            baseColor: NSColor(theme.color("fg")),
                            monoSize: 12
                        )
                    )
                        .frame(minHeight: 72)
                        .padding(scale.space[2])
                        .background(theme.color("bg-0"))
                        .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
                        .overlay(
                            RoundedRectangle(cornerRadius: scale.radius.medium)
                                .stroke(theme.color("line"), lineWidth: 0.75)
                        )
                        .accessibilityIdentifier("provider-review-publish-summary")
                }
                .background(
                    DiffReviewAccessibilityMarker(
                        identifier: "provider-review-publish-summary",
                        label: "Review summary"
                    )
                )
            }

            if !unpublishableMessages.isEmpty {
                VStack(alignment: .leading, spacing: scale.space[1]) {
                    Text("Unable to publish")
                        .font(scale.meta.font(weight: .semibold))
                        .foregroundColor(theme.color("warn"))
                    ForEach(unpublishableMessages, id: \.self) { message in
                        Text(message)
                            .font(scale.metaFont)
                            .foregroundColor(theme.color("warn"))
                            .fixedSize(horizontal: false, vertical: true)
                            .background(
                                DiffReviewAccessibilityMarker(
                                    identifier: "provider-review-publish-unpublishable-\(message.stableAccessibilityIDComponent)",
                                    label: message
                                )
                            )
                    }
                }
                .padding(scale.space[2])
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.color("warn").opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
            }

            if let errorMessage, !errorMessage.isEmpty {
                Text(errorMessage)
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("del"))
                    .fixedSize(horizontal: false, vertical: true)
                    .background(
                        DiffReviewAccessibilityMarker(
                            identifier: "provider-review-publish-error",
                            label: errorMessage
                        )
                    )
            }

            HStack(spacing: scale.space[2]) {
                Spacer()
                Button("Cancel", action: onCancel)
                    .disabled(isPublishing)
                    .accessibilityIdentifier("provider-review-publish-cancel")
                Button(isPublishing ? "Publishing..." : "Publish", action: onConfirm)
                    .disabled(isConfirmDisabled)
                    .keyboardShortcut(.defaultAction)
                    .background(
                        ProviderReviewPublishPressMarker(
                            identifier: "provider-review-publish-confirm",
                            label: "Publish",
                            isEnabled: !isConfirmDisabled,
                            action: onConfirm
                        )
                    )
            }
        }
        .padding(scale.space[4])
        .frame(width: 420)
        .background(theme.color("bg-1"))
        .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
        .overlay(
            RoundedRectangle(cornerRadius: scale.radius.medium)
                .stroke(theme.color("line"), lineWidth: 0.75)
        )
        .accessibilityIdentifier("provider-review-publish-confirmation")
        .background(
            DiffReviewAccessibilityMarker(
                identifier: "provider-review-publish-confirmation",
                label: "Publish review \(providerName) \(reviewIdentity), \(commentCountText)"
            )
        )
    }

    private var commentCountText: String {
        "\(commentCount) \(commentCount == 1 ? "comment" : "comments")"
    }

    private var isConfirmDisabled: Bool {
        isPublishing
            || !allowedDecisions.contains(selectedDecision)
            || (commentCount == 0 && selectedDecision == .comment)
            || (selectedDecision.requiresSummaryBody && summaryBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}

private extension ProviderReviewDecision {
    var displayName: String {
        switch self {
        case .comment:
            "Comment"
        case .approve:
            "Approve"
        case .requestChanges:
            "Request changes"
        }
    }
}

private struct ProviderReviewPublishPressMarker: NSViewRepresentable {
    let identifier: String
    let label: String
    let isEnabled: Bool
    let action: () -> Void

    func makeNSView(context: Context) -> ProviderReviewPublishPressView {
        let view = ProviderReviewPublishPressView(frame: .zero)
        view.setAccessibilityIdentifier(identifier)
        view.setAccessibilityLabel(label)
        view.setAccessibilityRole(.button)
        view.setAccessibilityEnabled(isEnabled)
        view.isEnabled = isEnabled
        view.action = action
        return view
    }

    func updateNSView(_ view: ProviderReviewPublishPressView, context: Context) {
        view.setAccessibilityIdentifier(identifier)
        view.setAccessibilityLabel(label)
        view.setAccessibilityRole(.button)
        view.setAccessibilityEnabled(isEnabled)
        view.isEnabled = isEnabled
        view.action = action
    }
}

private final class ProviderReviewPublishPressView: NSView {
    var isEnabled = true
    var action: () -> Void = {}

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        action()
        return true
    }
}

private extension String {
    var stableAccessibilityIDComponent: String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return unicodeScalars
            .map { allowed.contains($0) ? Character($0).description : "-" }
            .joined()
    }
}
