import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct NewProjectDialog: View {
    @Bindable var state: AppState
    @Binding var presented: Bool
    var kind: ProjectKind = .git

    var body: some View {
        ProjectDialog(state: state, presented: $presented, mode: .add(kind))
    }
}

struct EditProjectDialog: View {
    @Bindable var state: AppState
    @Binding var presented: Bool
    let project: ProjectConfig

    var body: some View {
        ProjectDialog(state: state, presented: $presented, mode: .edit(project))
    }
}

/// What fills the icon squircle; `.none` maps to `transparentBackground`.
private enum IconFill: Hashable {
    case none
    case solid
    case gradient
}

private enum ProjectDialogMode {
    case add(ProjectKind)
    case edit(ProjectConfig)
}

/// The chosen repo's own icon, staged so the dialog can preview it.
private struct RepoIconOption: Equatable {
    let imagePath: String
    let fileName: String
}

/// One line of the Code review block: a review instruction file the
/// project's checkout has, or one it couldn't read.
private enum CodeReviewRepoFileStatus: Hashable {
    case found(String)
    case unreadable(String)
}

private struct ProjectDialog: View {
    @Environment(\.designScale) private var scale
    @Bindable var state: AppState
    @Binding var presented: Bool
    let mode: ProjectDialogMode
    @Environment(\.theme) var theme
    @Environment(\.openWindow) private var openWindow

    @State private var path: String = ""
    @State private var selectedTab: ProjectSettingsTab = .general
    @State private var agentSettings = ProjectStartupScripts.defaults
    private enum ProjectLocation: String, CaseIterable {
        case local = "Local"
        case github = "GitHub"
        case gitlab = "GitLab"
        case gitURL = "Git URL"
        case remoteSSH = "SSH"

        var repositoryHost: RepositoryHost? {
            switch self {
            case .github: .github
            case .gitlab: .gitlab
            default: nil
            }
        }

        var clonesRepository: Bool {
            self == .github || self == .gitlab || self == .gitURL
        }

        /// Folders are registered in place, so cloning locations do not apply.
        static func available(for kind: ProjectKind) -> [ProjectLocation] {
            switch kind {
            case .git: allCases
            case .folder: [.local, .remoteSSH]
            }
        }
    }
    @State private var location: ProjectLocation = .local
    @State private var sshHost: String = ""
    @State private var showHostPicker = false
    @State private var sshHosts: [SSHConfigHost] = []
    @State private var sshHostsLoading = false
    @State private var name: String = ""
    @State private var worktreeBranchTemplate: String = ""
    @State private var iconMode: ProjectIcon.Mode = .letter
    @State private var iconColor: String = ProjectIcon.defaultColor
    @State private var iconFill: IconFill = .solid
    @State private var gradientStops: [String] = ProjectIconGradientPreset.subtle[0].gradient.stops
    @State private var gradientDirection: ProjectIconGradient.Direction = .downRight
    @State private var iconLabel: String = ""
    @State private var iconSymbolName: String = "folder"
    @State private var iconEmoji: String = "🚀"
    @State private var iconImagePath: String?
    @State private var imagePickerPresented = false
    @State private var pendingProjectId = UUID().uuidString
    @State private var avatarPreset: ProjectAvatarPreset?
    @State private var avatarPresetData: Data?
    @State private var avatarPresetLoading = false
    @State private var avatarPresetError = false
    @State private var avatarPresetRequestId = UUID()
    @State private var repoIcon: RepoIconOption?
    /// Set only by choosing the repo icon (or its auto-selection), never inferred
    /// from `iconImagePath`: identical bytes stage to the same path.
    @State private var repoIconSelected = false
    @State private var sessionOpenMode: ProjectStartupScriptMode = .useGlobal
    @State private var sessionOpenScript: String = ""
    @State private var worktreeCreateMode: ProjectStartupScriptMode = .useGlobal
    @State private var worktreeCreateScript: String = ""
    @State private var repoHookPresentations: [RepoHookEvent: RepoHookPresentation] = [:]
    @State private var pendingRepoHookApprovals = PendingRepoHookApprovals()
    @State private var repoHookInspectionID = UUID()
    @State private var repoHookInspectionTask: Task<Void, Never>?
    @State private var repoHookReviewTask: Task<Void, Never>?
    @State private var mcpServers: [ProjectMCPServer] = []
    @State private var shepherdInstructions: String = ""
    @State private var vmForNewWorktrees = false
    /// The repo's `.alas/` VM defaults, so saving stores only the user's overrides.
    @State private var vmRepoDefaults: (forNewWorktrees: Bool?, hasLegacyScript: Bool) = (nil, false)
    /// Each guest's playbook, resolved once on load: the resolver reads the playbook tree.
    @State private var vmPlaybooks: [VMGuestOS: VMPlaybookSource] = [:]
    /// The per-user guest setup script from before playbooks, until the user dismisses it.
    @State private var legacyScript: String?
    @State private var shepherdRequiredReviewers: [String] = []
    /// `.alas/shepherd.local.md` or `.alas/shepherd.md` when the project's
    /// main worktree has one; that file wins over these settings.
    @State private var shepherdRulesOverride: String?
    @State private var codeReviewReviewer: ReviewerChoice?
    @State private var codeReviewInstructions: String = ""
    /// `.alas/code-review.md` and `.alas/code-review.local.md` in the
    /// project's primary checkout, read once per project.
    @State private var codeReviewRepoFiles: [CodeReviewRepoFileStatus] = []
    @State private var codeReviewRepoFilesProjectID: String?
    @State private var mcpManagerPresented = false
    @State private var isValidating = false
    @State private var errorMessage: String?
    @State private var sshConnectionIssue: SSHConnectionIssue?
    @State private var sshSetup = SSHConnectionSetup()
    @State private var gitRemote = ""
    @State private var cloneRootPath = ""
    @State private var repositoryCatalogs: [RepositoryHost: [RemoteRepository]] = [:]
    @State private var displayedRepositories: [RemoteRepository] = []
    @State private var selectedRepository: RemoteRepository?
    @State private var repositorySearch = ""
    @State private var repositoryCatalogLoading = false
    @State private var catalogErrorMessage: String?
    @State private var catalogTask: Task<Void, Never>?
    @State private var cloneTask: Task<Void, Never>?

    private let palette = [
        "#5fb7c4", "#c89d6f", "#9789c7", "#7fb978", "#d77b88",
        "#6f9bd1", "#e0b86f", "#b87fc4", "#7fc4b0", "#c4b87f",
        "#d49960", "#8fb4d4",
    ]

    private let startupOptions: [(ProjectStartupScriptMode, String)] = [
        (.useGlobal, "Use inherited"),
        (.appendToGlobal, "Append to inherited"),
        (.overrideGlobal, "Override inherited"),
        (.disabled, "Disabled"),
    ]

    private var draftIcon: ProjectIcon {
        ProjectIcon(
            mode: iconMode,
            color: iconColor,
            label: iconMode == .letter ? iconLabel : nil,
            symbolName: iconMode == .symbol ? iconSymbolName : nil,
            emoji: iconMode == .emoji ? iconEmoji : nil,
            imagePath: iconMode == .image ? iconImagePath : nil,
            transparentBackground: iconFill == .none,
            gradient: iconFill == .gradient ? draftGradient : nil
        )
    }

    private var draftGradient: ProjectIconGradient? {
        ProjectIconGradient(stops: gradientStops, direction: gradientDirection)
    }

    /// Whether the draft shows the repo's own icon.
    private var usesRepoIcon: Bool {
        repoIcon != nil && repoIconSelected && iconMode == .image
    }

