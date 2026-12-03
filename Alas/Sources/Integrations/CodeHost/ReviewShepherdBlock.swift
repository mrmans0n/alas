import SwiftUI

/// What the Changes review drawer shows about the PR shepherd. Built by
/// `ChangesTabView` from `AppState` so the drawer itself does no app lookups.
struct ReviewShepherdDrawerModel {
    struct Candidate: Identifiable, Equatable {
        let id: String
        let title: String
        let agentName: String?

        var menuTitle: String {
            agentName.map { "\(title) · \($0)" } ?? title
        }
    }

    /// What the drawer shows of a shepherd: the app's record, or a host's.
    struct Bound: Equatable {
        let autoFix: Bool
        let autoMerge: Bool
        let isTerminal: Bool
        let isResumable: Bool

        init(autoFix: Bool, autoMerge: Bool, isTerminal: Bool, isResumable: Bool) {
            self.autoFix = autoFix
            self.autoMerge = autoMerge
            self.isTerminal = isTerminal
            self.isResumable = isResumable
        }

        init(_ record: ShepherdRecord) {
            self.init(
                autoFix: record.autoFix, autoMerge: record.autoMerge,
                isTerminal: record.phase.isTerminal, isResumable: record.phase.isResumable
            )
        }
    }

    /// Nil when the open PR is not shepherded yet.
    let bound: Bound?
    let presentation: ShepherdPresentation
    /// Nil when the owning session is archived or no longer exists.
    let ownerTitle: String?
    let ownerAgent: AgentDefinition?
    /// Sessions that can take the PR, newest `updatedAt` first, excluding the owner.
    let candidates: [Candidate]
    let setAutoFix: @MainActor (Bool) -> Void
    let setAutoMerge: @MainActor (Bool) -> Void
    let jump: @MainActor () -> Void
    let stop: @MainActor () -> Void
    let resume: @MainActor () -> Void
    let shepherdWith: @MainActor (_ sessionID: String) -> Void
    /// Nil leaves "New session" out, as on a host the Mac can't start one for.
    let shepherdWithNewSession: (@MainActor () -> Void)?
    /// Reloads the worktree's recent sessions so the menus offer current ones.
    let refreshSessions: @MainActor () -> Void
    /// Review before push for the owning session; nil leaves its row out,
    /// as on a host.
    var reviewLever: ShipReviewLever? = nil
    /// The review line for the request's head.
    var review: ShipReviewLine? = nil
    var performReviewAction: @MainActor (ShipReviewLineAction) -> Void = { _ in }
}

/// Shepherd section inside the expanded review drawer, above the actions.
struct ReviewShepherdBlock: View {
    let model: ReviewShepherdDrawerModel
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let state = model.bound {
                bound(state)
            } else {
                unbound
            }
        }
        .padding(scale.space[2])
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: scale.radius.medium)
                .fill(theme.color("bg-2").opacity(0.48))
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("PR shepherd")
        .onAppear { model.refreshSessions() }
    }

    /// The owner and Jump live in `ReviewShepherdChip` in the collapsed row.
    @ViewBuilder
    private func bound(_ record: ReviewShepherdDrawerModel.Bound) -> some View {
        Text(model.presentation.phaseLine)
            .font(scale.metaFont)
            .foregroundColor(theme.color("fg-dim"))
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
        if let review = model.review {
            ShipReviewLineView(line: review, perform: model.performReviewAction)
        }

        if let lever = model.reviewLever {
            ShipReviewSwitchRow(lever: lever)
        }

        ShepherdSwitchRow(
            title: "Auto-fix",
            detail: "CI failures, conflicts and reviewer threads go back to the shepherding session",
            isOn: record.autoFix,
            isDisabled: record.isTerminal,
            set: model.setAutoFix
        )
        ShepherdSwitchRow(
            title: "Auto-merge",
            detail: "Squash-merge once checks, reviewers and the head are settled",
            isOn: record.autoMerge,
            isDisabled: record.isTerminal,
            set: model.setAutoMerge
        )

        HStack(spacing: 8) {
            if record.isResumable {
                ReviewShepherdActionButton(title: "Resume", systemImage: "play", help: "Watch again and reset the fix attempt count") {
                    model.resume()
                }
            }
            ReviewShepherdActionButton(title: "Stop shepherding", systemImage: "stop", help: "Stop watching. The PR stays open.") {
                model.stop()
            }
            Spacer(minLength: 0)
            if !record.isTerminal {
                ReviewShepherdSessionMenu(model: model, title: "Move to…", help: "Hand this PR to another session")
            }
        }
    }

    private var unbound: some View {
        HStack(spacing: 6) {
            Image(systemName: "pawprint")
                .font(scale.caption.font(weight: .semibold))
                .foregroundStyle(theme.color("fg-faint"))
            Text("Not shepherded")
                .font(scale.metaFont)
                .foregroundColor(theme.color("fg-dim"))
            Spacer(minLength: 6)
            ReviewShepherdSessionMenu(model: model, title: "Shepherd with…", help: "Have a session fix and merge this PR")
        }
    }
}

