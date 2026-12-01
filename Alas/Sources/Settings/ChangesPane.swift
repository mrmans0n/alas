import SwiftUI

struct ChangesPane: View {
    @Environment(\.designScale) private var scale
    @Bindable var state: AppState
    @Environment(\.theme) var theme
    @Environment(\.openWindow) private var openWindow
    @State private var ggInstall = HomebrewInstallController.gg()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Changes").font(SettingsPaneStyle.titleFont)
                Text("AI-generated commit messages and merge-conflict resolution.")
                    .font(scale.metaFont).foregroundColor(theme.color("fg-dim"))
                    .padding(.bottom, scale.space[3])

                SettingsGroup(title: "Comparison base") {
                    SettingsRow(
                        name: "Compare commits against",
                        desc: comparisonModeDescription
                    ) {
                        Picker("", selection: state.bind(\.changes.comparisonMode)) {
                            Text("Auto").tag(AppConfig.Changes.ChangesComparisonMode.auto)
                            Text("Branch upstream").tag(AppConfig.Changes.ChangesComparisonMode.branchUpstream)
                            Text("Manual").tag(AppConfig.Changes.ChangesComparisonMode.manual)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                }

                SettingsGroup(title: "Commit message") {
                    SettingsRow(name: "Agent",
                                desc: "Used for commit messages, review handoffs, and conflict resolution. Automatic uses the first available agent.") {
                        toolPicker
                    }
                    SettingsRow(name: "Prompt",
                                desc: "Instructions sent to the CLI. The staged diff is appended on stdin.") {
                        promptEditorRow(
                            windowId: "commit-prompt-editor",
                            currentValue: state.config.changes.prompt,
                            defaultValue: AppConfig.defaultCommitPrompt
                        )
                    }
                }

                SettingsGroup(title: "Review requests") {
                    SettingsRow(
                        name: "Prompt",
                        desc: "Used by the sparkle button in the draft PR tab. The committed branch diff is appended on stdin."
                    ) {
                        promptEditorRow(
                            windowId: "review-request-prompt-editor",
                            currentValue: state.config.changes.reviewRequestPrompt,
                            defaultValue: AppConfig.defaultReviewRequestPrompt
                        )
                    }
                }

                SettingsGroup(title: "Code review") {
                    SettingsRow(
                        name: "Reviewer",
                        desc: "Agent and model that review shipped branches before Alas pushes them. A project can override it, and each ship can change it from the Ship button."
                    ) {
                        reviewerPicker
                    }
                    SettingsRow(
                        name: "Prompt",
                        desc: "What every review looks for. Project instructions and .alas/code-review.md are added after it."
                    ) {
                        promptEditorRow(
                            windowId: "code-review-prompt-editor",
                            currentValue: state.config.changes.codeReview.prompt,
                            defaultValue: CodeReviewSettings.defaultPrompt
                        )
                    }
                }

                SettingsGroup(title: "PR shepherd") {
                    SettingsRow(
                        name: "Review before pushing",
                        desc: "Review each push Ship makes with the reviewer above. Findings open in the review pane; with Auto-fix on they go back to the session that owns the branch. Each ship can change this from the Ship button or the review drawer."
                    ) {
                        Toggle("", isOn: state.bind(\.changes.shepherd.reviewBeforePush))
                            .toggleStyle(.switch)
                            .labelsHidden()
                    }
                    SettingsRow(
                        name: "Review rounds per push",
                        desc: "Reviews with findings before the shepherd stops and asks for you."
                    ) {
                        Stepper(
                            "\(state.config.changes.shepherd.maxReviewRounds)",
                            value: state.bind(\.changes.shepherd.maxReviewRounds),
                            in: ShepherdDefaults.reviewRoundRange
                        )
                    }
                    SettingsRow(
                        name: "Auto-fix new PRs",
                        desc: "Send failing checks, trusted review threads and merge conflicts back to the session that owns the PR. Each PR can change this from its toolbar button or the review drawer."
                    ) {
                        Toggle("", isOn: state.bind(\.changes.shepherd.autoFix))
                            .toggleStyle(.switch)
                            .labelsHidden()
                    }
                    SettingsRow(
                        name: "Fix attempts per problem",
                        desc: "Automatic fix prompts for the same unresolved check, review finding or conflict before the shepherd asks for you. New findings get their own allowance. Each PR can change this from its toolbar button."
                    ) {
                        Stepper(
                            "\(state.config.changes.shepherd.maxFixAttempts)",
                            value: state.bind(\.changes.shepherd.maxFixAttempts),
                            in: ShepherdDefaults.fixAttemptRange
                        )
                    }
                    SettingsRow(
                        name: "Auto-merge new PRs",
                        desc: "Squash-merge once checks pass, required reviewers have reviewed the current head, the current head passed its review, and the head has stayed the same for two polls."
                    ) {
                        Toggle("", isOn: state.bind(\.changes.shepherd.autoMerge))
                            .toggleStyle(.switch)
                            .labelsHidden()
                    }
                    SettingsRow(
                        name: "Archive worktree after its PR merges",
                        desc: "Runs once the owning session is idle. Hides the worktree and stops its tabs; nothing on disk is deleted."
                    ) {
                        Toggle("", isOn: state.bind(\.changes.shepherd.archiveAfterMerge))
                            .toggleStyle(.switch)
                            .labelsHidden()
                    }
                }

                SettingsGroup(title: "Stacked diffs") {
                    SettingsRow(
                        name: "git-gud (gg)",
                        desc: GGAvailability.shared.isInstalled
                            ? "Stack-aware commits section, synced from gg."
                            : "Installs via Homebrew: brew install mrmans0n/tap/gg-stack"
                    ) {
                        ggStatusControl
                    }
                    SettingsRow(
                        name: "Enable stacked diffs",
                        desc: "Master switch. Off hides all gg UI everywhere."
                    ) {
                        Toggle("", isOn: state.bind(\.changes.stackedDiffsEnabled))
                            .toggleStyle(.switch)
                            .labelsHidden()
                            .disabled(!GGAvailability.shared.isInstalled)
                            .onChange(of: state.config.changes.stackedDiffsEnabled) { _, _ in
                                state.rightPaneStore.reevaluateGGGates()
                            }
                    }
                    SettingsRow(
                        name: "Default for linked worktrees",
                        desc: "Main worktrees default Off. Override individual worktrees from their sidebar menu."
                    ) {
                        EmptyView()
                    }
                    ForEach(state.projectsManager.primaryProjects) { project in
                        SettingsRow(name: project.name, desc: "") {
                            Picker("", selection: ggModeBinding(project)) {
                                Text("Off").tag(GGProjectMode.off)
                                Text("Auto").tag(GGProjectMode.auto)
                                Text("On").tag(GGProjectMode.on)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .disabled(!GGAvailability.shared.isInstalled
                                      || !state.config.changes.stackedDiffsEnabled)
                        }
                    }
                }

                SettingsGroup(title: "Merge conflicts") {
                    SettingsRow(name: "Bulk resolve prompt",
                                desc: "Sent to the agent CWD'd at the worktree when the user clicks 'Resolve all with agent'. The agent uses its own tools to enumerate, reconcile, and stage every conflicted file.") {
                        promptEditorRow(
                            windowId: "merge-bulk-prompt-editor",
                            currentValue: state.config.changes.mergeBulkResolvePrompt,
                            defaultValue: AppConfig.defaultMergeBulkResolvePrompt
                        )
                    }
                    SettingsRow(name: "Single-file prompt",
                                desc: "Used by 'Ask agent to resolve' in the merge editor toolbar. The three sides are appended automatically.") {
                        promptEditorRow(
                            windowId: "merge-single-prompt-editor",
                            currentValue: state.config.changes.mergeSingleResolvePrompt,
                            defaultValue: AppConfig.defaultMergeSingleResolvePrompt
                        )
                    }
                }
            }
            .padding(.horizontal, scale.space[5]).padding(.vertical, scale.space[5])
        }
        .task {
            // Wait for the login-shell PATH first, same as the startup probe
            // in AppState — otherwise opening Settings early (e.g. right
            // after a Finder/Dock launch) can win the race and cache a
            // Homebrew-only `gg` as missing before PATH resolution finishes,
            // since this is a non-force probe and `hasProbed` latches.
            await ShellEnvResolver.shared.waitUntilResolved()
            await GGAvailability.shared.probe()
        }
        .onChange(of: ggInstall.phase) { _, newPhase in
            // Right-pane states that already evaluated the gate while gg was
            // absent are otherwise never asked to re-check it, so an install
            // completed with a pane open would leave the stack UI missing
            // until an unrelated refresh happened to fire.
            if newPhase == .succeeded {
                state.rightPaneStore.reevaluateGGGates()
            }
        }
    }