    /// The icon to save. Picking the repo icon saves the non-explicit default
    /// so the project keeps following `.alas/` rather than a frozen copy.
    private var persistedIcon: ProjectIcon {
        usesRepoIcon ? RepoIconResolver.appIconFollowingRepo(draftIcon) : draftIcon
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold)) // design-literal: the one dialog title
                    .foregroundStyle(theme.color("fg"))
                Text(subtitle)
                    .font(scale.metaFont)
                    .foregroundStyle(theme.color("fg-dim"))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, scale.space[5])
            .padding(.vertical, scale.space[4])

            Divider()
            HStack(spacing: 0) {
                ProjectSettingsSidebar(selection: $selectedTab)
                Divider()
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(selectedTab.rawValue)
                            .font(.system(size: 15, weight: .semibold)) // design-literal: tab heading, same title size as the dialog header
                            .foregroundStyle(theme.color("fg"))
                        switch selectedTab {
                        case .general:
                            generalSettings
                        case .agents:
                            ProjectAgentSettingsView(
                                scripts: $agentSettings,
                                agents: projectAgentChoices,
                                globalAgentID: state.config.agents.worktreeAutoLaunch.agentId,
                                globalUseBypass: state.config.agents.worktreeAutoLaunch.useBypassPermissions,
                                repoDefaultAgentName: repoDefaultAgentName
                            )
                        case .automation:
                            startupScriptsSection
                            worktreeVMSection
                            shepherdSection
                            codeReviewSection
                        case .integrations:
                            integrationsSection
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(scale.space[5])
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .disabled(isValidating)
            }
            .frame(maxHeight: .infinity)

            if sshConnectionIssue != nil || errorMessage != nil {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 0) {
                        if let sshConnectionIssue {
                            sshConnectionIssueField(sshConnectionIssue)
                        } else if let errorMessage {
                            errorField(errorMessage)
                        }
                    }
                    .padding(.horizontal, scale.space[5])
                    .padding(.vertical, scale.space[3])
                }
                .frame(maxHeight: 140)
                .scrollBounceBehavior(.basedOnSize)
            }

            HStack(spacing: 8) {
                Spacer()
                AlasButton(title: "Cancel", style: .subtle, action: cancel)
                AlasButton(title: confirmTitle, style: .primary, action: confirm)
                    .disabled(!confirmEnabled)
                    .opacity(confirmEnabled ? 1 : 0.5)
            }
            .padding(.horizontal, scale.space[4])
            .padding(.vertical, scale.space[3])
            .background(theme.color("bg-2"))
            .overlay(Divider(), alignment: .top)
        }
        .frame(minWidth: 800, idealWidth: 800, maxWidth: .infinity)
        .frame(minHeight: 480, idealHeight: 660, maxHeight: .infinity)
        .background(theme.color("bg-1"))
        .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
        .background(ProjectSettingsSheetSizing())
        .onAppear {
            populateInitialValues()
            Task { await loadAvatarPresetIfAvailable() }
            refreshRepoHookPresentations()
            loadShepherdRulesOverride()
        }
        .onDisappear {
            repoHookInspectionTask?.cancel()
            repoHookReviewTask?.cancel()
            discardAbandonedStagedIcons()
        }
        .fileImporter(
            isPresented: $imagePickerPresented,
            allowedContentTypes: [.png, .jpeg, .gif, .webP]
        ) { result in
            guard case .success(let url) = result else { return }
            loadProjectIconImage(from: url)
        }
        .onChange(of: path) { _, new in
            refreshRepoIcon()
            if case .add = mode, location == .local {
                Task {
                    await suggestName(for: new)
                    await loadAvatarPresetIfAvailable()
                }
            }
            refreshRepoHookPresentations()
        }
        .onChange(of: showHostPicker) { _, isOpen in
            if isOpen && sshHosts.isEmpty && !sshHostsLoading {
                loadSSHHosts()
            }
        }
        .onChange(of: sshHost) { _, _ in
            sshConnectionIssue = nil
            errorMessage = nil
            refreshRepoHookPresentations()
        }
        .onChange(of: location) { _, _ in
            sshConnectionIssue = nil
            errorMessage = nil
            catalogErrorMessage = nil
            selectedRepository = nil
            repositorySearch = ""
            displayedRepositories = []
            refreshRepoIcon()
            loadRepositoryCatalogIfNeeded()
            refreshRepoHookPresentations()
        }
        .onChange(of: repositorySearch) { _, _ in
            refreshDisplayedRepositories()
        }
        .onChange(of: gitRemote) { _, remote in
            if let suggested = RepositoryImportService.repositoryName(from: remote), name.isEmpty {
                name = suggested
            }
        }
        .sheet(isPresented: $mcpManagerPresented) {
            ProjectMCPServerManager(
                servers: $mcpServers,
                approvalQueue: state.repoHookApprovalQueue
            )
        }
        .sheet(isPresented: $sshSetup.isPresented, onDismiss: sshSetup.dismiss) {
            SSHConnectionAssistant(
                host: sshHost.trimmingCharacters(in: .whitespacesAndNewlines),
                surface: sshSetup.surface,
                status: sshSetup.status,
                onCancel: { sshSetup.isPresented = false },
                onRetry: startSSHSetup
            )
            .environment(\.theme, theme)
            .modifier(RepoHookApprovalPresentationHandler(approvalQueue: state.repoHookApprovalQueue))
        }
        .modifier(RepoHookApprovalPresentationHandler(
            approvalQueue: state.repoHookApprovalQueue,
            isActive: !mcpManagerPresented && !sshSetup.isPresented && !imagePickerPresented,
            registersPresenter: !imagePickerPresented
        ))
    }

    @ViewBuilder
    private var generalSettings: some View {
        if case .add(let kind) = mode {
            DialogField(label: "Location") {
                Seg(value: $location, options: ProjectLocation.available(for: kind).map { ($0, $0.rawValue) })
            }
        }
        DialogField(label: locationFieldLabel) {
            switch mode {
            case .add: addLocationFields
            case .edit: readOnlyPath
            }
        }
        DialogField(label: "Display name") {
            AlasField(text: $name, placeholder: "repo-folder")
        }
        if !isFolderProject {
            DialogField(label: "Worktree branch template") {
                AlasField(
                    text: $worktreeBranchTemplate,
                    placeholder: WorktreeBranchName.normalizedTemplate(state.config.worktrees.branchTemplate)
                        ?? state.config.worktrees.branchPrefix + "{name}",
                    monospaced: true,
                    disablesAutomaticTextSubstitutions: true
                )
                Text("Variables: {name}, {date}, {time}. Leave blank to use the global default. Applies to regular Git branches.")
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-dim"))
            }
        }
        DialogField(label: "Icon") {
            projectIconSection
        }
    }

    private var draftStartupScripts: ProjectStartupScripts {
        var scripts = agentSettings
        scripts.sessionOpenMode = sessionOpenMode
        scripts.sessionOpenScript = sessionOpenScript
        scripts.worktreeCreateMode = worktreeCreateMode
        scripts.worktreeCreateScript = worktreeCreateScript
        return scripts
    }

    private var title: String {
        switch mode {
        case .add(.git): "Add repository"
        case .add(.folder): "Add folder"
        case .edit: "Edit project"
        }
    }

    private var subtitle: String {
        switch mode {
        case .add(.git): "Register or clone a git repository as an Alas project."
        case .add(.folder): "Register a plain folder as an Alas project. Folders have no git status or worktrees."
        case .edit: "Update this project's settings."
        }
    }

    private var isFolderProject: Bool {
        switch mode {
        case .edit(let project): project.isFolder
        case .add(let kind): kind == .folder
        }
    }

    /// Display name of the repo's `.alas/config.json` default agent when it
    /// is installed and enabled, for the agent-settings caption. Only a
    /// local checkout can carry the config in v1.
    private var repoDefaultAgentName: String? {
        let repoPath: String?
        switch mode {
        case .edit(let project):
            repoPath = project.host == nil ? project.path : nil
        case .add:
            repoPath = location == .local ? path : nil
        }
        guard let repoPath, !repoPath.isEmpty else { return nil }
        return state.repoDefaultAgentDisplayName(
            repoPath: repoPath,
            agents: state.agentRegistry.agents
        )
    }

    /// Agents the project settings can pick. An SSH project cannot use a
    /// registry install that only exists on this Mac.
    private var projectAgentChoices: [AgentDefinition] {
        let isRemote = switch mode {
        case .edit(let project): project.host != nil
        case .add: location == .remoteSSH
        }
        return isRemote ? state.agentRegistry.agents.filter(\.canRunOnRemoteHost) : state.agentRegistry.agents
    }

    private var locationFieldLabel: String {
        switch mode {
        case .edit: isFolderProject ? "Folder path" : "Repository path"
        case .add:
            switch location {
            case .local where isFolderProject: "Folder path"
            case .remoteSSH where isFolderProject: "Remote folder path"
            case .local: "Repository path"
            case .github, .gitlab: "Repository"
            case .gitURL: "Git remote"
            case .remoteSSH: "Remote repository path"
            }
        }
    }

    @ViewBuilder
    private var addLocationFields: some View {
        switch location {
        case .local:
            HStack(spacing: 6) {
                AlasField(text: $path, placeholder: isFolderProject ? "/path/to/folder" : "/path/to/repo", monospaced: true)
                AlasButton(title: "Choose…", action: choose)
            }
        case .github, .gitlab:
            VStack(alignment: .leading, spacing: 8) {
                AlasField(text: $repositorySearch, placeholder: "Search repositories")
                repositoryCatalog
                cloneFolderField
            }
        case .gitURL:
            VStack(alignment: .leading, spacing: 8) {
                AlasField(text: $gitRemote, placeholder: "https://host/team/repo.git or git@host:team/repo.git", monospaced: true)
                cloneFolderField
            }
        case .remoteSSH:
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    AlasField(text: $sshHost, placeholder: "devbox or user@host")
                    Button(action: { showHostPicker.toggle() }) {
                        Image(systemName: "list.bullet")
                            .font(scale.meta.font(weight: .semibold))
                            .foregroundColor(theme.color("fg-dim"))
                            .frame(width: 30, height: 28)
                            .background(theme.color("bg-2"))
                            .overlay(RoundedRectangle(cornerRadius: scale.radius.medium)
                                .strokeBorder(theme.color("line"), lineWidth: 0.5))
                            .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
                    }
                    .buttonStyle(.plain)
                    .help("Choose a host from ~/.ssh/config")
                    .accessibilityLabel("Choose SSH host")
                    .popover(isPresented: $showHostPicker, arrowEdge: .bottom) {
                        SSHHostPicker(
                            host: $sshHost,
                            hosts: sshHosts,
                            isLoading: sshHostsLoading,
                            isPresented: $showHostPicker
                        )
                    }
                }
                AlasField(text: $path, placeholder: isFolderProject ? "/home/me/folder" : "/home/me/repo", monospaced: true)
            }
        }
    }

    private var repositoryCatalog: some View {
        Group {
            if repositoryCatalogLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading repositories…")
                        .font(scale.metaFont)
                        .foregroundColor(theme.color("fg-muted"))
                }
                .frame(maxWidth: .infinity, minHeight: 90, alignment: .center)
            } else if let catalogErrorMessage {
                VStack(alignment: .leading, spacing: 8) {
                    Text(catalogErrorMessage)
                        .font(scale.metaFont)
                        .foregroundColor(.red)
                        .textSelection(.enabled)
                    AlasButton(title: "Retry", action: { loadRepositoryCatalog(force: true) })
                }
                .frame(maxWidth: .infinity, minHeight: 90, alignment: .leading)
            } else if displayedRepositories.isEmpty {
                Text(repositorySearch.isEmpty ? "No repositories found." : "No matching repositories.")
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-muted"))
                    .frame(maxWidth: .infinity, minHeight: 90, alignment: .center)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(displayedRepositories) { repository in
                            repositoryRow(repository)
                        }
                    }
                }
                .frame(height: 150)
            }
        }
        .padding(scale.space[2])
        .background(theme.color("bg-1"))
        .overlay(RoundedRectangle(cornerRadius: scale.radius.medium).strokeBorder(theme.color("line"), lineWidth: 0.5))
        .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
    }

    private func repositoryRow(_ repository: RemoteRepository) -> some View {
        let selected = selectedRepository?.id == repository.id
        return Button {
            selectedRepository = repository
            name = repository.name
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(repository.fullName)
                        .font(scale.meta.font(weight: .medium))
                        .foregroundColor(theme.color("fg"))
                    Text([repository.visibility, repository.isArchived ? "Archived" : nil].compactMap { $0 }.joined(separator: " · "))
                        .font(scale.caption.font(weight: .regular))
                        .foregroundColor(theme.color("fg-muted"))
                }
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .foregroundColor(theme.color("accent"))
                }
            }
            .padding(.horizontal, scale.space[2])
            .padding(.vertical, scale.space[2])
            .background(selected ? theme.color("bg-3") : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: scale.radius.small))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(repository.fullName), \(repository.visibility)\(repository.isArchived ? ", archived" : "")")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var cloneFolderField: some View {
        HStack(spacing: 6) {
            Text("Clone into")
                .font(scale.metaFont)
                .foregroundColor(theme.color("fg-muted"))
            AlasField(text: $cloneRootPath, placeholder: "Choose on first clone", monospaced: true)
            AlasButton(title: "Choose…", action: chooseCloneFolder)
        }
    }

    private var confirmTitle: String {
        switch mode {
        case .add:
            if location.clonesRepository {
                isValidating ? "Cloning…" : "Clone and add"
            } else if isFolderProject {
                isValidating ? "Adding…" : "Add folder"
            } else {
                isValidating ? "Adding…" : "Add repository"
            }
        case .edit: "Save changes"
        }
    }

    private var confirmEnabled: Bool {
        switch mode {
        case .add:
            let hasLocation: Bool
            switch location {
            case .local:
                hasLocation = !path.isEmpty
            case .github, .gitlab:
                hasLocation = selectedRepository != nil
            case .gitURL:
                hasLocation = RepositoryImportService.repositoryName(from: gitRemote) != nil
            case .remoteSSH:
                hasLocation = !sshHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && path.hasPrefix("/")
            }
            return hasLocation && !name.isEmpty && !isValidating
        case .edit:
            return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private var availablePalette: [String] {
        palette.contains(iconColor) ? palette : [iconColor] + palette
    }

    private var projectIconSection: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 8) {
                ProjectIconView(icon: draftIcon, fallbackName: name, size: .dialog)
                HStack(spacing: 8) {
                    ProjectIconView(icon: draftIcon, fallbackName: name, size: .sidebar)
                    ProjectIconView(icon: draftIcon, fallbackName: name, size: .picker)
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                Seg(value: $iconMode, options: ProjectIcon.Mode.allCases.map { ($0, modeTitle($0)) })
                iconModeControls
                colorControls
            }
        }
    }

    private func modeTitle(_ mode: ProjectIcon.Mode) -> String {
        switch mode {
        case .letter: "Letter"
        case .symbol: "Symbol"
        case .emoji: "Emoji"
        case .image: "Image"
        }
    }

    @ViewBuilder
    private var iconModeControls: some View {
        switch iconMode {
        case .letter:
            AlasField(text: $iconLabel, placeholder: ProjectIcon.fallbackLabel(projectName: name))
                .frame(width: 90)
        case .symbol:
            VStack(alignment: .leading, spacing: 6) {
                AlasField(text: $iconSymbolName, placeholder: "folder")
                symbolQuickChoices
            }
        case .emoji:
            EmojiPickerButton(selection: ProjectIcon.sanitizedEmoji(iconEmoji) ?? "🚀") { emoji in
                iconEmoji = emoji
            }
            .accessibilityLabel("Project icon emoji")
        case .image:
            imageControls
        }
    }

    private var symbolQuickChoices: some View {
        HStack(spacing: 6) {
            ForEach(["folder", "terminal", "sparkle", "github", "gitlab", "commit"], id: \.self) { symbol in
                Button {
                    iconSymbolName = symbol
                } label: {
                    Icon(name: symbol, size: 13, color: theme.color("fg"))
                        .frame(width: 24, height: 24)
                        .background(iconSymbolName == symbol ? theme.color("bg-4") : theme.color("bg-2"))
                        .clipShape(RoundedRectangle(cornerRadius: scale.radius.small))
                }
                .buttonStyle(.plain)
                .help(symbol)
            }
        }
    }

    private var colorControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Seg(value: $iconFill, options: [(.none, "None"), (.solid, "Solid"), (.gradient, "Gradient")])
                .fixedSize()
                .help("Squircle background")
            switch iconFill {
            // Without a fill the solid color tints the glyph, so the palette stays live.
            case .none, .solid: solidColorControls
            case .gradient: gradientControls
            }
        }
    }

    private var solidColorControls: some View {
        HStack(spacing: 8) {
            ForEach(availablePalette, id: \.self) { hex in
                Button { iconColor = hex } label: {
                    Circle()
                        .fill(Color(hex: hex))
                        .frame(width: 22, height: 22)
                        .overlay(Circle().strokeBorder(selectedSwatchRing, lineWidth: iconColor == hex ? 2 : 0))
                }
                .buttonStyle(.plain)
            }
            AlasField(text: $iconColor, placeholder: ProjectIcon.defaultColor, monospaced: true)
                .frame(width: 96)
        }
    }

    private var gradientControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            gradientPresetRow("Subtle", ProjectIconGradientPreset.subtle)
            gradientPresetRow("Bold", ProjectIconGradientPreset.bold)
            HStack(spacing: 6) {
                ForEach(gradientStops.indices, id: \.self) { index in
                    gradientStopField(index)
                }
                if gradientStops.count < ProjectIconGradient.maxStops {
                    AlasButton(title: "Add Stop", icon: "plus") {
                        gradientStops.append(gradientStops.last ?? ProjectIcon.defaultColor)
                    }
                }
            }
            HStack(spacing: 6) {
                ForEach(ProjectIconGradient.Direction.allCases, id: \.self) { direction in
                    gradientDirectionChip(direction)
                }
            }
        }
    }

    private func gradientPresetRow(_ title: String, _ presets: [ProjectIconGradientPreset]) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(scale.metaFont)
                .foregroundColor(theme.color("fg-muted"))
                .frame(width: 40, alignment: .leading)
            ForEach(presets, id: \.name) { preset in
                let selected = draftGradient == preset.gradient
                Button {
                    gradientStops = preset.gradient.stops
                    gradientDirection = preset.gradient.direction
                } label: {
                    ProjectIconGradientFill(gradient: preset.gradient)
                        .frame(width: 22, height: 22)
                        .clipShape(Circle())
                        .overlay(Circle().strokeBorder(selectedSwatchRing, lineWidth: selected ? 2 : 0))
                }
                .buttonStyle(.plain)
                .help(preset.name)
                .accessibilityLabel("\(preset.name) gradient")
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
    }

    private func gradientStopField(_ index: Int) -> some View {
        // Guarded reads: removing a stop can re-render a stale index once.
        let stop = Binding(
            get: { gradientStops.indices.contains(index) ? gradientStops[index] : "" },
            set: { if gradientStops.indices.contains(index) { gradientStops[index] = $0 } }
        )
        return HStack(spacing: 4) {
            Circle()
                .fill(Color(hex: ProjectIcon.sanitizedColor(stop.wrappedValue)))
                .frame(width: 10, height: 10)
            AlasField(text: stop, placeholder: ProjectIcon.defaultColor, monospaced: true)
                .frame(width: 86)
            if gradientStops.count > 2 {
                Button { gradientStops.remove(at: index) } label: {
                    Icon(name: "x", size: 10, color: theme.color("fg-muted"))
                }
                .buttonStyle(.plain)
                .help("Remove stop")
            }
        }
    }

    private func gradientDirectionChip(_ direction: ProjectIconGradient.Direction) -> some View {
        Button { gradientDirection = direction } label: {
            Text(Self.directionGlyph(direction))
                .font(scale.metaFont)
                .foregroundColor(theme.color("fg"))
                .frame(width: 26, height: 22)
                .background(gradientDirection == direction ? theme.color("bg-4") : theme.color("bg-2"))
                .clipShape(RoundedRectangle(cornerRadius: scale.radius.small))
        }
        .buttonStyle(.plain)
        .help(Self.directionTitle(direction))
        .accessibilityLabel(Self.directionTitle(direction))
        .accessibilityAddTraits(gradientDirection == direction ? [.isSelected] : [])
    }

    private static func directionGlyph(_ direction: ProjectIconGradient.Direction) -> String {
        switch direction {
        case .down: "↓"
        case .right: "→"
        case .downRight: "↘"
        case .upRight: "↗"
        case .radial: "◎"
        }
    }

    private static func directionTitle(_ direction: ProjectIconGradient.Direction) -> String {
        switch direction {
        case .down: "Top to bottom"
        case .right: "Left to right"
        case .downRight: "Diagonal down"
        case .upRight: "Diagonal up"
        case .radial: "Radial"
        }
    }

    /// A white ring disappears into light swatches on the light theme.
    private var selectedSwatchRing: Color {
        theme.darkMode ? .white : theme.color("fg")
    }

    private var imageControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            AlasButton(title: "Choose Image…", icon: "image", action: chooseProjectIconImage)
            if let repoIcon {
                HStack(spacing: 8) {
                    Text("Repository icon (.alas/\(repoIcon.fileName))")
                        .font(scale.metaFont)
                        .foregroundColor(theme.color("fg-muted"))
                    AlasButton(title: usesRepoIcon ? "In use" : "Use", action: useRepoIcon)
                        .disabled(usesRepoIcon)
                }
            }
            if let avatarPreset {
                HStack(spacing: 8) {
                    Text(avatarPreset.label)
                        .font(scale.metaFont)
                        .foregroundColor(theme.color("fg-muted"))
                    AlasButton(
                        title: avatarPresetLoading ? "Loading…" : "Use",
                        action: useAvatarPreset
                    )
                    .disabled(avatarPresetData == nil || avatarPresetLoading)
                }
            } else if avatarPresetError {
                Text("Avatar preset unavailable")
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-faint"))
            }
        }
    }

    private var readOnlyPath: some View {
        Text(RemotePath.display(path))
            .foregroundColor(theme.color("fg"))
            .font(scale.meta.font(design: .monospaced))
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, scale.space[3])
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .background(theme.color("bg-1"))
            .overlay(
                RoundedRectangle(cornerRadius: scale.radius.medium)
                    .strokeBorder(theme.color("line"), lineWidth: 0.5)
            )
            .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
    }

    private func sshConnectionIssueField(_ issue: SSHConnectionIssue) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: issue.kind == .needsInteraction ? "terminal" : "exclamationmark.triangle")
                    .font(scale.titleFont)
                    .foregroundColor(issue.kind == .needsInteraction ? theme.color("accent") : .red)
                    .frame(width: 18, height: 18)
                VStack(alignment: .leading, spacing: 3) {
                    Text(issue.title)
                        .font(scale.meta.font(weight: .semibold))
                        .foregroundColor(theme.color("fg"))
                    Text(issue.message)
                        .font(scale.metaFont)
                        .foregroundColor(theme.color("fg-muted"))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if issue.kind == .needsInteraction {
                    AlasButton(
                        title: "Connect",
                        icon: "terminal",
                        style: .primary,
                        action: startSSHSetup
                    )
                }
            }
            if !issue.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                DisclosureGroup("SSH details") {
                    copyableSSHDetail(issue.detail)
                        .padding(.top, scale.space[2])
                }
                .font(scale.metaFont)
                .foregroundColor(theme.color("fg-dim"))
            }
        }
        .padding(scale.space[3])
        .background(theme.color("bg-0"))
        .overlay(
            RoundedRectangle(cornerRadius: scale.radius.medium)
                .strokeBorder(theme.color("line"), lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
    }

    private func copyableSSHDetail(_ detail: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(detail.trimmingCharacters(in: .whitespacesAndNewlines))
                .font(scale.caption.font(weight: .regular, design: .monospaced))
                .foregroundColor(theme.color("fg-muted"))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: { copyToPasteboard(detail) }) {
                Image(systemName: "doc.on.doc")
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-dim"))
            }
            .buttonStyle(.plain)
            .help("Copy SSH details")
            .accessibilityLabel("Copy SSH details")
        }
    }

    private func errorField(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(message)
                .font(scale.metaFont)
                .foregroundColor(.red)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: {
                copyToPasteboard(message)
            }) {
                Image(systemName: "doc.on.doc")
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-dim"))
            }
            .buttonStyle(.plain)
            .help("Copy error")
            .accessibilityLabel("Copy error message")
        }
        .padding(scale.space[2])
        .background(theme.color("bg-0"))
        .overlay(
            RoundedRectangle(cornerRadius: scale.radius.medium)
                .strokeBorder(theme.color("line"), lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
    }

    private func copyToPasteboard(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private var startupScriptsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Startup scripts")
                .font(scale.meta.font(weight: .semibold))
                .foregroundColor(theme.color("fg"))
            Text("Approved repository hooks run between global and project scripts when this project inherits or appends.")
                .font(scale.metaFont)
                .foregroundColor(theme.color("fg-muted"))
            VStack(alignment: .leading, spacing: 8) {
                Text("Session open script")
                    .font(scale.meta.font(weight: .medium))
                    .foregroundColor(theme.color("fg"))
                Picker("Session open script", selection: $sessionOpenMode) {
                    ForEach(startupOptions, id: \.0) { option in
                        Text(option.1).tag(option.0)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                repoHookStatusRow(for: .sessionOpen)
                if sessionOpenMode == .appendToGlobal || sessionOpenMode == .overrideGlobal {
                    ProjectStartupScriptEditor(text: $sessionOpenScript, minHeight: 60)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Worktree create script")
                    .font(scale.meta.font(weight: .medium))
                    .foregroundColor(theme.color("fg"))
                Picker("Worktree create script", selection: $worktreeCreateMode) {
                    ForEach(startupOptions, id: \.0) { option in
                        Text(option.1).tag(option.0)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                repoHookStatusRow(for: .worktreeCreate)
                if worktreeCreateMode == .appendToGlobal || worktreeCreateMode == .overrideGlobal {
                    ProjectStartupScriptEditor(text: $worktreeCreateScript, minHeight: 60)
                }
            }
        }
    }

    /// Worktree VMs run only for git projects on this Mac, and the settings
    /// apply to worktrees created later, so they're shown when editing one.
    private var showsWorktreeVMSection: Bool {
        guard case .edit(let project) = mode else { return false }
        return !project.isFolder && project.host == nil
    }

    @ViewBuilder
    private var worktreeVMSection: some View {
        if showsWorktreeVMSection {
            VStack(alignment: .leading, spacing: 12) {
                Text("Worktree VMs")
                    .font(scale.meta.font(weight: .semibold))
                    .foregroundColor(theme.color("fg"))
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Give new worktrees a macOS VM", isOn: $vmForNewWorktrees)
                        .toggleStyle(.checkbox)
                        .font(scale.metaFont)
                    Text("Created on demand otherwise (agent's first call or the VM tab)."
                        + (vmRepoDefaults.forNewWorktrees == nil ? "" : " The repo's .alas/config.json sets the default."))
                        .font(scale.metaFont)
                        .foregroundColor(theme.color("fg-muted"))
                }
                if WorktreeVMManager.isSupported, case .edit(let original) = mode {
                    let project = state.projects.first { $0.id == original.id } ?? original
                    ForEach([VMGuestOS.macOS, .linux], id: \.self) { guest in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(Self.playbookLine(vmPlaybooks[guest] ?? .none, guest: guest))
                                    .font(scale.metaFont)
                                    .foregroundColor(theme.color("fg-muted"))
                                if case .playbook(let playbook) = vmPlaybooks[guest] {
                                    AlasButton(title: "Open", compact: true) { openPlaybook(playbook, of: project) }
                                }
                            }
                            ProjectVMBaseStatusText(
                                state: state, project: project, guest: guest, selection: projectBaseSelection(project.id, guest: guest),
                                playbook: vmPlaybooks[guest] ?? .none)
                            AlasButton(title: guest == .linux ? "Customize Linux base…" : "Customize macOS base…", compact: true) {
                                openWindow(id: ProjectVMBaseWindow.sceneID, value: ProjectVMBaseWindow.Target(projectID: project.id, guest: guest))
                            }
                        }
                    }
                    if let legacyScript {
                        VMCallout(
                            title: "Alas no longer runs your guest setup script",
                            message: "Move it into .alas/vm/macos.local.yml or linux.local.yml, for example as an ansible.builtin.script task."
                        ) {} actions: {
                            AlasButton(title: "Copy script", compact: true) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(legacyScript, forType: .string)
                            }
                            AlasButton(title: "Dismiss", compact: true) {
                                state.projectsManager.dismissLegacyVMGuestSetupScript(projectId: original.id)
                                state.saveProjects()
                                self.legacyScript = nil
                            }
                        }
                    }
                }
                if vmRepoDefaults.hasLegacyScript {
                    Text("This repo's .alas/vm-setup.sh is no longer run. Move its steps into .alas/vm/macos.yml or linux.yml.")
                        .font(scale.metaFont)
                        .foregroundColor(theme.color("fg-muted"))
                }
            }
            // A playbook may have been edited in another app, while this or another section showed.
            .onAppear(perform: reloadVMPlaybooks)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                reloadVMPlaybooks()
            }
        }
    }

    private func reloadVMPlaybooks() {
        guard case .edit(let original) = mode else { return }
        loadVMPlaybooks(state.projects.first { $0.id == original.id } ?? original)
    }

    /// Resolves both guests' playbooks; the resolver reads the trees, so this never runs in `body`.
    private func loadVMPlaybooks(_ project: ProjectConfig) {
        vmPlaybooks = [.macOS: state.vmPlaybookSource(for: project, guest: .macOS),
                       .linux: state.vmPlaybookSource(for: project, guest: .linux)]
    }

    /// Opens a guest's playbook entry in Alas's editor when the project's primary worktree is
    /// known, else in the default app.
    private func openPlaybook(_ playbook: VMPlaybook, of project: ProjectConfig) {
        let relativePath = "\(VMPlaybookResolver.relativeDirectory)/\(playbook.entry)"
        if let primary = state.projectsManager.worktrees(projectId: project.id)
            .first(where: { state.projectsManager.isMain($0, in: project) }) {
            state.openFile(relativePath: relativePath, worktreeId: primary.id)
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: project.path, isDirectory: true).appendingPathComponent(relativePath))
        }
    }

    /// The project settings line that says which playbook a guest's new VMs run.
    static func playbookLine(_ source: VMPlaybookSource, guest: VMGuestOS) -> String {
        let kind = guest == .linux ? "Linux" : "macOS"
        switch source {
        case .none:
            return "\(kind) playbook: none. Add .alas/vm/\(guest.wireName).yml to provision new \(kind) VMs."
        case .invalid(let reason):
            return "\(kind) playbook can't run: \(reason)"
        case .playbook(let playbook):
            let mine = playbook.entry.hasSuffix(".local.yml") ? " (only you)" : ""
            return "\(kind) playbook: .alas/vm/\(playbook.entry)\(mine) · \(playbook.files.count) files"
        }
    }

    private func projectBaseSelection(_ projectID: String, guest: VMGuestOS) -> ProjectVMBaseStore.State? {
        _ = state.vmManager.projectBaseRevision
        return try? state.vmManager.projectBaseStatus(projectID: projectID, guest: guest)
    }

    /// Per-project PR shepherd rules. Shown only when editing a git project:
    /// the shepherd does not run for folders.
    @ViewBuilder
    private var shepherdSection: some View {
        if case .edit(let project) = mode, !project.isFolder {
            VStack(alignment: .leading, spacing: 12) {
                Text("PR shepherd")
                    .font(scale.meta.font(weight: .semibold))
                    .foregroundColor(theme.color("fg"))
                Text("Instructions and required reviewers Alas uses when it fixes or merges this project's pull requests.")
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-muted"))
                if let shepherdRulesOverride {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.text")
                            .font(scale.caption.font(weight: .regular))
                        Text("Overridden by \(shepherdRulesOverride)")
                            .font(scale.metaFont)
                    }
                    .foregroundStyle(theme.color("warn"))
                    .help("The repository file wins over these settings. Remove or rename it to use them.")
                    .accessibilityElement(children: .combine)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Instructions")
                        .font(scale.meta.font(weight: .medium))
                        .foregroundColor(theme.color("fg"))
                    ProjectStartupScriptEditor(
                        text: $shepherdInstructions,
                        minHeight: 80,
                        placeholder: """
                        Only what Alas can't know about this repository, for example:
                        Our review bot comments within 10 minutes of each push. Address its findings before waiting for CI.
                        CI takes about 40 minutes and a new push cancels the run in flight, so batch fixes into one push.
                        Run only the affected test suites locally.
                        """
                    )
                        .accessibilityLabel("PR shepherd instructions")
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Required reviewers")
                        .font(scale.meta.font(weight: .medium))
                        .foregroundColor(theme.color("fg"))
                    Text("Logins that must review the current head before auto-merge.")
                        .font(scale.metaFont)
                        .foregroundColor(theme.color("fg-muted"))
                    ForEach(shepherdRequiredReviewers.indices, id: \.self) { index in
                        HStack(spacing: 8) {
                            AlasField(
                                text: shepherdReviewerBinding(at: index),
                                placeholder: "chatgpt-codex-connector"
                            )
                            MCPServerIconButton(icon: "trash", tooltip: "Remove reviewer") {
                                guard shepherdRequiredReviewers.indices.contains(index) else { return }
                                shepherdRequiredReviewers.remove(at: index)
                            }
                        }
                    }
                    AlasButton(title: "Add Reviewer", icon: "plus", style: .subtle) {
                        shepherdRequiredReviewers.append("")
                    }
                }
            }
        }
    }

    private func shepherdReviewerBinding(at index: Int) -> Binding<String> {
        Binding(
            get: { shepherdRequiredReviewers.indices.contains(index) ? shepherdRequiredReviewers[index] : "" },
            set: { value in
                guard shepherdRequiredReviewers.indices.contains(index) else { return }
                shepherdRequiredReviewers[index] = value
            }
        )
    }

    /// Trimmed instructions, and reviewers without blanks, a leading `@`, or
    /// case-insensitive duplicates. Empty settings clear the stored value.
    private var draftShepherdSettings: ProjectShepherdSettings {
        var seen = Set<String>()
        let reviewers = shepherdRequiredReviewers.compactMap { raw -> String? in
            var login = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if login.hasPrefix("@") { login.removeFirst() }
            guard !login.isEmpty, seen.insert(login.lowercased()).inserted else { return nil }
            return login
        }
        return ProjectShepherdSettings(
            instructions: shepherdInstructions.trimmingCharacters(in: .whitespacesAndNewlines),
            requiredReviewers: reviewers
        )
    }

    /// Per-project review-before-push settings, under the PR shepherd block
    /// and shown for the same projects.
    @ViewBuilder
    private var codeReviewSection: some View {
        if case .edit(let project) = mode, !project.isFolder {
            VStack(alignment: .leading, spacing: 12) {
                Text("Code review")
                    .font(scale.meta.font(weight: .semibold))
                    .foregroundColor(theme.color("fg"))
                VStack(alignment: .leading, spacing: 8) {
                    Text("Reviewer")
                        .font(scale.meta.font(weight: .medium))
                        .foregroundColor(theme.color("fg"))
                    AgentModelPicker(
                        choice: $codeReviewReviewer,
                        allowsSameAsSession: true,
                        inheritLabel: "Use global setting · " + AgentModelPicker.label(
                            for: state.config.changes.codeReview.reviewer,
                            agents: state.agentRegistry.enabled(),
                            modelCatalog: state.acpModelCatalog
                        ),
                        agents: RepositoryAgentMenuPolicy.acpAgents(
                            from: state.enabledAgents(forProjectId: project.id)
                        ),
                        modelCatalog: state.acpModelCatalog,
                        picksReviewer: true,
                        previewOptions: { await state.previewACPAgentOptions(agentID: $0) },
                        modelCuration: { state.modelCurationControls(agentID: $0) }
                    )
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Instructions")
                        .font(scale.meta.font(weight: .medium))
                        .foregroundColor(theme.color("fg"))
                    ProjectStartupScriptEditor(text: $codeReviewInstructions, minHeight: 80)
                        .accessibilityLabel("Code review instructions")
                    Text("Added after the global prompt and .alas/code-review.md, for you alone.")
                        .font(scale.metaFont)
                        .foregroundColor(theme.color("fg-muted"))
                }
                ForEach(codeReviewRepoFiles, id: \.self) { status in
                    codeReviewRepoFileLine(status)
                }
            }
            .task(id: project.id) { await loadCodeReviewRepoFiles(project) }
        }
    }

    @ViewBuilder
    private func codeReviewRepoFileLine(_ status: CodeReviewRepoFileStatus) -> some View {
        switch status {
        case .found(let file):
            Text("✓ \(file) found in the repo, added too")
                .font(scale.metaFont)
                .foregroundColor(theme.color("fg-muted"))
        case .unreadable(let file):
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                    .font(scale.caption.font(weight: .regular))
                Text("Couldn't read \(file)")
                    .font(scale.metaFont)
            }
            .foregroundStyle(theme.color("warn"))
            .accessibilityElement(children: .combine)
        }
    }

    /// Trimmed instructions; empty settings clear the stored value.
    private var draftCodeReviewSettings: ProjectCodeReviewSettings {
        ProjectCodeReviewSettings(
            reviewer: codeReviewReviewer,
            instructions: codeReviewInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    /// Reads the repo files from the project's primary checkout once per
    /// project, not on every return to the Automation tab.
    private func loadCodeReviewRepoFiles(_ project: ProjectConfig) async {
        guard codeReviewRepoFilesProjectID != project.id else { return }
        let root = URL(fileURLWithPath: project.path, isDirectory: true)
        var statuses: [CodeReviewRepoFileStatus] = []
        do {
            let instructions = try await CodeReviewInstructionsResolver.load(worktreePath: root, projectInstructions: nil)
            if instructions.repoFile != nil { statuses.append(.found(CodeReviewInstructions.repoFilePath)) }
            if instructions.localFile != nil { statuses.append(.found(CodeReviewInstructions.localFilePath)) }
        } catch {
            statuses = [.unreadable(Self.unreadableCodeReviewFile(error))]
        }
        guard !Task.isCancelled else { return }
        codeReviewRepoFiles = statuses
        codeReviewRepoFilesProjectID = project.id
    }

    /// The file a failed load names. The repo file is read first, so an
    /// error that names neither is the repo file's.
    private static func unreadableCodeReviewFile(_ error: Error) -> String {
        let failedName = (error as? ShepherdRulesReadError)?.file
            ?? (error as? CocoaError)?.filePath.map { URL(fileURLWithPath: $0).lastPathComponent }
        let localName = URL(fileURLWithPath: CodeReviewInstructions.localFilePath).lastPathComponent
        return failedName == localName ? CodeReviewInstructions.localFilePath : CodeReviewInstructions.repoFilePath
    }

    /// Reads only the repo files (no project settings), so any non-`none`
    /// source means a file overrides this section.
    private func loadShepherdRulesOverride() {
        guard case .edit(let project) = mode, !project.isFolder else { return }
        let root = URL(fileURLWithPath: project.path, isDirectory: true)
        Task {
            guard let rules = try? await ShepherdRulesResolver.load(worktreePath: root, projectSettings: nil) else { return }
            shepherdRulesOverride = rules.source == .none ? nil : rules.sourceLabel
        }
    }

    private func repoHookScriptMode(for event: RepoHookEvent) -> ProjectStartupScriptMode {
        switch event {
        case .sessionOpen: sessionOpenMode
        case .worktreeCreate: worktreeCreateMode
        }
    }

    @ViewBuilder
    private func repoHookStatusRow(for event: RepoHookEvent) -> some View {
        let presentation = repoHookPresentations[event] ?? .checkAfterRepositoryAvailable
        HStack(alignment: .firstTextBaseline) {
            Text("\(event.relativePath): \(presentation.summary)")
                .font(scale.metaFont)
                .foregroundStyle(theme.color("fg-muted"))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            switch presentation.action(for: repoHookScriptMode(for: event)) {
            case .some(.review):
                Button("Review") { reviewRepoHook(event) }
                    .buttonStyle(.borderless)
                    .font(scale.meta.font(weight: .medium))
            case .some(.retry):
                Button("Retry") { reviewRepoHook(event) }
                    .buttonStyle(.borderless)
                    .font(scale.meta.font(weight: .medium))
            case nil:
                EmptyView()
            }
        }
    }

    private func refreshRepoHookPresentations() {
        repoHookInspectionTask?.cancel()
        repoHookReviewTask?.cancel()
        pendingRepoHookApprovals.select(repoHookApprovalTarget)
        let requestID = UUID()
        repoHookInspectionID = requestID
        repoHookInspectionTask = Task {
            await loadRepoHookPresentations(requestID: requestID)
        }
    }

    private func reviewRepoHook(_ event: RepoHookEvent) {
        guard let inspection = hookInspection, let approvalTarget = repoHookApprovalTarget else { return }
        repoHookReviewTask?.cancel()
        let requestID = repoHookInspectionID
        repoHookReviewTask = Task {
            while !Task.isCancelled, requestID == repoHookInspectionID {
                switch await state.repoHookLoader.load(
                    event: event,
                    worktreeRoot: inspection.path,
                    host: inspection.host
                ) {
                case .missing, .empty:
                    guard requestID == repoHookInspectionID else { return }
                    repoHookPresentations[event] = .notFound
                    return
                case let .failed(source, message):
                    guard requestID == repoHookInspectionID else { return }
                    let decision = await state.repoHookApprovalQueue.requestFailureDecision(
                        failure: .init(event: event, source: source, message: message),
                        context: .projectSettings
                    )
                    guard requestID == repoHookInspectionID else { return }
                    switch decision {
                    case .retry, .approve:
                        continue
                    case .skip, .cancel:
                        repoHookPresentations[event] = .unreadable(message)
                        return
                    }
                case let .loaded(hook):
                    guard requestID == repoHookInspectionID else { return }
                    if state.projectsManager.isRepoHookApproved(projectId: inspection.projectID, hash: hook.hash)
                        || pendingRepoHookApprovals.contains(hook.hash, for: approvalTarget) {
                        repoHookPresentations[event] = .approved(hook)
                        await state.repoHookApprovalQueue.requestReview(hook: hook)
                        guard requestID == repoHookInspectionID else { return }
                        return
                    }
                    guard repoHookScriptMode(for: event).usesInheritedScripts else {
                        repoHookPresentations[event] = .approvalRequired(hook)
                        return
                    }
                    let decision = await state.repoHookApprovalQueue.requestDecision(
                        hook: hook,
                        projectID: inspection.projectID,
                        context: .projectSettings
                    )
                    guard requestID == repoHookInspectionID else { return }
                    switch decision {
                    case .approve:
                        guard repoHookScriptMode(for: event).usesInheritedScripts else {
                            repoHookPresentations[event] = .approvalRequired(hook)
                            return
                        }
                        do {
                            if case .edit = mode {
                                try state.persistRepoHookApproval(projectId: inspection.projectID, hash: hook.hash)
                            } else {
                                pendingRepoHookApprovals.approve(hook.hash, for: approvalTarget)
                            }
                            repoHookPresentations[event] = .approved(hook)
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                        return
                    case .retry:
                        continue
                    case .skip, .cancel:
                        return
                    }
                }
            }
        }
    }

    private func loadRepoHookPresentations(requestID: UUID) async {
        guard let inspection = hookInspection else {
            guard requestID == repoHookInspectionID else { return }
            repoHookPresentations = Dictionary(uniqueKeysWithValues: RepoHookEvent.allCases.map {
                ($0, RepoHookPresentation.checkAfterRepositoryAvailable)
            })
            return
        }
        let approvalTarget = RepoHookApprovalTarget(
            projectID: inspection.projectID,
            path: inspection.path,
            host: inspection.host
        )
        var loaded: [RepoHookEvent: RepoHookPresentation] = [:]
        for event in RepoHookEvent.allCases {
            let result = await state.repoHookLoader.load(event: event, worktreeRoot: inspection.path, host: inspection.host)
            guard requestID == repoHookInspectionID, !Task.isCancelled else { return }
            loaded[event] = RepoHookPresentation.make(result: result) {
                state.projectsManager.isRepoHookApproved(projectId: inspection.projectID, hash: $0)
                    || pendingRepoHookApprovals.contains($0, for: approvalTarget)
            }
        }
        guard requestID == repoHookInspectionID else { return }
        repoHookPresentations = loaded
    }

    private var hookInspection: (path: URL, host: String?, projectID: String)? {
        switch mode {
        case let .edit(project):
            return (URL(fileURLWithPath: project.path), project.host, project.id)
        case .add:
            guard (location == .local || location == .remoteSSH), !path.isEmpty else { return nil }
            return (URL(fileURLWithPath: path), location == .remoteSSH ? sshHost : nil, pendingProjectId)
        }
    }

    private var repoHookApprovalTarget: RepoHookApprovalTarget? {
        guard let inspection = hookInspection else { return nil }
        return RepoHookApprovalTarget(
            projectID: inspection.projectID,
            path: inspection.path,
            host: inspection.host
        )
    }

    private var integrationsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Integrations")
                .font(scale.meta.font(weight: .semibold))
                .foregroundColor(theme.color("fg"))
            HStack(spacing: 8) {
                Text(mcpServers.isEmpty ? "No MCP servers configured" : "\(mcpServers.count) MCP server\(mcpServers.count == 1 ? "" : "s") configured")
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-dim"))
                Spacer()
                AlasButton(title: "Manage MCP Servers…", icon: "slider", action: {
                    mcpManagerPresented = true
                })
            }
        }
    }

    private func populateInitialValues() {
        switch mode {
        case .add:
            cloneRootPath = state.config.repositoryCloneRootPath
        case .edit(let project):
            path = project.path
            name = project.name
            worktreeBranchTemplate = project.worktreeBranchTemplate ?? ""
            iconMode = project.icon.mode
            iconColor = project.icon.color
            if project.icon.transparentBackground {
                iconFill = .none
            } else if let gradient = project.icon.gradient {
                iconFill = .gradient
                gradientStops = gradient.stops
                gradientDirection = gradient.direction
            } else {
                iconFill = .solid
            }
            iconLabel = project.icon.label ?? ""
            iconSymbolName = project.icon.symbolName ?? "folder"
            iconEmoji = project.icon.emoji ?? "🚀"
            iconImagePath = project.icon.imagePath
            sessionOpenMode = project.startupScripts.sessionOpenMode
            sessionOpenScript = project.startupScripts.sessionOpenScript
            worktreeCreateMode = project.startupScripts.worktreeCreateMode
            worktreeCreateScript = project.startupScripts.worktreeCreateScript
            agentSettings = project.startupScripts
            mcpServers = project.mcpServers
            shepherdInstructions = project.shepherd?.instructions ?? ""
            vmRepoDefaults = state.repoVMDefaults(for: project)
            loadVMPlaybooks(project)
            legacyScript = project.vmGuestSetupScript
            vmForNewWorktrees = state.effectiveVMForNewWorktrees(for: project)
            shepherdRequiredReviewers = project.shepherd?.requiredReviewers ?? []
            codeReviewReviewer = project.codeReview?.reviewer
            codeReviewInstructions = project.codeReview?.instructions ?? ""
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            path = url.path
        }
    }

    private func chooseCloneFolder() {
        _ = pickCloneFolder()
    }

    private func pickCloneFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        cloneRootPath = url.path
        if state.config.repositoryCloneRootPath.isEmpty {
            state.config.repositoryCloneRootPath = url.path
            state.saveConfig()
        }
        return url
    }

    private func chooseProjectIconImage() {
        imagePickerPresented = true
    }

    private func loadProjectIconImage(from url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            try ProjectIconImageStaging.validateFileSize(at: url)
            let data = try Data(contentsOf: url)
            let staged = try ProjectIconImageStaging.stage(
                data: data,
                projectId: existingProjectIdForIconStorage()
            )
            iconImagePath = staged.imagePath
            iconMode = .image
            repoIconSelected = false
            errorMessage = nil
        } catch let stagingError as ProjectIconImageStaging.StagingError {
            errorMessage = stagingError.userMessage
        } catch {
            errorMessage = "Couldn't load that image. Please try another file."
        }
    }

    private func suggestName(for newPath: String) async {
        guard !newPath.isEmpty else { return }
        let url = URL(fileURLWithPath: newPath)
        if isFolderProject {
            if name.isEmpty { name = url.lastPathComponent }
            return
        }
        let svc = GitService()
        if (try? await svc.isGitRepository(url)) == true {
            if let suggested = try? await svc.suggestProjectName(url), name.isEmpty {
                name = suggested
            }
        }
    }

    private func loadSSHHosts() {
        sshHostsLoading = true
        Task {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let parsed = await Task.detached { SSHConfigParser.parse(home: home) }.value
            sshHosts = parsed
            sshHostsLoading = false
        }
    }

    private func loadRepositoryCatalogIfNeeded() {
        guard let host = location.repositoryHost else { return }
        if let repositories = repositoryCatalogs[host] {
            showCachedRepositoryCatalog(repositories)
        } else {
            loadRepositoryCatalog(force: false)
        }
    }

    private func loadRepositoryCatalog(force: Bool) {
        guard let host = location.repositoryHost else { return }
        if !force, let repositories = repositoryCatalogs[host] {
            showCachedRepositoryCatalog(repositories)
            return
        }
        catalogTask?.cancel()
        repositoryCatalogLoading = true
        catalogErrorMessage = nil
        catalogTask = Task {
            do {
                let repositories = try await RepositoryImportService().repositories(for: host)
                guard !Task.isCancelled, location.repositoryHost == host else { return }
                repositoryCatalogs[host] = repositories
                displayedRepositories = RepositoryImportService.filter(repositories, query: repositorySearch)
            } catch {
                guard !Task.isCancelled, location.repositoryHost == host else { return }
                catalogErrorMessage = error.localizedDescription
            }
            if location.repositoryHost == host {
                repositoryCatalogLoading = false
            }
        }
    }

    private func showCachedRepositoryCatalog(_ repositories: [RemoteRepository]) {
        catalogTask?.cancel()
        catalogTask = nil
        repositoryCatalogLoading = false
        catalogErrorMessage = nil
        displayedRepositories = RepositoryImportService.filter(repositories, query: repositorySearch)
    }

    private func refreshDisplayedRepositories() {
        guard let host = location.repositoryHost, let repositories = repositoryCatalogs[host] else { return }
        displayedRepositories = RepositoryImportService.filter(repositories, query: repositorySearch)
    }

    private func existingProjectIdForIconStorage() -> String {
        if case .edit(let project) = mode { return project.id }
        return pendingProjectId
    }

    private func loadAvatarPresetIfAvailable() async {
        let requestId = UUID()
        avatarPresetRequestId = requestId
        avatarPreset = nil
        avatarPresetData = nil
        avatarPresetError = false
        avatarPresetLoading = false

        guard let repoURL = currentAvatarPresetRepoURL() else { return }
        let requestedPath = repoURL.path

        avatarPresetLoading = true
        defer {
            if avatarPresetRequestId == requestId {
                avatarPresetLoading = false
            }
        }

        do {
            let remotes = try await GitService().remotes(worktreePath: repoURL)
            guard let preset = ProjectAvatarPresetProvider.candidate(from: remotes) else { return }
            let data = try await ProjectAvatarPresetProvider.fetch(preset)
            guard avatarPresetRequestId == requestId,
                  currentAvatarPresetRepoURL()?.path == requestedPath
            else {
                return
            }
            avatarPreset = preset
            avatarPresetData = data
        } catch {
            if avatarPresetRequestId == requestId {
                avatarPresetError = true
            }
        }
    }

    private func currentAvatarPresetRepoURL() -> URL? {
        switch mode {
        case .add:
            guard !path.isEmpty, !isFolderProject else { return nil }
            return URL(fileURLWithPath: path)
        case .edit(let project):
            guard !project.isFolder else { return nil }
            return URL(fileURLWithPath: project.path)
        }
    }

    /// Looks for the chosen local repo's own icon (`.alas/config.json`'s
    /// `icon.image`, else `.alas/icon.<ext>`) and offers it as a choice,
    /// selecting it while the icon is still the untouched default.
    private func refreshRepoIcon() {
        guard case .add = mode else { return }
        let wasSelected = usesRepoIcon
        let previous = repoIcon
        repoIcon = discoverRepoIcon()
        if let repoIcon, wasSelected || draftIconIsUntouched {
            iconImagePath = repoIcon.imagePath
            iconMode = .image
            repoIconSelected = true
        } else if wasSelected {
            iconImagePath = nil
            iconMode = .letter
            repoIconSelected = false
        }
        discardSupersededPreview(previous)
    }

    /// Each folder change stages another preview under the pending id. Drop
    /// the one just replaced unless the draft still points at that file (a
    /// custom image with identical bytes shares its content-addressed path).
    private func discardSupersededPreview(_ previous: RepoIconOption?) {
        guard let previous,
              previous.imagePath != repoIcon?.imagePath,
              previous.imagePath != iconImagePath
        else { return }
        try? FileManager.default.removeItem(
            at: ProjectIconImageStaging.url(for: previous.imagePath, root: state.repoIconStagingRoot)
        )
    }

    /// The dialog stages icon previews under its pending project id. When no
    /// project ends up with that id, nothing references them, so they go with
    /// the dialog instead of accumulating per abandoned Add flow. After a
    /// successful add, only a repo preview the project does not use is dropped:
    /// the selected one must stay because the sidebar's cached repo icon
    /// points at it.
    private func discardAbandonedStagedIcons() {
        guard case .add = mode else { return }
        let dir = state.repoIconStagingRoot.appendingPathComponent(pendingProjectId, isDirectory: true)
        guard let project = state.projectsManager.projects.first(where: { $0.id == pendingProjectId }) else {
            try? FileManager.default.removeItem(at: dir)
            return
        }
        guard let preview = repoIcon, !usesRepoIcon, preview.imagePath != project.icon.imagePath else { return }
        try? FileManager.default.removeItem(
            at: ProjectIconImageStaging.url(for: preview.imagePath, root: state.repoIconStagingRoot)
        )
    }

    private func discoverRepoIcon() -> RepoIconOption? {
        guard location == .local, !path.isEmpty else { return nil }
        let checkout = URL(fileURLWithPath: path, isDirectory: true)
        let resolution = RepoIconResolver.resolve(
            appIcon: .default(),
            projectID: pendingProjectId,
            repoConfig: state.repoConfig(worktreeRoot: checkout),
            primaryCheckout: checkout,
            store: state.repoConfigStore,
            stagingRoot: state.repoIconStagingRoot
        )
        guard let source = resolution.sourceURL, let imagePath = resolution.icon.imagePath else { return nil }
        return RepoIconOption(imagePath: imagePath, fileName: source.lastPathComponent)
    }

    private var draftIconIsUntouched: Bool {
        !RepoIconResolver.iconIsExplicit(draftIcon)
    }

    private func useRepoIcon() {
        guard let repoIcon else { return }
        iconImagePath = repoIcon.imagePath
        iconMode = .image
        repoIconSelected = true
        errorMessage = nil
    }

    private func useAvatarPreset() {
        guard let data = avatarPresetData else { return }
        do {
            let staged = try ProjectIconImageStaging.stage(
                data: data,
                projectId: existingProjectIdForIconStorage()
            )
            iconImagePath = staged.imagePath
            iconMode = .image
            repoIconSelected = false
            errorMessage = nil
        } catch let stagingError as ProjectIconImageStaging.StagingError {
            errorMessage = stagingError.userMessage
        } catch {
            errorMessage = "Couldn't save that avatar. Please try another image."
        }
    }

    private func confirm() {
        switch mode {
        case .add:
            if location.clonesRepository && cloneRootPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard pickCloneFolder() != nil else { return }
            }
            if location.clonesRepository && state.config.repositoryCloneRootPath.isEmpty {
                state.config.repositoryCloneRootPath = cloneRootPath
                state.saveConfig()
            }
            isValidating = true
            errorMessage = nil
            sshConnectionIssue = nil
            cloneTask = Task {
                if location.clonesRepository {
                    await cloneAndAddProject()
                } else {
                    await addProject(afterInteractiveSetup: false)
                }
                isValidating = false
                cloneTask = nil
            }
        case .edit(let project):
            if showsWorktreeVMSection {
                state.projectsManager.setVMSettings(
                    projectId: project.id, forNewWorktrees: vmForNewWorktrees,
                    repoForNewWorktrees: vmRepoDefaults.forNewWorktrees)
            }
            state.updateProject(
                id: project.id,
                name: name,
                icon: draftIcon,
                startupScripts: draftStartupScripts,
                mcpServers: mcpServers,
                worktreeBranchTemplate: worktreeBranchTemplate,
                shepherd: draftShepherdSettings,
                codeReview: draftCodeReviewSettings
            )
            presented = false
        }
    }

    private func cloneAndAddProject() async {
        let source: RepositoryCloneSource
        let repositoryName: String
        switch location {
        case .github:
            guard let repository = selectedRepository else { return }
            source = .github(repository.fullName)
            repositoryName = repository.name
        case .gitlab:
            guard let repository = selectedRepository else { return }
            source = .gitlab(repository.fullName)
            repositoryName = repository.name
        case .gitURL:
            guard let derivedName = RepositoryImportService.repositoryName(from: gitRemote) else { return }
            source = .gitURL(gitRemote.trimmingCharacters(in: .whitespacesAndNewlines))
            repositoryName = derivedName
        case .local, .remoteSSH:
            return
        }

        let expandedRoot = NSString(string: cloneRootPath).expandingTildeInPath
        let destination = URL(fileURLWithPath: expandedRoot, isDirectory: true)
            .appendingPathComponent(repositoryName, isDirectory: true)
        do {
            try await RepositoryImportService().clone(source, to: destination)
            if Task.isCancelled { return }
            path = destination.path
            do {
                try await state.addProject(
                    path: destination,
                    displayName: name,
                    icon: persistedIcon,
                    id: pendingProjectId,
                    startupScripts: draftStartupScripts,
                    mcpServers: mcpServers,
                    worktreeBranchTemplate: worktreeBranchTemplate,
                    approvedRepoHookHashes: pendingRepoHookApprovals.approvedHashes(for: repoHookApprovalTarget)
                )
                presented = false
            } catch {
                errorMessage = "Cloned to \(destination.path), but Alas couldn't add the project: \(error.localizedDescription)"
            }
        } catch {
            if !Task.isCancelled {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func cancel() {
        catalogTask?.cancel()
        cloneTask?.cancel()
        presented = false
    }

    private func addProject(afterInteractiveSetup: Bool) async {
        do {
            let url = URL(fileURLWithPath: path)
            try await state.addProject(
                path: url,
                displayName: name,
                icon: persistedIcon,
                host: location == .remoteSSH
                    ? sshHost.trimmingCharacters(in: .whitespacesAndNewlines)
                    : nil,
                kind: isFolderProject ? .folder : .git,
                id: pendingProjectId,
                startupScripts: draftStartupScripts,
                mcpServers: mcpServers,
                worktreeBranchTemplate: worktreeBranchTemplate,
                approvedRepoHookHashes: pendingRepoHookApprovals.approvedHashes(for: repoHookApprovalTarget)
            )
            sshSetup.isPresented = false
            presented = false
        } catch let validationError as RemoteRepoValidationError {
            switch validationError {
            case .connectionFailed(let detail):
                let issue = SSHConnectionIssue(
                    kind: afterInteractiveSetup ? .nonInteractiveUnavailable : .needsInteraction,
                    detail: detail
                )
                sshConnectionIssue = issue
                if afterInteractiveSetup {
                    sshSetup.markIncompatible(issue.message)
                }
            case .notARepository, .notADirectory:
                sshConnectionIssue = nil
                errorMessage = validationError.localizedDescription
                sshSetup.isPresented = false
            }
        } catch {
            sshConnectionIssue = nil
            errorMessage = error.localizedDescription
            sshSetup.isPresented = false
        }
    }

    private func startSSHSetup() {
        let host = sshHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return }
        errorMessage = nil
        if let failure = sshSetup.start(host: host, state: state, theme: theme, onConnected: {
            isValidating = true
            await addProject(afterInteractiveSetup: true)
            isValidating = false
        }) {
            sshConnectionIssue = nil
            errorMessage = failure
        }
    }
}

struct ProjectStartupScriptEditor: View {
    @Environment(\.designScale) private var scale
    @Binding var text: String
    let minHeight: CGFloat
    /// Shown while `text` is empty; never inserted into the text.
    var placeholder: String? = nil
    @Environment(\.theme) private var theme

    var body: some View {
        PairedTextEditor(
            text: $text,
            font: scale.meta.monospacedNSFont(),
            textColor: NSColor(theme.color("fg"))
        )
        .frame(minHeight: minHeight)
        .overlay(alignment: .topLeading) {
            if let placeholder, text.isEmpty {
                Text(placeholder)
                    .font(scale.meta.font(design: .monospaced))
                    .foregroundStyle(theme.color("fg-faint"))
                    // NSTextView's default line fragment padding.
                    .padding(.leading, scale.space[1])
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .padding(scale.space[2])
        .background(theme.color("bg-0"))
        .overlay(RoundedRectangle(cornerRadius: scale.radius.medium).strokeBorder(theme.color("line"), lineWidth: 0.5))
    }
}

/// Sets the sheet's initial size while allowing its detail pane to grow in both dimensions.
private struct ProjectSettingsSheetSizing: NSViewRepresentable {
    func makeNSView(context: Context) -> SizingView { SizingView() }

    func updateNSView(_ nsView: SizingView, context: Context) {}

    final class SizingView: NSView {
        private weak var configuredWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Wait until the hosting view has installed its sizing constraints.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window,
                      self.configuredWindow !== window else { return }
                self.configuredWindow = window
                let screenHeight = window.screen?.visibleFrame.height ?? 900
                let maximumHeight = max(480, screenHeight - 80)
                window.styleMask.insert(.resizable)
                window.contentMinSize = NSSize(width: 800, height: 480)
                window.contentMaxSize = NSSize(width: .greatestFiniteMagnitude, height: maximumHeight)
                window.setContentSize(NSSize(width: 800, height: min(660, maximumHeight)))
            }
        }
    }
}