/// The switch and its description share a row. The optional reviewer menus
/// sit below so their labels can't squeeze the description into a narrow column.
struct ShepherdSwitchRow<Accessory: View>: View {
    let title: String
    let detail: String
    let isOn: Bool
    let isDisabled: Bool
    let set: @MainActor (Bool) -> Void
    let accessory: Accessory
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    init(
        title: String,
        detail: String,
        isOn: Bool,
        isDisabled: Bool,
        set: @escaping @MainActor (Bool) -> Void,
        @ViewBuilder accessory: () -> Accessory
    ) {
        self.title = title
        self.detail = detail
        self.isOn = isOn
        self.isDisabled = isDisabled
        self.set = set
        self.accessory = accessory()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: scale.space[1]) {
            HStack(spacing: scale.space[2]) {
                VStack(alignment: .leading, spacing: scale.space[0]) {
                    Text(title)
                        .font(scale.meta.font(weight: .medium))
                        .foregroundStyle(theme.color("fg"))
                    Text(detail)
                        .font(scale.caption.font(weight: .regular))
                        .foregroundStyle(theme.color("fg-muted"))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(isDisabled ? 0.5 : 1)
                Toggle(title, isOn: Binding(get: { isOn }, set: { set($0) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .disabled(isDisabled)
                    .accessibilityLabel(title)
                    .accessibilityHint(detail)
            }
            accessory
        }
        .help(detail)
    }
}

extension ShepherdSwitchRow where Accessory == EmptyView {
    init(title: String, detail: String, isOn: Bool, isDisabled: Bool, set: @escaping @MainActor (Bool) -> Void) {
        self.init(title: title, detail: detail, isOn: isOn, isDisabled: isDisabled, set: set) { EmptyView() }
    }
}

/// The "Review before push" switch with its reviewer menu, for one ship or
/// one shepherded request.
struct ShipReviewLever {
    let isOn: Bool
    /// Nil uses `inheritLabel`'s reviewer, from the project or Settings.
    let reviewer: ReviewerChoice?
    /// "Codex · gpt-5.2"
    let inheritLabel: String
    let agents: [AgentDefinition]
    let modelCatalog: ACPAgentModelCatalog
    /// "up to 3 rounds", "every fix too"
    let detail: String
    let isDisabled: Bool
    let setEnabled: @MainActor (Bool) -> Void
    let setReviewer: @MainActor (ReviewerChoice?) -> Void
    /// Pin and hide for the reviewer's models.
    var modelCuration: (@MainActor (String) -> ModelCurationControls)? = nil
}

/// The review before push row, shared by the Ship popovers and the Changes drawer.
struct ShipReviewSwitchRow: View {
    let lever: ShipReviewLever

    var body: some View {
        ShepherdSwitchRow(
            title: "Review before push",
            detail: lever.detail,
            isOn: lever.isOn,
            isDisabled: lever.isDisabled,
            set: lever.setEnabled
        ) {
            AgentModelPicker(
                choice: Binding(get: { lever.reviewer }, set: { lever.setReviewer($0) }),
                allowsSameAsSession: true,
                inheritLabel: lever.inheritLabel,
                agents: lever.agents,
                modelCatalog: lever.modelCatalog,
                picksReviewer: true,
                modelCuration: lever.modelCuration
            )
            .disabled(lever.isDisabled)
        }
    }
}

/// The review before push line for a shepherded head, with its links.
struct ShipReviewLineView: View {
    let line: ShipReviewLine
    let perform: @MainActor (ShipReviewLineAction) -> Void
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: scale.space[2]) {
            Image(systemName: symbol)
                .font(scale.caption.font(weight: .semibold))
                .foregroundStyle(theme.color(colorKey))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: scale.space[1]) {
                Text(line.text)
                    .font(scale.metaFont)
                    .foregroundStyle(theme.color("fg-dim"))
                    .fixedSize(horizontal: false, vertical: true)
                if !line.actions.isEmpty {
                    HStack(spacing: scale.space[3]) {
                        ForEach(line.actions, id: \.self) { action in
                            Button(action.title) { perform(action) }
                                .buttonStyle(.plain)
                                .foregroundStyle(theme.color("accent"))
                        }
                    }
                    .font(scale.meta.font(weight: .medium))
                }
            }
        }
    }

