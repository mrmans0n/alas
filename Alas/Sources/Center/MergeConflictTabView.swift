import SwiftUI

struct MergeConflictTabView: View {
    @Environment(\.designScale) private var scale
    @Bindable var state: AppState
    let worktree: Worktree
    let tabState: MergeConflictTabState
    let onStartupRecoveryReady: () -> Void

    @State private var model: MergeConflictTabModel
    /// Whether the explanation bar shows each side's intent. Lifted out of
    /// `MergeConflictAnnotationStrip` so the choice survives navigating
    /// between conflicts.
    @State private var explanationExpanded = true
    @Environment(\.theme) var theme

    init(
        state: AppState,
        worktree: Worktree,
        tabState: MergeConflictTabState,
        onStartupRecoveryReady: @escaping () -> Void = {}
    ) {
        self.state = state
        self.worktree = worktree
        self.tabState = tabState
        self.onStartupRecoveryReady = onStartupRecoveryReady
        self._model = State(
            initialValue: MergeConflictTabModel(
                worktreePath: worktree.path,
                relativePath: tabState.relativePath,
                gitService: GitService(),
                agentBinaryUnavailable: { [state, worktree] target in
                    guard case .ssh = target else { return }
                    state.agentAvailabilityStore.invalidate(
                        target: target,
                        worktreePath: worktree.path.path
                    )
                    await state.loadAgentAvailability(for: worktree)
                }
            )
        )
    }

    var body: some View {
        ZStack {
            if model.notInConflictedState {
                MergeConflictResolvedEmptyView(
                    relativePath: tabState.relativePath,
                    onOpenFile: {
                        state.openFile(
                            relativePath: tabState.relativePath,
                            worktreeId: worktree.id
                        )
                    },
                    onCloseTab: {
                        state.closeTab(
                            worktreeId: worktree.id,
                            tabId: tabState.id
                        )
                    }
                )
            } else {
            VStack(spacing: 0) {
                MergeConflictToolbar(
                    conflictCount: model.conflictCount,
                    currentConflictIndex: model.currentConflictIndex,
                    isLoaded: model.conflictedFile != nil,
                    canRunAgent: model.conflictedFile != nil && model.conflictedFile?.isBinary == false,
                    agentBusy: model.agentBusy,
                    hasAgent: resolvedAgent != nil,
                    hasPendingProposal: model.agentProposal != nil,
                    showBase: showBaseBinding,
                    wordDiffMode: Binding(
                        get: { model.wordDiffMode },
                        set: { model.wordDiffMode = $0 }
                    ),
                    baseAvailable: model.hasBase,
                    canUndo: model.canUndo,
                    canRedo: model.canRedo,
                    onUndo: { model.undo() },
                    onRedo: { model.redo() },
                    onPrevious: { model.previousConflict() },
                    onNext: { model.nextConflict() },
                    onAskAgentResolve: {
                        guard let agent = resolvedAgent else { return }
                        let template = state.config.changes.mergeSingleResolvePrompt
                        Task {
                            await model.requestAgentResolveFile(
                                using: agent,
                                template: template,
                                language: fileLanguage,
                                target: agentExecutionTarget
                            )
                        }
                    },
                    onMarkResolved: {
                        Task {
                            do {
                                try await model.markFileResolved()
                                // Explicit refresh + tab close so the user
                                // gets immediate feedback that the file
                                // moved out of Conflicts. The FSEvents
                                // watcher would catch up eventually, but
                                // the debouncer + watcher latency made the
                                // change feel sticky.
                                await state.rightPaneStore.refresh(worktreeId: worktree.id)
                                state.closeTab(worktreeId: worktree.id, tabId: tabState.id)
                            } catch {
                                // markResolved is best-effort; the gitService
                                // logs the underlying error.
                            }
                        }
                    }
                )
                MergeConflictExplanationBar(model: model, explainer: explainer, isExpanded: $explanationExpanded)
                content
            }
            }
            if let proposal = model.agentProposal {
                MergeConflictAgentProposalView(
                    currentText: model.resultText,
                    proposedText: proposal,
                    fileExtension: fileExtension,
                    codeFontFamily: state.config.code.fontFamily,
                    codeFontSize: CGFloat(state.config.code.fontSize),
                    onApply: { model.applyAgentProposal() },
                    onCancel: { model.discardAgentProposal() }
                )
                .transition(.opacity)
            }
        }
        // Trigger a fresh load every time the view appears, not just on
        // first mount. `TabsManager.openMergeConflict` re-uses an existing
        // tab for the same path, so re-focusing after a second conflict on
        // the same file must re-read the three sides to avoid showing stale
        // resultText/regions from the prior conflict.
        .task(id: agentAvailabilityTaskID) {
            await state.loadAgentAvailability(for: worktree)
        }
        .task {
            await model.load()
            onStartupRecoveryReady()
        }
    }