    private var comparisonModeDescription: String {
        switch state.config.changes.comparisonMode {
        case .auto:
            return "Compares against origin/<base> (falls back to your local base branch). Always shows this branch's own work and stays stable across rebases."
        case .branchUpstream:
            return "Compares against this branch's own remote tracking ref, so it only lists unpushed commits once you push."
        case .manual:
            return "Compares against the base branch you pick per worktree (via the base-branch selector), resolved locally first."
        }
    }

    /// Edit button + Custom chip, grouped together. Previously this row
    /// used a `Spacer()` between the two, which left them visually
    /// disconnected — flagged as "awful and unaligned" during dogfooding.
    private func promptEditorRow(
        windowId: String,
        currentValue: String,
        defaultValue: String
    ) -> some View {
        HStack(spacing: 8) {
            AlasButton(title: "Edit", style: .normal) {
                openWindow(id: windowId)
            }
            if let label = CommitPromptStatus.chipLabel(for: currentValue, defaultPrompt: defaultValue) {
                PromptStatusChip(label: label)
            }
        }
    }

    private var reviewerPicker: some View {
        let reviewer = state.bind(\.changes.codeReview.reviewer)
        return AgentModelPicker(
            choice: Binding(
                get: { reviewer.wrappedValue },
                set: { if let choice = $0 { reviewer.wrappedValue = choice } }
            ),
            allowsSameAsSession: true,
            inheritLabel: nil,
            agents: RepositoryAgentMenuPolicy.acpAgents(from: state.agentRegistry.enabled()),
            modelCatalog: state.acpModelCatalog,
            picksReviewer: true,
            previewOptions: { await state.previewACPAgentOptions(agentID: $0) },
            modelCuration: { state.modelCurationControls(agentID: $0) }
        )
    }