    private var symbol: String {
        switch line.tone {
        case .running: ShepherdBadgeState.reviewing.symbolName
        case .clean: "checkmark.seal.fill"
        case .findings: "exclamationmark.bubble.fill"
        case .stopped: ShepherdBadgeState.attention.symbolName
        }
    }

    private var colorKey: String {
        switch line.tone {
        case .running: "accent"
        case .clean: "add"
        case .findings: "warn"
        case .stopped: "del"
        }
    }
}

extension ShipReviewLineAction {
    var title: String {
        switch self {
        case .openSession: "Open session"
        case .openReview: "Open review"
        case .retry: "Retry"
        case .shipAnyway: "Ship anyway"
        case .sendToSession: "Send to session"
        case .allow: "Allow"
        case .reviewNow: "Review now"
        case .stop: "Stop"
        }
    }
}

/// The pick in the Changes tab's "Shepherd with" line. Tab state stores nil
/// until the user picks, which means the newest candidate.
enum ChangesShepherdChoice: Codable, Equatable {
    case noSession
    case session(String)

    /// The session to bind a created request to, given the candidates newest
    /// first. A picked session that is no longer offered falls back to the
    /// newest; with no candidates there is nothing to bind.
    static func sessionID(for choice: ChangesShepherdChoice?, candidateIDs: [String]) -> String? {
        switch choice {
        case .noSession:
            return nil
        case .session(let id) where candidateIDs.contains(id):
            return id
        case .session, nil:
            return candidateIDs.first
        }
    }
}

/// "Shepherd with [session ▾]" in the Draft PR and Draft commit tabs: the
/// request the tab creates is bound to the picked session, which then fixes
/// and merges it like a PR it opened itself. The tabs reload the sessions.
struct ChangesShepherdLine: View {
    /// Newest `updatedAt` first; the line is not shown without any.
    let candidates: [ReviewShepherdDrawerModel.Candidate]
    let selectedID: String?
    let reviewRequestLabel: String
    let isDisabled: Bool
    let select: (ChangesShepherdChoice) -> Void
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    private var selected: ReviewShepherdDrawerModel.Candidate? {
        candidates.first { $0.id == selectedID }
    }