    @ViewBuilder
    private var content: some View {
        if let loadError = model.loadError {
            errorBanner(loadError)
        } else if model.conflictedFile == nil {
            Spinner()
                .frame(width: 20, height: 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.conflictedFile?.isBinary == true {
            MergeConflictBinaryView(
                conflictedFile: model.conflictedFile!,
                worktreePath: worktree.path,
                loadGeneration: model.loadGeneration
            )
        } else {
            body3Columns
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
            Text(message)
                .font(scale.metaFont)
            Spacer()
            Button("Reload") {
                Task { await model.load() }
            }
            .buttonStyle(.bordered)
        }
        .padding(scale.space[2])
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.color("bg-2"))
    }

    private var body3Columns: some View {
        MergeView3Way(
            model: model,
            fileExtension: fileExtension,
            codeFontFamily: state.config.code.fontFamily,
            codeFontSize: CGFloat(state.config.code.fontSize),
            showBase: model.hasBase && tabState.showBase,
            onJumpToConflict: { idx in
                while (model.currentConflictIndex ?? 0) < idx { model.nextConflict() }
                while (model.currentConflictIndex ?? 0) > idx { model.previousConflict() }
            }
        )
    }

    private var fileExtension: String {
        LanguageRegistry.highlighterExtension(forPath: tabState.relativePath)
    }

    /// Resolves the agent to use for merge-conflict assistance from
    /// Settings → Changes → AI tool: the pinned agent, or on Automatic the
    /// first available one that runs prompt mode (`MergeAgent` needs it).
    /// Nil when AI is disabled or nothing is available.
    private var resolvedAgent: AgentDefinition? {
        RepositoryAgentSelectionPolicy.selection(
            selectedID: state.config.changes.aiToolId,
            availability: state.agentAvailability(for: worktree),
            where: \.supportsTerminal
        ).agent
    }

    private var agentExecutionTarget: AgentExecutionTarget {
        state.agentExecutionTarget(for: worktree)
    }

    private var agentAvailabilityTaskID: String {
        "\(agentExecutionTarget)\u{0000}\(worktree.path.path)\u{0000}\(state.agentAvailabilityGeneration(for: worktree))"
    }

    /// Best-effort language label for the agent prompts. Returns nil for
    /// extension-less paths so the prompts omit the language hint.
    private var fileLanguage: String? {
        let ext = fileExtension
        return ext.isEmpty ? nil : ext
    }

    private var explainer: MergeConflictExplainer {
        state.makeMergeConflictExplainer()
    }

    /// Writes the BASE-toggle back through TabsManager so the preference
    /// persists per-tab across app restarts.
    private var showBaseBinding: Binding<Bool> {
        Binding(
            get: { tabState.showBase },
            set: { newValue in
                state.tabs.updateMergeConflict(
                    worktreeId: tabState.worktreeId,
                    tabId: tabState.id
                ) { mutableState in
                    mutableState.showBase = newValue
                }
            }
        )
    }
}

/// The merge editor for a peer worktree's conflicted file: its sides read and
/// its result written on the host, and Ask Agent answered there by the host's
/// AI tool. Hunks are explained on this Mac's on-device model.
struct NativePeerMergeConflictView: View {
    let relativePath: String
    let explainer: MergeConflictExplainer
    let codeFontFamily: String
    let codeFontSize: CGFloat
    let onOpenFile: () -> Void
    /// After Mark Resolved went through: the Changes list is read again.
    let onResolved: () -> Void
    let onClose: () -> Void

    @State private var model: MergeConflictTabModel
    @State private var showBase = false
    @State private var explanationExpanded = true
    @State private var resolveError: String?
    @Environment(\.designScale) private var scale
    @Environment(\.theme) private var theme

