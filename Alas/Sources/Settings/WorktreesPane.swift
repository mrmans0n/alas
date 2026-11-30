import SwiftUI

struct WorktreesPane: View {
    @Environment(\.designScale) private var scale
    @Bindable var state: AppState
    @State private var branchPrefixDraft: String?
    @Environment(\.theme) var theme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Worktrees").font(SettingsPaneStyle.titleFont)
                Text("How Alas creates and manages git worktrees on disk.")
                    .font(scale.metaFont).foregroundColor(theme.color("fg-dim"))
                    .padding(.bottom, scale.space[3])

                SettingsGroup(title: "Location") {
                    SettingsRow(name: "Worktree root",
                                desc: "All worktrees are created under this directory by default.") {
                        AlasField(text: bind(\.worktrees.rootPath), monospaced: true)
                    }
                    SettingsRow(name: "Path template",
                                desc: "Variables: {repo}, {branch}, {user}, {ts}.") {
                        AlasField(text: bind(\.worktrees.pathTemplate), monospaced: true)
                    }
                }
                SettingsGroup(title: "Sorting") {
                    SettingsRow(
                        name: "Default ordering",
                        desc: "Sort order for the worktrees sidebar list. Manual reordering of a repo overrides this for that repo."
                    ) {
                        Picker("", selection: defaultOrderingBinding) {
                            ForEach(WorktreeSortPresentation.modes, id: \.self) { mode in
                                Text(WorktreeSortPresentation.title(for: mode)).tag(mode)
                            }
                        }
                        .pickerStyle(.menu)
                        .settingsDropdownFrame()
                    }
                }
                SettingsGroup(title: "Branch defaults") {
                    SettingsRow(name: "Branch template",
                                desc: "Variables: {name}, {date} (yyyyMMdd), {time} (HHmm). Projects can override it. Leave blank to use the prefix.") {
                        AlasField(text: branchTemplateBinding, monospaced: true, disablesAutomaticTextSubstitutions: true)
                    }
                    SettingsRow(name: "Branch prefix",
                                desc: "Prepended to the name when no branch template is set.") {
                        VStack(alignment: .leading, spacing: 2) {
                            AlasField(text: branchPrefixBinding, monospaced: true, disablesAutomaticTextSubstitutions: true)
                            if let prefixError = branchPrefixError {
                                Text(prefixError)
                                    .font(scale.metaFont)
                                    .foregroundColor(.red)
                            }
                        }
                    }
                    SettingsRow(name: "Base branch",
                                desc: "Default base branch for new worktrees; repo branches can be selected in the create dialog.") {
                        AlasField(text: bind(\.worktrees.baseBranch), monospaced: true)
                    }
                    SettingsRow(name: "Fetch remote before creating worktree",
                                desc: "Runs git fetch for the selected remote base branch before creating the worktree.") {
                        AlasToggle(on: bind(\.worktrees.fetchRemoteBeforeCreate))
                    }
                }
                // trackUpstream / autoFetch / fetchIntervalMinutes / pruneStale
                // are persisted in AppConfig but no creation or background-sync
                // path consumes them yet. They'll come back here when the
                // worktree automation lands; rendering them now would mislead
                // users into thinking the toggles do anything.
                SettingsGroup(title: "Cleanup") {
                    SettingsRow(name: "Delete branch on remove",
                                desc: "When removing a worktree, also delete its local branch if merged.") {
                        AlasToggle(on: bind(\.worktrees.deleteBranchOnRemove))
                    }
                    SettingsRow(name: "Idle threshold",
                                desc: "Days a worktree must sit untouched before cleanup treats it as idle.") {
                        Stepper(
                            "\(state.config.worktrees.cleanupIdleDays) days",
                            value: idleThresholdBinding,
                            in: 1...365
                        )
                    }
                }

                if WorktreeVMManager.isSupported {
                    WorktreeVMsSection(state: state)
                }

