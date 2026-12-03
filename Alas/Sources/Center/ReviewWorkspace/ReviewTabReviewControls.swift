import SwiftUI

/// The reviewer a review tab's agent review runs with, and its labels.
@MainActor
struct ReviewTabReviewContext {
    let sessionID: ReviewSessionID
    let record: ReviewTabReviewRecord?
    let labeler: ReviewerLabeler
    let usesProjectReviewer: Bool
    /// What the reviewer menu offers.
    let agents: [AgentDefinition]
    let modelCatalog: ACPAgentModelCatalog
    /// Pin and hide for the reviewer's models.
    let modelCuration: @MainActor (String) -> ModelCurationControls

    init(sessionID: ReviewSessionID, worktree: Worktree, state: AppState) {
        self.sessionID = sessionID
        record = state.core.tabReviewer.record(for: sessionID)
        let project = state.projectsManager.projects.first(where: { $0.id == worktree.projectId })?.codeReview
        usesProjectReviewer = project?.reviewer != nil
        labeler = ReviewerLabeler(
            project: project,
            global: state.config.changes.codeReview,
            ownerAgentID: state.tabReviewFallbackAgentID(worktree: worktree),
            modelCatalog: state.acpModelCatalog,
            knownAgents: state.agentRegistry.agents
        )
        agents = RepositoryAgentMenuPolicy.acpAgents(from: state.enabledAgents(forProjectId: worktree.projectId))
        modelCatalog = state.acpModelCatalog
        modelCuration = { [state] in state.modelCurationControls(agentID: $0) }
    }

    /// The picker's entry for no override, naming where the reviewer comes from.
    var inheritLabel: String {
        "\(usesProjectReviewer ? "Project default" : "Settings default"): \(labeler.label(nil))"
    }
}

/// "Review with <reviewer>" in a review tab's header: the main part runs the
/// review, or stops it while it runs; the chevron picks the reviewer.
struct ReviewTabReviewButton: View {
    let context: ReviewTabReviewContext
    let start: () -> Void
    let stop: () -> Void
    let setReviewer: (ReviewerChoice?) -> Void

    @State private var pickingReviewer = false
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        HStack(spacing: scale.space[1]) {
            if context.record?.phase.isReviewing == true {
                AlasButton(title: "Stop", style: .normal, compact: true, action: stop)
            } else {
                AlasButton(
                    title: "Review with \(context.labeler.label(context.record?.reviewer))",
                    style: .normal, compact: true, action: start
                )
            }
            Button {
                pickingReviewer.toggle()
            } label: {
                Image(systemName: "chevron.down")
                    .font(scale.caption.font(weight: .semibold))
                    .foregroundColor(theme.color("fg-muted"))
                    .frame(width: 22, height: 24)
            }
            .buttonStyle(.plain)
            .help("Choose the reviewer")
            .accessibilityLabel("Choose the reviewer")
            .accessibilityIdentifier("review-tab-reviewer-picker")
            .popover(isPresented: $pickingReviewer, arrowEdge: .bottom) {
                AgentModelPicker(
                    choice: Binding(get: { context.record?.reviewer }, set: setReviewer),
                    allowsSameAsSession: true,
                    inheritLabel: context.inheritLabel,
                    agents: context.agents,
                    modelCatalog: context.modelCatalog,
                    picksReviewer: true,
                    modelCuration: context.modelCuration
                )
                .padding(scale.space[3])
            }
        }
        .accessibilityIdentifier("review-tab-review-button")
    }
}

/// "Codex · gpt-5.2" for a reviewer choice, resolved through the project and
/// Settings the way a review resolves it.
@MainActor
struct ReviewerLabeler {
    let project: ProjectCodeReviewSettings?
    let global: CodeReviewSettings
    /// What `.sameAsSession` resolves to; empty when unknown.
    let ownerAgentID: String
    let modelCatalog: ACPAgentModelCatalog
    let knownAgents: [AgentDefinition]

    /// "Codex"; "The reviewer" while the agent `.sameAsSession` means is unknown.
    func name(_ choice: ReviewerChoice?) -> String {
        let agentID = resolved(choice).agentID
        guard !agentID.isEmpty else { return "The reviewer" }
        return knownAgents.first(where: { $0.id == agentID })?.displayName ?? agentID
    }

    /// "Codex · gpt-5.2", or "Codex" for the agent's default model.
    func label(_ choice: ReviewerChoice?) -> String {
        let reviewer = resolved(choice)
        let name = name(choice)
        guard let modelID = reviewer.modelID else { return name }
        let model = modelCatalog.models(for: reviewer.agentID).first(where: { $0.id == modelID })?.name ?? modelID
        return "\(name) · \(model)"
    }

    private func resolved(_ choice: ReviewerChoice?) -> ResolvedReviewer {
        ReviewerResolver.resolve(ship: choice, project: project, global: global, ownerAgentID: ownerAgentID)
    }
}