    init(
        relativePath: String, source: MergeConflictSource, explainer: MergeConflictExplainer,
        codeFontFamily: String, codeFontSize: CGFloat,
        onOpenFile: @escaping () -> Void, onResolved: @escaping () -> Void, onClose: @escaping () -> Void
    ) {
        self.relativePath = relativePath
        self.explainer = explainer
        self.codeFontFamily = codeFontFamily
        self.codeFontSize = codeFontSize
        self.onOpenFile = onOpenFile
        self.onResolved = onResolved
        self.onClose = onClose
        // The worktree is on the host: nothing here reads its path.
        _model = State(initialValue: MergeConflictTabModel(
            worktreePath: URL(fileURLWithPath: "/"), relativePath: relativePath, source: source
        ))
    }

    var body: some View {
        ZStack {
            if model.notInConflictedState {
                MergeConflictResolvedEmptyView(relativePath: relativePath, onOpenFile: onOpenFile, onCloseTab: onClose)
            } else {
                VStack(spacing: 0) {
                    MergeConflictToolbar(
                        conflictCount: model.conflictCount,
                        currentConflictIndex: model.currentConflictIndex,
                        isLoaded: model.conflictedFile != nil,
                        canRunAgent: model.conflictedFile?.isBinary == false,
                        agentBusy: model.agentBusy,
                        // An older host can't run its AI tool for the editor.
                        hasAgent: model.sourceProposes,
                        hasPendingProposal: model.agentProposal != nil,
                        showBase: $showBase,
                        wordDiffMode: Binding(get: { model.wordDiffMode }, set: { model.wordDiffMode = $0 }),
                        baseAvailable: model.hasBase,
                        canUndo: model.canUndo,
                        canRedo: model.canRedo,
                        onUndo: { model.undo() },
                        onRedo: { model.redo() },
                        onPrevious: { model.previousConflict() },
                        onNext: { model.nextConflict() },
                        onAskAgentResolve: {
                            resolveError = nil
                            Task { await model.requestSourceProposal() }
                        },
                        onMarkResolved: markResolved
                    )
                    if let message = resolveError ?? model.agentError ?? model.loadError {
                        banner(message)
                    }
                    MergeConflictExplanationBar(model: model, explainer: explainer, isExpanded: $explanationExpanded)
                    content
                }
            }
            if let proposal = model.agentProposal {
                MergeConflictAgentProposalView(
                    currentText: model.resultText,
                    proposedText: proposal,
                    fileExtension: LanguageRegistry.highlighterExtension(forPath: relativePath),
                    codeFontFamily: codeFontFamily,
                    codeFontSize: codeFontSize,
                    onApply: { model.applyAgentProposal() },
                    onCancel: { model.discardAgentProposal() }
                )
                .transition(.opacity)
            }
        }
        .task { await model.load() }
    }

    @ViewBuilder
    private var content: some View {
        if model.loadError != nil {
            Spacer()
        } else if let file = model.conflictedFile {
            if file.isBinary {
                Text("A binary file can't be merged here. Use ours or Use theirs in the Conflicts list, then Mark Resolved.")
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-muted"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                MergeView3Way(
                    model: model,
                    fileExtension: LanguageRegistry.highlighterExtension(forPath: relativePath),
                    codeFontFamily: codeFontFamily,
                    codeFontSize: codeFontSize,
                    showBase: model.hasBase && showBase,
                    onJumpToConflict: { index in
                        while (model.currentConflictIndex ?? 0) < index { model.nextConflict() }
                        while (model.currentConflictIndex ?? 0) > index { model.previousConflict() }
                    }
                )
            }
        } else {
            Spinner()
                .frame(width: 20, height: 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func banner(_ message: String) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
            Text(message)
                .font(scale.metaFont)
            Spacer()
            Button("Reload") {
                resolveError = nil
                Task { await model.load() }
            }
            .buttonStyle(.bordered)
        }
        .padding(scale.space[2])
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.color("bg-2"))
    }

    private func markResolved() {
        Task { @MainActor in
            do {
                try await model.markFileResolved()
                onResolved()
                onClose()
            } catch {
                resolveError = error.localizedDescription
            }
        }
    }
}