    private var toolPicker: some View {
        Picker("", selection: state.bind(\.changes.aiToolId)) {
            Text("Automatic").tag(AppConfig.Changes.automaticAIToolID)
            // `agent.isEnabled` is clamped against install detection in
            // AgentRegistry, so every entry here is both enabled and installed.
            // ACP-only registry agents cannot run prompt mode.
            ForEach(state.agentRegistry.agents.filter { $0.isEnabled && $0.supportsTerminal }) { agent in
                Label {
                    Text(agent.displayName)
                } icon: {
                    Image(nsImage: AgentLogoView.menuImage(for: agent, size: 14))
                }
                .tag(agent.id)
            }
            Text("None").tag(AppConfig.Changes.disabledAIToolID)
        }
        .pickerStyle(.menu)
        .settingsDropdownFrame()
    }

    @ViewBuilder
    private var ggStatusControl: some View {
        switch ggInstall.phase {
        case .running:
            HStack(spacing: 6) {
                Spinner(lineWidth: 1.5, duration: 0.7).frame(width: 10, height: 10)
                Text("Installing…")
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-dim"))
            }
        case .failed(let message):
            HStack(spacing: 8) {
                Text(message)
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("warn"))
                    .lineLimit(2)
                AlasButton(title: "Retry", style: .normal) { ggInstall.install() }
            }
        case .idle, .succeeded:
            if let version = GGAvailability.shared.version {
                Text("gg \(version)")
                    .font(scale.meta.font(design: .monospaced))
                    .foregroundColor(theme.color("fg-muted"))
            } else {
                AlasButton(title: "Install gg…", style: .normal) { ggInstall.install() }
            }
        }
    }

    private func ggModeBinding(_ project: ProjectConfig) -> Binding<GGProjectMode> {
        Binding(
            get: {
                state.projectsManager.projects.first { $0.id == project.id }?.ggMode ?? .auto
            },
            set: { newMode in
                state.projectsManager.setGGMode(projectId: project.id, mode: newMode)
                _ = state.saveProjects()
                state.rightPaneStore.reevaluateGGGates()
            }
        )
    }
}

private struct PromptStatusChip: View {
    @Environment(\.designScale) private var scale
    let label: String
    @Environment(\.theme) var theme

    var body: some View {
        Text(label)
            .font(scale.meta.font(weight: .medium))
            .foregroundColor(theme.color("fg-muted"))
            .padding(.horizontal, scale.space[2])
            .frame(height: 22)
            .background(theme.color("bg-2"))
            .clipShape(RoundedRectangle(cornerRadius: scale.radius.small))
            .overlay(
                RoundedRectangle(cornerRadius: scale.radius.small)
                    .strokeBorder(theme.color("line-soft"), lineWidth: 0.5)
            )
    }
}