                if hasAnyArchived {
                    SettingsGroup(title: "Archived worktrees") {
                        HStack(alignment: .top, spacing: SettingsRowLayout.columnSpacing) {
                            Text("Hidden from the sidebar but still on disk. Unarchive to restore, or delete to remove their files.")
                                .font(scale.metaFont)
                                .foregroundColor(theme.color("fg-dim"))
                                .frame(maxWidth: .infinity, alignment: .leading)
                            AlasButton(title: "Delete all", style: .subtle) {
                                Task { await state.deleteAllArchivedWorktrees() }
                            }
                            .disabled(state.isDeletingArchivedWorktrees)
                        }
                        .padding(.bottom, scale.space[2])
                        ForEach(state.userProjects) { project in
                            let archived = state.projectsManager.archivedWorktrees(projectId: project.id)
                            if !archived.isEmpty {
                                ArchivedProjectSection(
                                    project: project,
                                    archived: archived,
                                    onUnarchive: { wt in state.unarchiveWorktree(projectId: project.id, path: wt.path) },
                                    onDelete: { wt in state.deleteWorktree(wt) },
                                    isPending: { wt in
                                        // Failed states stay actionable so the user can retry.
                                        if state.isDeletingArchivedWorktrees { return true }
                                        switch state.projectsManager.operationState(for: wt) {
                                        case .creating, .preparingDelete, .deleting, .archiving: return true
                                        default: return false
                                        }
                                    }
                                )
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, scale.space[5]).padding(.vertical, scale.space[5])
        }
    }

    private var hasAnyArchived: Bool {
        state.projects.contains { !state.projectsManager.archivedWorktrees(projectId: $0.id).isEmpty }
    }

    private func bind<T>(_ kp: WritableKeyPath<AppConfig, T>) -> Binding<T> {
        Binding(
            get: { state.config[keyPath: kp] },
            set: { state.config[keyPath: kp] = $0
            state.saveConfig() }
        )
    }

    private var defaultOrderingBinding: Binding<AppConfig.WorktreeSortMode> {
        Binding(
            get: { state.config.worktrees.defaultOrdering },
            set: { state.setDefaultWorktreeOrdering($0) }
        )
    }

    private var idleThresholdBinding: Binding<Int> {
        Binding(
            get: { state.config.worktrees.cleanupIdleDays },
            set: {
                state.config.worktrees.cleanupIdleDays = $0
                state.saveConfig()
            }
        )
    }

    private var branchPrefixBinding: Binding<String> {
        Binding(
            get: { branchPrefixDraft ?? state.config.worktrees.branchPrefix },
            set: { newValue in
                if let persisted = Self.persistableBranchPrefix(newValue) {
                    state.config.worktrees.branchPrefix = persisted
                    state.saveConfig()
                    branchPrefixDraft = nil
                } else {
                    // Keep the rejected text as a local draft instead of persisting
                    // an invalid prefix: the create dialogs prepend the saved
                    // value to the typed name without showing it in the field.
                    branchPrefixDraft = newValue
                }
            }
        )
    }

    private var branchTemplateBinding: Binding<String> {
        Binding(
            get: { state.config.worktrees.branchTemplate ?? "" },
            set: {
                state.config.worktrees.branchTemplate = $0.isEmpty ? nil : $0
                state.saveConfig()
            }
        )
    }

    /// Returns `candidate` when it is safe to persist as the configured branch
    /// prefix (empty or a valid ref-name prefix), `nil` otherwise.
    nonisolated static func persistableBranchPrefix(_ candidate: String) -> String? {
        switch GitNameValidator.validateBranchPrefix(candidate) {
        case .valid: return candidate
        case .invalid: return nil
        }
    }

    private var branchPrefixError: String? {
        Self.branchPrefixValidationMessage(draft: branchPrefixDraft, persisted: state.config.worktrees.branchPrefix)
    }

    /// Validates the value currently displayed in the field — the unpersisted
    /// draft when one exists (an in-flight edit that failed to persist),
    /// otherwise the saved config value. A persisted prefix predating this
    /// safeguard, or edited by hand in the config file, must still surface
    /// its error instead of being silently treated as valid.
    nonisolated static func branchPrefixValidationMessage(draft: String?, persisted: String) -> String? {
        if case .invalid(let message) = GitNameValidator.validateBranchPrefix(draft ?? persisted) {
            return message
        }
        return nil
    }
}

private struct ArchivedProjectSection: View {
    @Environment(\.designScale) private var scale
    let project: ProjectConfig
    let archived: [Worktree]
    let onUnarchive: (Worktree) -> Void
    let onDelete: (Worktree) -> Void
    let isPending: (Worktree) -> Bool
    @Environment(\.theme) var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(project.name)
                .font(scale.meta.font(weight: .semibold))
                .foregroundColor(theme.color("fg-muted"))
                .padding(.top, scale.space[1])
            ForEach(archived) { wt in
                HStack(alignment: .center, spacing: SettingsRowLayout.columnSpacing) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(wt.branch)
                            .font(scale.meta.font(weight: .medium))
                            .foregroundColor(theme.color("fg"))
                        Text(RemotePath.display(wt.path.path))
                            .font(scale.metaFont)
                            .foregroundColor(theme.color("fg-dim"))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 8) {
                        AlasButton(title: "Delete", style: .subtle) { onDelete(wt) }
                        AlasButton(title: "Unarchive") { onUnarchive(wt) }
                    }
                    .disabled(isPending(wt))
                }
                .padding(.vertical, scale.space[3])
                .overlay(Divider().opacity(0.5), alignment: .top)
            }
        }
    }
}
