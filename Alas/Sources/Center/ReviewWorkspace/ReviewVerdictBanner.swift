import SwiftUI

/// What the banner says about the review a verdict came from: a ship round
/// or a review tab's agent review.
struct ReviewVerdictContext {
    let reviewerLabel: String
    /// "reviewed a1b2c3d · round 2 of 3"; the banner adds the time.
    let metaPrefix: String
    /// "Sent to <owner> session", when a ship round's findings went to the owner.
    var note: String? = nil
    /// Nil hides Review again.
    var reviewAgain: ReviewAgainEmphasis? = nil
    var canShipAnyway = false
    var reviewerSessionLive = false

    var hasActions: Bool {
        note != nil || reviewAgain != nil || canShipAnyway || reviewerSessionLive
    }
}

enum ReviewAgainEmphasis {
    case normal
    /// The reviewed revision is no longer what the tab shows.
    case primary
}

struct ReviewVerdictBannerActions {
    var reviewAgain: () -> Void = {}
    var shipAnyway: () -> Void = {}
    var openReviewerSession: () -> Void = {}
}

/// Sits under the review pane header for any session with a verdict.
struct ReviewVerdictBanner: View {
    let verdict: ReviewSessionVerdict
    let context: ReviewVerdictContext?
    var actions = ReviewVerdictBannerActions()
    var now: () -> Date = Date.init

    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        VStack(alignment: .leading, spacing: scale.space[2]) {
            HStack(spacing: scale.space[2]) {
                chip
                if let context, !context.reviewerLabel.isEmpty {
                    Text(context.reviewerLabel)
                        .font(scale.meta.font(weight: .medium))
                        .foregroundColor(theme.color("fg"))
                        .lineLimit(1)
                }
                Text(metaLine)
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-muted"))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            if !verdict.summary.isEmpty {
                DiffReviewInlineFeedbackMarkdown.view(verdict.summary)
                    .foregroundColor(theme.color("fg"))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let context, context.hasActions {
                actionRow(context)
            }
        }
        .padding(.horizontal, scale.space[4])
        .padding(.vertical, scale.space[2])
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.color("bg-2"))
    }

    private var chip: some View {
        Text(verdict.verdict.displayLabel)
            .font(scale.caption.font(weight: .semibold))
            .padding(.horizontal, scale.space[1])
            .padding(.vertical, scale.space[0])
            .background(tone.opacity(0.16))
            .foregroundColor(tone)
            .clipShape(RoundedRectangle(cornerRadius: scale.radius.small))
    }

    private var tone: Color {
        switch verdict.verdict {
        case .approve: theme.color("add")
        case .requestChanges: theme.color("warn")
        case .comment: theme.color("fg-muted")
        }
    }

    private var metaLine: String {
        let time = relativeTime(verdict.reviewedAt, now: now())
        guard let context else { return time }
        return "\(context.metaPrefix) · \(time)"
    }

    @ViewBuilder
    private func actionRow(_ context: ReviewVerdictContext) -> some View {
        HStack(spacing: scale.space[2]) {
            if let note = context.note {
                Text(note)
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-muted"))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if let reviewAgain = context.reviewAgain {
                AlasButton(
                    title: "Review again", style: reviewAgain == .primary ? .primary : .normal,
                    compact: true, action: actions.reviewAgain
                )
            }
            if context.canShipAnyway {
                AlasButton(title: "Ship anyway", style: .normal, compact: true, action: actions.shipAnyway)
            }
            if context.reviewerSessionLive {
                AlasButton(title: "Open reviewer session", style: .subtle, compact: true, action: actions.openReviewerSession)
            }
        }
    }
}