    var body: some View {
        HStack(spacing: 6) {
            Toggle(isOn: Binding(
                get: { selectedID != nil },
                set: { on in select(on ? candidates.first.map { .session($0.id) } ?? .noSession : .noSession) }
            )) {
                Text("Shepherd with")
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-dim"))
            }
            .toggleStyle(.checkbox)
            .accessibilityLabel("Shepherd the \(reviewRequestLabel) after creating it")
            Menu {
                ForEach(candidates) { candidate in
                    Button(candidate.menuTitle) { select(.session(candidate.id)) }
                }
                Divider()
                Button("None") { select(.noSession) }
            } label: {
                Text(selected?.menuTitle ?? "None")
                    .font(scale.meta.font(weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.visible)
            .fixedSize()
            .accessibilityLabel("Shepherding session")
            .accessibilityValue(selected?.menuTitle ?? "None")
            Spacer(minLength: 0)
        }
        .disabled(isDisabled)
        .help("Once the \(reviewRequestLabel) is created, this session fixes CI failures, conflicts and reviewer threads, and can merge it")
    }
}

/// Sessions sorted by `updatedAt` (the history list sorts by
/// `lastOpenedAt`, so the order here is explicit), then "New session".
struct ReviewShepherdSessionMenu: View {
    @Environment(\.designScale) private var scale
    let model: ReviewShepherdDrawerModel
    let title: String
    let help: String

    var body: some View {
        Menu {
            ForEach(model.candidates) { candidate in
                Button(candidate.menuTitle) {
                    model.shepherdWith(candidate.id)
                }
            }
            if let newSession = model.shepherdWithNewSession {
                if !model.candidates.isEmpty {
                    Divider()
                }
                Button("New session", action: newSession)
            }
        } label: {
            Label(title, systemImage: "pawprint")
                .font(scale.meta.font(weight: .semibold))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .fixedSize()
        .help(help)
        .accessibilityLabel(title)
    }
}

struct ReviewShepherdActionButton: View {
    let title: String
    let systemImage: String
    let help: String
    let action: () -> Void
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(scale.glyphFont)
                Text(title)
                    .font(scale.meta.font(weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundColor(theme.color("fg-muted"))
            .padding(.horizontal, scale.space[2])
            .frame(height: 22)
            .background(theme.color("bg-3").opacity(0.72))
            .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
            .overlay(RoundedRectangle(cornerRadius: scale.radius.medium).strokeBorder(theme.color("line"), lineWidth: 0.75))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(help)
        .accessibilityLabel(title)
    }
}

/// The shepherd's chip in the review drawer's collapsed row, styled like the
/// status chips beside it. Names the owning session and jumps to it; while the
/// shepherd acts on the PR it shows the phase instead and runs the AI beam.
/// Shown only while a record exists.
struct ReviewShepherdChip: View {
    let model: ReviewShepherdDrawerModel
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        Group {
            if let ownerTitle = model.ownerTitle {
                Button(action: model.jump) {
                    chip(title: label(ownerTitle), color: theme.color("fg-faint"), textColor: theme.color("fg-dim")) {
                        if let agent = model.ownerAgent {
                            AgentLogoView(agent: agent, size: 11)
                        } else {
                            Image(systemName: "pawprint")
                                .font(scale.glyphFont)
                        }
                    }
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help("\(ownerLine(ownerTitle)). Click to focus the session.")
                .accessibilityLabel("PR shepherd \(ownerTitle)")
                .accessibilityHint("Focus the session that owns this PR")
            } else {
                Menu {
                    if model.bound?.isTerminal == false {
                        ForEach(model.candidates) { candidate in
                            Button(candidate.menuTitle) { model.shepherdWith(candidate.id) }
                        }
                        if let newSession = model.shepherdWithNewSession {
                            if !model.candidates.isEmpty {
                                Divider()
                            }
                            Button("New session", action: newSession)
                        }
                    }
                } label: {
                    chip(title: "Owner missing", color: theme.color("warn"), textColor: theme.color("warn")) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(scale.glyphFont)
                    }
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(model.bound?.isTerminal != false)
                .help("The session shepherding \(model.presentation.number ?? "this PR") was archived or no longer exists. Click to hand it to another session.")
                .accessibilityLabel("PR shepherd owner archived or missing")
            }
        }
        .aiBeam(isActive: model.presentation.badge.isActive)
        .accessibilityValue(model.presentation.tooltip)
        .onAppear { model.refreshSessions() }
    }

    private func chip<Leading: View>(
        title: String,
        color: Color,
        textColor: Color,
        @ViewBuilder leading: () -> Leading
    ) -> some View {
        HStack(spacing: 5) {
            leading()
                .foregroundStyle(textColor)
            Text(title)
                .font(scale.captionFont)
                .foregroundColor(textColor)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, scale.space[2])
        .frame(maxWidth: 160)
        .frame(height: 22)
        .background(RoundedRectangle(cornerRadius: scale.radius.medium).fill(color.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: scale.radius.medium).strokeBorder(color.opacity(0.2), lineWidth: 0.75))
        .contentShape(RoundedRectangle(cornerRadius: scale.radius.medium))
    }

    /// The session name, or the phase while the shepherd is acting on the PR.
    private func label(_ ownerTitle: String) -> String {
        guard model.presentation.badge.isActive else { return ownerTitle }
        let phase = model.presentation.phaseLine
        return phase.prefix(1).uppercased() + phase.dropFirst()
    }

    private func ownerLine(_ ownerTitle: String) -> String {
        let owner = [model.ownerAgent?.displayName, ownerTitle].compactMap { $0 }.joined(separator: " · ")
        let number = model.presentation.number.map { " \($0)" } ?? ""
        return "\(owner) is shepherding\(number) · \(model.presentation.phaseLine)"
    }
}
