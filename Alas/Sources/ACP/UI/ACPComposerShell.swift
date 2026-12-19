import SwiftUI

enum ACPComposerControlPresentation {
    static func modeUsesWarningTint(_ spec: ChipSpec) -> Bool {
        spec.options.first(where: { $0.id == spec.currentId })?.kind == .fullAccess
    }

    static func fastModeIconName(isEnabled: Bool) -> String {
        isEnabled ? "bolt.fill" : "bolt"
    }

    static func autoRunIconName(isEnabled: Bool) -> String {
        isEnabled ? "play.fill" : "play"
    }

    static func micIconName(for state: ACPDictationState) -> String {
        state == .listening ? "mic.fill" : "mic"
    }

    /// Entries for the mic button's language menu: the automatic choice
    /// first, then the installed languages by name. A language the user
    /// picked in Settings but hasn't downloaded yet is included too, so the
    /// menu never contradicts the actual setting.
    static func languageMenuItems(installed: [String], selected: String) -> [ACPDictationMenuItem] {
        var identifiers = installed
        let normalizedSelection = selected.replacingOccurrences(of: "-", with: "_")
        if !normalizedSelection.isEmpty,
           !identifiers.contains(where: { $0.replacingOccurrences(of: "-", with: "_") == normalizedSelection }) {
            identifiers.append(normalizedSelection)
        }
        let items = ACPDictationLocaleFormatter.sortedByDisplayName(identifiers).map { identifier in
            ACPDictationMenuItem(
                identifier: identifier,
                title: ACPDictationLocaleFormatter.displayName(for: identifier),
                isSelected: identifier.replacingOccurrences(of: "-", with: "_") == normalizedSelection
            )
        }
        let automatic = ACPDictationMenuItem(
            identifier: ACPDictationLocaleFormatter.automaticIdentifier,
            title: ACPDictationLocaleFormatter.displayName(for: ACPDictationLocaleFormatter.automaticIdentifier),
            isSelected: normalizedSelection.isEmpty
        )
        return [automatic] + items
    }

    /// Entries for the microphone menu and Settings picker: the system
    /// default first (empty identifier), then connected inputs by name. A
    /// chosen microphone that isn't connected stays listed and selected, so
    /// the menu never hides the actual setting.
    static func microphoneMenuItems(
        available: [ACPAudioInputDevice],
        selected: DictationMicrophone?
    ) -> [ACPDictationMenuItem] {
        var items = available
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map { ACPDictationMenuItem(identifier: $0.uid, title: $0.name, isSelected: $0.uid == selected?.uid) }
        if let selected, !available.contains(where: { $0.uid == selected.uid }) {
            items.append(ACPDictationMenuItem(
                identifier: selected.uid,
                title: "\(selected.name) (not connected)",
                isSelected: true
            ))
        }
        let systemDefault = ACPDictationMenuItem(identifier: "", title: "System Default", isSelected: selected == nil)
        return [systemDefault] + items
    }

    /// The microphone a `microphoneMenuItems` entry stands for; nil for the
    /// system default.
    static func microphone(
        forMenuIdentifier identifier: String,
        available: [ACPAudioInputDevice],
        selected: DictationMicrophone?
    ) -> DictationMicrophone? {
        if let device = available.first(where: { $0.uid == identifier }) {
            return DictationMicrophone(uid: device.uid, name: device.name)
        }
        return selected?.uid == identifier ? selected : nil
    }

    static func micHelp(for state: ACPDictationState, shortcut: ShortcutBinding? = nil) -> String {
        switch state {
        case .unavailable: return "Dictation unavailable"
        case .idle:
            guard let shortcut else { return "Dictate into the composer" }
            return "Dictate into the composer (\(shortcut.displayString): tap to toggle, hold to talk)"
        case .preparing: return "Preparing dictation…"
        case .listening: return "Listening — click to stop"
        case .failed(let message): return message
        }
    }

    static func fastModeHelp(isEnabled: Bool, canToggle: Bool) -> String {
        guard canToggle else { return "Fast mode cannot be changed" }
        return isEnabled
            ? "Fast mode is ON — click to disable"
            : "Click to enable fast mode"
    }

    /// A speed select with more than one tier above Standard (codex-acp's
    /// Standard/Fast/Ultrafast) picks from a menu instead of toggling.
    static func isSpeedMenu(_ spec: ChipSpec) -> Bool {
        isFastModeToggleSelect(spec)
            && spec.options.filter { isFastModeOn(id: $0.id, name: $0.name) }.count > 1
    }

    static func speedMenuHelp(_ spec: ChipSpec) -> String {
        let current = spec.options.first { $0.id == spec.currentId }?.name ?? "Standard"
        return "Speed: \(current)"
    }

    static func canRenderFastModeButton(for spec: ChipSpec) -> Bool {
        isFastModeToggleSelect(spec) && rawFastModeToggleTarget(for: spec) != nil
    }

    static func fastModeToggleTarget(for spec: ChipSpec) -> String? {
        guard isFastModeToggleSelect(spec) else { return nil }
        return rawFastModeToggleTarget(for: spec)
    }

    static func isFastModeEnabled(_ spec: ChipSpec) -> Bool {
        guard let currentId = spec.currentId else { return false }
        if let item = spec.options.first(where: { $0.id == currentId }) {
            return isFastModeOn(id: item.id, name: item.name)
        }
        return isFastModeOn(id: currentId, name: currentId)
    }

    private static func isFastModeToggleSelect(_ spec: ChipSpec) -> Bool {
        guard !spec.options.isEmpty else { return false }

        var hasOnOption = false
        var hasOffOption = false
        for option in spec.options {
            if isFastModeOn(id: option.id, name: option.name) {
                hasOnOption = true
            } else if isFastModeOff(id: option.id, name: option.name) {
                hasOffOption = true
            } else {
                return false
            }
        }

        return hasOnOption && hasOffOption
    }

    private static func rawFastModeToggleTarget(for spec: ChipSpec) -> String? {
        if isFastModeEnabled(spec) {
            return spec.options.first(where: { isFastModeOff(id: $0.id, name: $0.name) })?.id
        }
        return spec.options.first(where: { isFastModeOn(id: $0.id, name: $0.name) })?.id
    }

    private static func isFastModeOn(id: String, name: String) -> Bool {
        let tokens = [normalizedFastModeValue(id), normalizedFastModeValue(name)]
        // `hasSuffix` covers tiers above Fast, such as codex-acp's "ultrafast".
        return tokens.contains { ["true", "on", "enabled", "yes", "1"].contains($0) || $0.hasSuffix("fast") }
    }

    private static func isFastModeOff(id: String, name: String) -> Bool {
        let tokens = [normalizedFastModeValue(id), normalizedFastModeValue(name)]
        return tokens.contains { ["false", "off", "disabled", "no", "0", "standard"].contains($0) }
    }

    private static func normalizedFastModeValue(_ value: String) -> String {
        value
            .lowercased()
            .filter { $0.isLetter || $0.isNumber }
    }
}

enum ACPComposerOverflowItem: Hashable {
    case mode
    case thinking
    case fastMode
    case autoRun
    case parameter(String)
    case boolean(String)
    case provider
    case authentication

    static func items(
        hasMode: Bool,
        hasThinking: Bool,
        hasFastMode: Bool,
        parameterIDs: [String],
        booleanIDs: [String],
        hasProvider: Bool,
        hasAuthentication: Bool
    ) -> [Self] {
        var result: [Self] = []
        if hasMode { result.append(.mode) }
        if hasThinking { result.append(.thinking) }
        if hasFastMode { result.append(.fastMode) }
        result.append(.autoRun)
        result.append(contentsOf: parameterIDs.map(Self.parameter))
        result.append(contentsOf: booleanIDs.map(Self.boolean))
        if hasProvider { result.append(.provider) }
        if hasAuthentication { result.append(.authentication) }
        return result
    }
}

enum ACPComposerPlacement: Equatable {
    case bottom
    case inFlow

    static func bottomInset(for placement: ACPComposerPlacement, containerHeight: CGFloat) -> CGFloat {
        switch placement {
        case .bottom, .inFlow:
            return 18
        }
    }
}

/// Floating glass pill composer. Wraps the AppKit-backed `ACPInputField`
/// in the design's chrome: heavy blur, model + mode pickers on the right,
/// animated send button that mirrors `session.transcript.streamingState`.
struct ACPComposer: View {
    @ObservedObject var session: ACPSession
    @ObservedObject private var composer: ACPComposerState
    let manager: ACPSessionManager
    let worktreeRoot: URL
    /// Current value of the `acpSendOnEnter` setting. Threaded down to
    /// `ACPInputField` so its placeholder reflects whichever action ⏎
    /// triggers under the current mapping.
    let sendOnEnter: Bool
    /// Current dictation language and microphone settings.
    let dictationPreferences: ACPDictationPreferences
    /// Persists a language or microphone chosen from the mic's context menu.
    let onChangeDictationPreferences: (ACPDictationPreferences) -> Void
    let focusRequest: Int
    let dropRouter: ACPComposerDropRouter
    let placement: ACPComposerPlacement
    let contentMaxWidth: CGFloat
    let typography: ACPChatTypography
    let actions: ACPComposerActions
    let onSubmit: ACPComposerSubmitHandler
    let filesProvider: (@Sendable () async -> [URL])?
    let sessionMentions: ACPSessionMentionSource?
    let symbolMentions: ACPSymbolMentionSource?
    let referenceCandidates: (@MainActor (CodeHostRemote) -> [UpstreamReferenceCandidate])?

    let nextPromptOffer: String?
    let nextPromptAction: ACPNextPromptAction?
    let takeNextPromptOffer: () -> String?
    let dismissNextPromptOffer: () -> Void
    let onNextPromptStateChange: (NextPromptEligibilitySnapshot.Environment) -> Void
    let nextPromptInputBlocked: () -> Bool
    /// Whether `/ship` is offered, as the toolbar's Ship pill is.
    let offersShip: Bool
    /// Slash prompts plugins add, offered after Alas's own commands.
    let pluginPrompts: [ACPPromptSuggestion]
    /// Plugins that add context to every prompt; named in a chip so the context is never invisible.
    let contextProviders: [String]
    /// Renders the session recap strip at the top of the pill.
    let recapCoordinator: SessionSummaryCoordinator?
    /// The transcript's tail spacer, which the bottom shim matches.
    let tailSpacerHeight: CGFloat
    /// Reports the height of the bottom placement's stack (banner, tray, pill).
    let onStackHeightChange: (CGFloat) -> Void
    /// Opens a skill command's `SKILL.md`; nil where the host cannot.
    let openSkill: ((ACPPromptSuggestion) -> Void)?
    /// After the user stops the turn, so the session's delegated children stop too.
    let onStop: () -> Void
    /// Pin and hide for the model chip; nil on a peer's composer.
    let modelCuration: ModelCurationControls?

    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var inputFocused = false
    @State private var hasText: Bool = false
    @State private var composerNotice: String?
    /// Drives the pill's resize animation as the field grows or shrinks.
    @State private var inputContentHeight: CGFloat = 0
    @StateObject private var dictation = ACPDictationService(engine: ACPSpeechDictationEngine())

    init(
        session: ACPSession,
        manager: ACPSessionManager,
        worktreeRoot: URL,
        sendOnEnter: Bool,
        dictationPreferences: ACPDictationPreferences = ACPDictationPreferences(),
        onChangeDictationPreferences: @escaping (ACPDictationPreferences) -> Void = { _ in },
        focusRequest: Int = 0,
        dropRouter: ACPComposerDropRouter,
        placement: ACPComposerPlacement = .bottom,
        contentMaxWidth: CGFloat = ACPChatLayout.defaultContentMaxWidth,
        typography: ACPChatTypography = .default,
        actions: ACPComposerActions,
        filesProvider: (@Sendable () async -> [URL])? = nil,
        sessionMentions: ACPSessionMentionSource? = nil,
        symbolMentions: ACPSymbolMentionSource? = nil,
        referenceCandidates: (@MainActor (CodeHostRemote) -> [UpstreamReferenceCandidate])? = nil,
        nextPromptOffer: String? = nil,
        nextPromptAction: ACPNextPromptAction? = nil,
        takeNextPromptOffer: @escaping () -> String? = { nil },
        dismissNextPromptOffer: @escaping () -> Void = {},
        onNextPromptStateChange: @escaping (NextPromptEligibilitySnapshot.Environment) -> Void = { _ in },
        nextPromptInputBlocked: @escaping () -> Bool = { false },
        offersShip: Bool = false,
        pluginPrompts: [ACPPromptSuggestion] = [],
        contextProviders: [String] = [],
        recapCoordinator: SessionSummaryCoordinator? = nil,
        tailSpacerHeight: CGFloat = ACPComposerMetrics.restingTailSpacerHeight,
        onStackHeightChange: @escaping (CGFloat) -> Void = { _ in },
        openSkill: ((ACPPromptSuggestion) -> Void)? = nil,
        onStop: @escaping () -> Void = {},
        modelCuration: ModelCurationControls? = nil,
        onSubmit: @escaping ACPComposerSubmitHandler
    ) {
        self.tailSpacerHeight = tailSpacerHeight
        self.onStackHeightChange = onStackHeightChange
        self._session = ObservedObject(wrappedValue: session)
        self._composer = ObservedObject(wrappedValue: session.composer)
        self.manager = manager
        self.worktreeRoot = worktreeRoot
        self.sendOnEnter = sendOnEnter
        self.dictationPreferences = dictationPreferences
        self.onChangeDictationPreferences = onChangeDictationPreferences
        self.focusRequest = focusRequest
        self.dropRouter = dropRouter
        self.placement = placement
        self.contentMaxWidth = contentMaxWidth
        self.typography = typography
        self.actions = actions
        self.filesProvider = filesProvider
        self.sessionMentions = sessionMentions
        self.symbolMentions = symbolMentions
        self.referenceCandidates = referenceCandidates
        self.onSubmit = onSubmit
        self.nextPromptOffer = nextPromptOffer
        self.nextPromptAction = nextPromptAction
        self.takeNextPromptOffer = takeNextPromptOffer
        self.dismissNextPromptOffer = dismissNextPromptOffer
        self.onNextPromptStateChange = onNextPromptStateChange
        self.nextPromptInputBlocked = nextPromptInputBlocked
        self.offersShip = offersShip
        self.pluginPrompts = pluginPrompts
        self.contextProviders = contextProviders
        self.recapCoordinator = recapCoordinator
        self.openSkill = openSkill
        self.onStop = onStop
        self.modelCuration = modelCuration
    }

    var body: some View {
        switch placement {
        case .inFlow:
            VStack(spacing: 0) {
                noticeBanner
                composerRow
                    .padding(.top, scale.space[5])
                    .padding(
                        .bottom,
                        ACPComposerPlacement.bottomInset(for: .inFlow, containerHeight: 0)
                    )
            }
            .frame(maxWidth: .infinity)
        case .bottom:
            GeometryReader { proxy in
                composerLayout(
                    bottomInset: ACPComposerPlacement.bottomInset(
                        for: placement,
                        containerHeight: proxy.size.height
                    )
                )
            }
        }
    }

    /// Live ACP session-notice banner. Inserted as a sibling immediately
    /// above `composerRow` in each placement's own layout — rather than
    /// wrapped around `ACPComposer` from the outside — because `.bottom`
    /// fills its full available height and self-anchors the pill to the
    /// bottom via an internal `Spacer`; an externally-wrapping VStack would
    /// hand that `Spacer` most of the height and strand the banner at the
    /// top of the chat surface instead of above the composer.
    @ViewBuilder
    private var noticeBanner: some View {
        if let notice = session.activeNotice {
            ACPTranscriptColumnLayout(readingMax: contentMaxWidth, role: .composer) {
                ACPSessionNoticeBanner(notice: notice) {
                    session.dismissActiveNotice()
                }
            }
            .transition(.opacity.combined(with: .move(edge: .bottom)))
            .animation(.easeOut(duration: 0.15), value: session.activeNotice)
        }
    }

    /// Active background work, docked flush on top of the pill. Lives here
    /// rather than around `ACPComposer` for the same reason as `noticeBanner`.
    @ViewBuilder
    private var backgroundTaskTray: some View {
        let tasks = session.activeBackgroundTasks
        if !tasks.isEmpty {
            let sessionId = session.id
            let canStop = !manager.isMirror(sessionId: sessionId)
                && session.backgroundTaskStopSupported && session.agentState == .ready
            ACPBackgroundTaskTray(
                tasks: tasks,
                canStop: canStop,
                expandedOverride: $session.backgroundTrayExpanded,
                stop: { [manager] id in
                    Task { _ = await manager.runners[sessionId]?.stopBackgroundTask(id: id) }
                },
                stopAll: { [manager] in
                    let ids = tasks.filter(\.canStop).map(\.id)
                    Task {
                        for id in ids { _ = await manager.runners[sessionId]?.stopBackgroundTask(id: id) }
                    }
                }
            )
            .padding(.horizontal, scale.space[3])
        }
    }

    private var composerRow: some View {
        ACPTranscriptColumnLayout(readingMax: contentMaxWidth, role: .composer) {
            VStack(spacing: 0) {
                backgroundTaskTray
                pill
            }
        }
        .animation(.easeOut(duration: 0.15), value: inputContentHeight)
    }

    private func composerLayout(bottomInset: CGFloat) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            // Measured from the top of whatever shows, so the transcript's
            // tail spacer clears the banner and tray as well as the pill.
            VStack(spacing: 0) {
                if session.activeNotice != nil {
                    noticeBanner
                        .padding(.bottom, scale.space[5])
                }
                composerRow
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                onStackHeightChange(height)
            }
            .padding(.bottom, bottomInset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Only as tall as the transcript's tail spacer: anything taller veils
        // the rows above the composer, the permission card above all.
        .background(alignment: .bottom) {
            bottomShim
                .frame(height: tailSpacerHeight)
                .opacity(placement == .bottom ? 1 : 0)
        }
    }

    private var bottomShim: some View {
        // Very gentle bottom shim — just enough that the pill doesn't
        // sit on a hard edge of transcript text. The transcript's tail
        // spacer keeps the end of the content above the pill.
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0.0),
                .init(color: .clear, location: 0.55),
                .init(color: theme.color("bg-1").opacity(0.55), location: 1.0),
            ],
            startPoint: .top, endPoint: .bottom
        )
        .allowsHitTesting(false)
    }

    private var pill: some View {
        VStack(spacing: 6) {
            if let recapCoordinator {
                ACPSessionRecapStrip(coordinator: recapCoordinator, session: session)
            }
            if let composerNotice {
                Text(composerNotice)
                    .font(scale.meta.font(weight: .medium))
                    .foregroundStyle(theme.color("del"))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity)
            }
            if !contextProviders.isEmpty {
                Label("Context from \(contextProviders.joined(separator: ", "))", systemImage: "puzzlepiece.extension")
                    .font(scale.meta.font(weight: .medium))
                    .foregroundStyle(theme.color("fg-muted"))
                    .padding(.horizontal, scale.space[2])
                    .padding(.vertical, scale.space[1])
                    .background(theme.color("bg-3").opacity(0.85), in: Capsule())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help("These plugins add text to every prompt you send. The agent sees it; the transcript doesn't.")
            }
            ACPInputField(
                streamingState: session.transcript.streamingState,
                canSteerRunningTurn: session.canSteerRunningTurn,
                promptSuggestions: session.promptSuggestions,
                composer: composer,
                worktreeRoot: worktreeRoot,
                actions: actions,
                dropRouter: dropRouter,
                isFocused: $inputFocused,
                focusRequest: focusRequest,
                sendOnEnter: sendOnEnter,
                typography: typography,
                onDraftChange: { draft in
                    manager.persistComposerDraft(draft, for: session)
                    hasText = draft.hasContent
                },
                onDraftClear: { manager.clearComposerDraft(for: session) },
                onStopDictation: { dictation.stop() },
                onSubmit: { text, attachments, intent, draft, completion in
                    dictation.stop()
                    return onSubmit(text, attachments, intent, draft, completion)
                },
                onImageError: { error in
                    composerNotice = error.userMessage
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                        if composerNotice == error.userMessage { composerNotice = nil }
                    }
                },
                filesProvider: filesProvider,
                pdfAttachments: pdfAttachments,
                onAttachmentNotice: { message in
                    composerNotice = message
                    // Longer than a single-error notice: it lists file names.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                        if composerNotice == message { composerNotice = nil }
                    }
                },
                nextPromptOffer: nextPromptOffer,
                nextPromptAction: nextPromptAction,
                takeNextPromptOffer: takeNextPromptOffer,
                dismissNextPromptOffer: dismissNextPromptOffer,
                onNextPromptStateChange: onNextPromptStateChange,
                nextPromptInputBlocked: nextPromptInputBlocked,
                nextPromptIsDictating: { dictation.state == .preparing || dictation.state == .listening },
                onDictationShortcut: { event in
                    if case .pressed = event { dismissNextPromptOffer() }
                    dictation.handleShortcut(event)
                },
                upstreamReferences: manager.upstreamReferences.store(for: worktreeRoot),
                sessionMentions: sessionMentions,
                symbolMentions: symbolMentions,
                referenceCandidates: referenceCandidates,
                alasCommands: manager.isMirror(sessionId: session.id) || session.readOnlyRestricted
                    ? []
                    : [ACPAlasSlashCommand.btwSuggestion]
                        + (offersShip ? [ACPAlasSlashCommand.shipSuggestion] : [])
                        + pluginPrompts,
                configOptions: session.availableConfigOptions,
                onCommandAction: { configId, value in
                    apply(configOptionId: configId, value: .string(value))
                },
                onOpenSkill: openSkill,
                onSendNextQueuedNow: {
                    guard ACPTranscriptQueuePolicy.allowsQueueMutation(isMirror: isMirror),
                          let item = ACPTranscriptQueuePolicy.nextItemToSendNow(queue: session.queue)
                    else { return false }
                    let sessionId = session.id
                    Task { await manager.queueForceSend(for: sessionId, itemId: item.id) }
                    return true
                },
                onContentHeightChange: { inputContentHeight = $0 }
            )
            .disabled(isMirror)
            .opacity(isMirror ? 0.5 : 1)
            .onChange(of: isMirror) { _, mirror in
                if mirror { dictation.stop() }
            }
            // Hugs its content from two lines up to the field's own maximum.
            .fixedSize(horizontal: false, vertical: true)
            .onAppear {
                hasText = composer.draft.hasContent
                dictation.onTranscriptUpdate = { text, isFinal in
                    actions.applyDictationTranscript?(text, isFinal)
                }
                dictation.onStop = { actions.cancelDictationRegion?() }
                dictation.onNotice = { message in
                    composerNotice = message
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                        if composerNotice == message { composerNotice = nil }
                    }
                }
                dictation.preferences = dictationPreferences
            }
            .onChange(of: dictationPreferences) { _, newValue in
                // Settings lives in its own window and can be open next to
                // an actively dictating composer. Without stopping first,
                // a change made there would leave the running session on
                // its original language or microphone while the mic menu
                // already shows the new one — mirrors the same guard the
                // mic's own menu applies.
                dictation.stop()
                dictation.preferences = newValue
            }
            .onChange(of: composer.revision) { _, _ in
                hasText = composer.draft.hasContent
            }
            .onChange(of: dictation.state) { _, state in
                guard case .failed(let message) = state else { return }
                composerNotice = message
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    if composerNotice == message { composerNotice = nil }
                }
            }

            Group {
                if isMirror {
                    mirrorToolbar
                } else {
                    ViewThatFits(in: .horizontal) {
                        // The key hints live in the placeholder; only the timely
                        // paste offer joins the row.
                        if showsPasteImageHint {
                            expandedToolbar(showPasteHint: true)
                        }
                        expandedToolbar(showPasteHint: false)
                        twoRowToolbar
                        compactToolbar
                    }
                    .animation(.easeOut(duration: 0.15), value: showsPasteImageHint)
                }
            }
            .padding(.horizontal, scale.space[0])
        }
        .padding(.horizontal, scale.space[3]).padding(.vertical, scale.space[3])
        .acpComposerPill(focused: inputFocused)
        .onAppear { ACPClipboardImageWatcher.shared.startWatching() }
        .onDisappear { ACPClipboardImageWatcher.shared.stopWatching() }
    }

    /// Offers the clipboard's image while this composer can still take one.
    private var showsPasteImageHint: Bool {
        guard ACPClipboardImageWatcher.shared.offersImage, !isMirror else { return false }
        let images = composer.draft.segments.count { if case .image = $0 { true } else { false } }
        return images < ACPImageStaging.maxImagesPerMessage
    }

    private var pasteImageHint: some View {
        Button {
            actions.pasteFromClipboard?()
        } label: {
            HStack(spacing: scale.space[1]) {
                Image(systemName: "photo")
                    .font(scale.caption.font(weight: .medium))
                    .foregroundStyle(theme.color("accent"))
                Text("Paste image")
                    .font(scale.meta.font(weight: .medium))
                    .foregroundStyle(theme.color("fg"))
                kbdLabel("⌃V")
            }
            .padding(.leading, scale.space[2])
            .padding(.trailing, scale.space[1])
            .frame(height: 24)
            .background(Capsule().fill(theme.color("accent").opacity(0.12)))
            .overlay(Capsule().strokeBorder(theme.color("accent").opacity(0.5), lineWidth: 0.75))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .transition(.opacity)
        .accessibilityLabel("Paste image from clipboard")
        .help("Paste the image on your clipboard. ⌃V or ⌘V does the same.")
    }

    private var isMirror: Bool { manager.isMirror(sessionId: session.id) }

    private var mirrorToolbar: some View {
        HStack(spacing: 8) {
            if manager.showsTakeoverBanner(sessionId: session.id) {
                Button {
                    Task { await manager.takeOver(sessionId: session.id) }
                } label: {
                    Text("Take over")
                        .font(scale.meta.font(weight: .medium))
                        .foregroundStyle(theme.color("fg"))
                        .padding(.horizontal, scale.space[3])
                        .frame(height: 26)
                        .background(theme.color("bg-3").opacity(0.7), in: RoundedRectangle(cornerRadius: scale.radius.medium))
                        .overlay(RoundedRectangle(cornerRadius: scale.radius.medium).strokeBorder(theme.color("line"), lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help(manager.mirrorIsBusy(sessionId: session.id)
                      ? "Working in another window. Take over here to control this session."
                      : "Open in another window. Take over here to control this session.")
            }
            Spacer(minLength: 0)
            contextUsageButton
            actionButton
                .disabled(true)
                .opacity(0.5)
        }
    }

    private var contextUsageButton: some View {
        let sessionId = session.id
        return ACPContextUsageButton(usage: session.contextUsage,
                                     modelName: session.currentModelDisplayName,
                                     lastTurnQuota: session.lastTurnQuota,
                                     sessionQuotaTotal: session.sessionQuotaTotal,
                                     accountQuota: session.accountQuota,
                                     loadBreakdown: session.supportsContextBreakdown
                                         ? { [manager] in await manager.runners[sessionId]?.contextBreakdown() }
                                         : nil)
    }

    private var actionButton: some View {
        ACPComposerActionButton(
            action: currentAction,
            onPrimary: handlePrimary,
            onMenu: handleMenu,
            onSchedule: { actions.submitWithIntent?(.schedule($0)) },
            queueBadgeCount: session.visibleQueueCount,
            queueByDefault: sendOnEnter,
            nativeSteering: session.canSteerRunningTurn,
            defersToApproval: session.transcript.pendingPermission != nil
        )
        .fixedSize(horizontal: true, vertical: false)
        .layoutPriority(1)
    }

    /// Split by job: what goes into the prompt on the left, what configures
    /// the next turn in one tray on the right, then the action on its own.
    private func expandedToolbar(showPasteHint: Bool) -> some View {
        HStack(spacing: scale.space[3]) {
            inputTools
            if showPasteHint { pasteImageHint }
            Spacer(minLength: 0)
            sessionInfo
            configurationCluster
            actionButton
        }
    }

    /// What adds to the prompt, and how much room the session has left.
    private var inputTools: some View {
        HStack(spacing: scale.space[2]) {
            if dictation.state != .unavailable { micButton }
            attachButton
            contextUsageButton
        }
    }

    /// For a narrow pane: every control stays on screen when one row cannot hold
    /// them. Mode, auto-run and the others have no keyboard route, so they only
    /// move into the Options popover when even two rows do not fit.
    private var twoRowToolbar: some View {
        VStack(spacing: scale.space[1]) {
            HStack(spacing: scale.space[2]) {
                Spacer(minLength: 0)
                configurationCluster
            }
            HStack(spacing: scale.space[2]) {
                inputTools
                sessionInfo
                    .padding(.leading, scale.space[1])
                Spacer(minLength: 0)
                actionButton
            }
        }
    }

    /// Who the turn runs as: the adapter's provider and the signed-in plan.
    /// Read-only status, so it stays out of the picker cluster and sits as
    /// muted text beside the tools instead of looking like another control.
    @ViewBuilder
    private var sessionInfo: some View {
        if session.currentProviderDisplayName != nil || visibleAuthStatus != nil {
            HStack(spacing: scale.space[2]) {
                if let providerName = session.currentProviderDisplayName {
                    providerLabel(providerName)
                }
                if let status = visibleAuthStatus {
                    authStatusLabel(status)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    /// Everything that configures the next turn, close together on one tray
    /// so it reads as a single group apart from the input tools and the
    /// action: the fast and auto-run switches, then the pickers.
    private var configurationCluster: some View {
        HStack(spacing: scale.space[0]) {
            HStack(spacing: scale.space[1]) {
                chips.fastModeToggle()
                autoRunToggle
            }
            .padding(.horizontal, scale.space[0])
            if hasConfigurationChips {
                configurationChips
            }
        }
        .padding(scale.space[0])
        // A visible tray, so the switches and pickers read as one group.
        .background(
            RoundedRectangle(cornerRadius: scale.radius.medium + scale.space[0])
                .fill(theme.color("bg-3").opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: scale.radius.medium + scale.space[0])
                .strokeBorder(theme.color("line-soft"), lineWidth: 0.5)
        )
    }

    private var hasConfigurationChips: Bool {
        session.chipState.thinking != nil || !chips.parameterChips.isEmpty || !chips.booleanConfigOptions.isEmpty
            || session.chipState.mode != nil || session.chipState.models != nil
    }

    @ViewBuilder
    private var configurationChips: some View {
        if let thinking = session.chipState.thinking {
            chips.thinkingChip(thinking).fixedSize(horizontal: true, vertical: false)
        }
        ForEach(chips.parameterChips) { parameter in
            chips.parameterChip(parameter).fixedSize(horizontal: true, vertical: false)
        }
        ForEach(chips.booleanConfigOptions) { option in
            chips.booleanConfigToggle(option).fixedSize(horizontal: true, vertical: false)
        }
        if let mode = session.chipState.mode {
            chips.modeChip(mode).fixedSize(horizontal: true, vertical: false)
        }
        if let models = session.chipState.models {
            chips.modelChip(models).fixedSize(horizontal: true, vertical: false)
        }
    }

    private var compactToolbar: some View {
        HStack(spacing: 8) {
            contextUsageButton
            if dictation.state != .unavailable { micButton }
            attachButton
            Spacer(minLength: 0)
            if let models = session.chipState.models {
                chips.modelChip(models)
                    .frame(maxWidth: 160, alignment: .trailing)
            }
            ACPComposerOptionsButton(
                chips: chips,
                autoRun: .init(isEnabled: session.autoRunEnabled, isDisabled: autoRunDisabled,
                               help: autoRunHelp, toggle: toggleAutoRun),
                providerName: session.currentProviderDisplayName,
                authStatus: visibleAuthStatus,
                onOpen: dismissNextPromptOffer
            )
            actionButton
        }
    }

    private var visibleAuthStatus: ACPAuthStatus? {
        guard let status = session.authStatus, status.kind != .none else { return nil }
        return status
    }

    private func kbdLabel(_ s: String) -> some View {
        Text(s)
            .font(scale.caption.font(weight: .regular, design: .monospaced))
            .fontWeight(.semibold)
            .foregroundStyle(theme.color("fg"))
            .padding(.horizontal, scale.space[1])
            .padding(.vertical, 1) // design-literal: fits the key cap inside a hint line
            .background(theme.color("bg-0").opacity(0.7))
            .clipShape(RoundedRectangle(cornerRadius: scale.radius.small))
            .overlay(RoundedRectangle(cornerRadius: scale.radius.small).strokeBorder(theme.color("line"), lineWidth: 0.5))
    }

    private func providerLabel(_ name: String) -> some View {
        Text(name)
            .font(scale.meta.font(weight: .medium))
            .foregroundStyle(theme.color("fg-muted"))
            .lineLimit(1)
            .frame(height: 24)
            .accessibilityLabel("Provider, \(name)")
            .help("Provider selected by the adapter")
    }

    private func authStatusLabel(_ status: ACPAuthStatus) -> some View {
        HStack(spacing: scale.space[1]) {
            Image(systemName: "person.crop.circle")
                .font(scale.caption.font(weight: .medium))
            Text(status.label)
                .font(scale.meta.font(weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(theme.color("fg-muted"))
        .frame(height: 24)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Signed in, \(status.label)")
        .help(Self.authStatusHoverText(status))
    }

    static func authStatusHoverText(_ status: ACPAuthStatus) -> String {
        var parts: [String] = []
        if let plan = status.account?.plan, !plan.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(plan)
        }
        if let email = status.account?.email, !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(email)
        }
        if let detail = status.detail, !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(detail)
        }
        return parts.isEmpty ? "Auth status reported by the adapter" : parts.joined(separator: " · ")
    }

    // MARK: - Auto-run pill (was in the toolbar)

    private var chips: ACPComposerChips {
        ACPComposerChips(theme: theme, scale: scale, chipState: session.chipState,
                         configOptions: session.availableConfigOptions,
                         onSelect: { apply(spec: $0, selectedId: $1) },
                         onConfigValue: { apply(configOptionId: $0, value: $1) },
                         modelCuration: modelCuration)
    }

    private var autoRunToggle: some View {
        ACPAutoRunToggle(isEnabled: session.autoRunEnabled, isDisabled: autoRunDisabled,
                         help: autoRunHelp, onToggle: toggleAutoRun)
    }

    private func toggleAutoRun() {
        session.autoRunEnabled.toggle()
        manager.persist(session)
    }

    private var autoRunDisabled: Bool {
        if session.chipState.autoRun == .ignored { return true }
        switch session.transcript.streamingState {
        case .streaming, .sending: return true
        default: return session.agentState != .ready
        }
    }

    private var autoRunHelp: String {
        if session.chipState.autoRun == .ignored {
            return "Auto-run has no effect — this agent doesn't request permissions"
        }
        if case .streaming = session.transcript.streamingState { return "Auto-run cannot be changed while streaming" }
        if case .sending = session.transcript.streamingState { return "Auto-run cannot be changed while sending" }
        // .disconnected wins over "connecting" — it's a terminal state.
        if session.agentState == .disconnected { return "Agent disconnected" }
        if session.agentState != .ready { return "Agent connecting…" }
        return session.autoRunEnabled
            ? "Auto-run is ON — agent runs tools without asking"
            : "Click to skip permission prompts"
    }

    private var micButton: some View {
        ACPDictationMicButton(
            dictation: dictation,
            preferences: dictationPreferences,
            onWillToggle: dismissNextPromptOffer,
            onChangePreferences: onChangeDictationPreferences
        )
    }

    private var pdfAttachments: ACPComposerPDFAttachments {
        ACPComposerPDFAttachments(
            directory: session.attachmentsDirectory,
            eligible: ACPEmbeddedPDFSupport.attachmentEligibility(
                agentInfo: session.agentInfo,
                promptCapabilities: session.promptCapabilities,
                isConnected: session.agentState == .ready
            )
        )
    }

    private var attachButton: some View {
        return Button {
            actions.presentAttachmentPicker?(.allFiles)
        } label: {
            Image(systemName: "paperclip")
                .font(scale.meta.font(weight: .medium))
                .foregroundStyle(theme.color("fg-muted"))
                .frame(width: 28, height: 24)
                .background(RoundedRectangle(cornerRadius: scale.radius.medium).fill(theme.color("bg-3").opacity(0.7)))
                .overlay(RoundedRectangle(cornerRadius: scale.radius.medium).strokeBorder(theme.color("line"), lineWidth: 0.75))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Attach files")
        .help("Attach files")
    }

    /// Route chip selections through manager-owned optimistic persistence and
    /// request ordering.
    private func apply(spec: ChipSpec, selectedId: String) {
        let sessionId = session.id
        switch spec.source {
        case .mode:
            manager.enqueueModeSelection(for: sessionId, modeId: selectedId)
        case .model:
            manager.enqueueModelSelection(for: sessionId, modelId: selectedId)
        case .configOption(let id):
            manager.setConfigOption(
                for: sessionId,
                configId: id,
                value: .string(selectedId)
            )
        }
    }

    private func apply(configOptionId id: String, value: ACPConfigValue) {
        manager.setConfigOption(for: session.id, configId: id, value: value)
    }

    private func stopTapped() {
        let sid = session.id
        onStop()
        Task { @MainActor in
            if let runner = manager.runners[sid] {
                await runner.userCancel()
            } else {
                session.transcript.streamingState = .idle
            }
        }
    }

    // MARK: - Unified action button wiring

    private var currentAction: ComposerAction {
        composerAction(
            streamingState: session.transcript.streamingState,
            hasText: hasText,
            agentState: session.agentState,
            queueByDefault: sendOnEnter,
            hasCancellableBackgroundWork: session.hasCancellableBackgroundWork
        )
    }

    private func handlePrimary() {
        if let intent = primarySubmitIntent(for: currentAction, optionPressed: optionPressed, queueByDefault: sendOnEnter) {
            actions.submitWithIntent?(intent)
            return
        }

        switch currentAction {
        case .stop:
            stopTapped()
        case .send, .queue, .hidden:
            break
        }
    }

    private var optionPressed: Bool {
        NSApp.currentEvent?.modifierFlags.contains(.option) == true
    }

    private func handleMenu(_ item: ComposerMenuItem) {
        switch item {
        case .queue:
            actions.submitWithIntent?(.auto)
        case .steer:
            actions.submitWithIntent?(.steer)
        case .stop:
            stopTapped()
        }
    }
}

/// The narrow toolbar's "Options" popover: every chip that no longer fits
/// beside the model picker. Shared with the mirrored peer composer.
struct ACPComposerOptionsButton: View {
    struct AutoRun {
        let isEnabled: Bool
        let isDisabled: Bool
        let help: String
        let toggle: () -> Void
    }

    let chips: ACPComposerChips
    let autoRun: AutoRun
    var providerName: String?
    var authStatus: ACPAuthStatus?
    var onOpen: () -> Void = {}

    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var isPresented = false
    private let controlWidth: CGFloat = 164

    private var items: [ACPComposerOverflowItem] {
        ACPComposerOverflowItem.items(
            hasMode: chips.chipState.mode != nil,
            hasThinking: chips.chipState.thinking != nil,
            hasFastMode: chips.fastModeParameter != nil || chips.fastModeBooleanOption != nil,
            parameterIDs: chips.parameterChips.map(\.id),
            booleanIDs: chips.booleanConfigOptions.map(\.id),
            hasProvider: providerName != nil,
            hasAuthentication: authStatus != nil
        )
    }

    var body: some View {
        Button {
            onOpen()
            isPresented.toggle()
        } label: {
            HStack(spacing: 6) {
                if autoRun.isEnabled {
                    Circle()
                        .fill(theme.color("caution"))
                        .frame(width: 5, height: 5)
                }
                Text("Options")
                    .font(scale.meta.font(weight: .semibold))
                Image(systemName: "chevron.down")
                    .font(scale.glyph.font(weight: .bold))
            }
            .foregroundStyle(theme.color("fg"))
            .padding(.horizontal, scale.space[2])
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: scale.radius.medium).fill(theme.color("bg-3")))
            .overlay(RoundedRectangle(cornerRadius: scale.radius.medium).strokeBorder(theme.color("line"), lineWidth: 0.75))
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .help("Session options")
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Session settings")
                        .font(scale.caption.font(weight: .semibold))
                        .foregroundStyle(theme.color("fg-muted"))
                        .padding(.bottom, scale.space[1])
                    ForEach(items, id: \.self) { item in
                        row(item)
                    }
                }
                .padding(scale.space[3])
            }
            .frame(width: 310)
            .frame(maxHeight: 370)
            .background(theme.color("bg-1"))
        }
    }

    @ViewBuilder
    private func row(_ item: ACPComposerOverflowItem) -> some View {
        switch item {
        case .mode:
            if let mode = chips.chipState.mode {
                selectRow("Mode", spec: mode, accent: chips.modeAccent(mode))
            }
        case .thinking:
            if let thinking = chips.chipState.thinking {
                selectRow("Thinking", spec: thinking, accent: theme.color("warn"))
            }
        case .fastMode:
            fastModeRow
        case .autoRun:
            toggleRow(
                "Auto-run",
                isEnabled: autoRun.isEnabled,
                icon: ACPComposerControlPresentation.autoRunIconName(isEnabled: autoRun.isEnabled),
                foreground: ACPAutoRunToggle.foreground(isEnabled: autoRun.isEnabled, theme: theme),
                background: ACPAutoRunToggle.background(isEnabled: autoRun.isEnabled, theme: theme),
                border: ACPAutoRunToggle.border(isEnabled: autoRun.isEnabled, theme: theme),
                isDisabled: autoRun.isDisabled,
                help: autoRun.help,
                action: autoRun.toggle
            )
        case .parameter(let id):
            if let parameter = chips.parameterChips.first(where: { $0.id == id }) {
                selectRow(parameter.label, spec: parameter.spec, accent: theme.color("fg-muted"))
            }
        case .boolean(let id):
            if let option = chips.booleanConfigOptions.first(where: { $0.id == id }) {
                toggleRow(
                    option.name.isEmpty ? option.id : option.name,
                    isEnabled: option.currentBoolValue == true,
                    icon: option.currentBoolValue == true ? "checkmark.circle.fill" : "circle",
                    foreground: chips.booleanOptionFg(isEnabled: option.currentBoolValue == true),
                    background: chips.booleanOptionBg(isEnabled: option.currentBoolValue == true),
                    border: chips.booleanOptionBorder(isEnabled: option.currentBoolValue == true),
                    action: { chips.onConfigValue(option.id, .boolean(option.currentBoolValue != true)) }
                )
            }
        case .provider:
            if let providerName {
                infoRow("Provider", value: providerName)
            }
        case .authentication:
            if let authStatus {
                infoRow("Sign-in", value: authStatus.label)
                    .help(ACPComposer.authStatusHoverText(authStatus))
            }
        }
    }

    private func selectRow(_ title: String, spec: ChipSpec, accent: Color) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .lineLimit(1)
            Spacer(minLength: 8)
            chips.chip(spec: spec,
                 label: chips.selectedName(spec: spec, fallback: title),
                 placeholder: title,
                 accent: accent,
                 fillsWidth: true)
                .frame(width: controlWidth)
        }
        .frame(height: 24)
        .font(scale.meta.font(weight: .medium))
    }

    @ViewBuilder
    private var fastModeRow: some View {
        if let parameter = chips.fastModeParameter, ACPComposerControlPresentation.isSpeedMenu(parameter.spec) {
            selectRow("Speed", spec: parameter.spec, accent: chips.fastModeFg(parameter.spec))
        } else if let parameter = chips.fastModeParameter {
            toggleRow(
                "Fast mode",
                isEnabled: chips.isFastModeEnabled(parameter.spec),
                icon: ACPComposerControlPresentation.fastModeIconName(isEnabled: chips.isFastModeEnabled(parameter.spec)),
                foreground: chips.fastModeFg(isEnabled: chips.isFastModeEnabled(parameter.spec)),
                background: chips.fastModeBg(isEnabled: chips.isFastModeEnabled(parameter.spec)),
                border: chips.fastModeBorder(isEnabled: chips.isFastModeEnabled(parameter.spec)),
                isDisabled: chips.fastModeToggleTarget(for: parameter.spec) == nil,
                help: chips.fastModeHelp(isEnabled: chips.isFastModeEnabled(parameter.spec),
                                   canToggle: chips.fastModeToggleTarget(for: parameter.spec) != nil)
            ) {
                guard let targetId = chips.fastModeToggleTarget(for: parameter.spec) else { return }
                chips.onSelect(parameter.spec, targetId)
            }
        } else if let option = chips.fastModeBooleanOption {
            toggleRow(
                "Fast mode",
                isEnabled: option.currentBoolValue == true,
                icon: ACPComposerControlPresentation.fastModeIconName(isEnabled: option.currentBoolValue == true),
                foreground: chips.fastModeFg(isEnabled: option.currentBoolValue == true),
                background: chips.fastModeBg(isEnabled: option.currentBoolValue == true),
                border: chips.fastModeBorder(isEnabled: option.currentBoolValue == true),
                help: chips.fastModeHelp(isEnabled: option.currentBoolValue == true, canToggle: true)
            ) {
                chips.onConfigValue(option.id, .boolean(option.currentBoolValue != true))
            }
        }
    }

    private func toggleRow(
        _ title: String,
        isEnabled: Bool,
        icon: String,
        foreground: Color,
        background: Color,
        border: Color,
        isDisabled: Bool = false,
        help: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .lineLimit(1)
            Spacer(minLength: 8)
            Button(action: action) {
                HStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(scale.meta.font(weight: .semibold))
                        .frame(width: 14)
                    Text(isEnabled ? "On" : "Off")
                    Spacer(minLength: 0)
                }
                .foregroundStyle(foreground)
                .padding(.horizontal, scale.space[2])
                .frame(width: controlWidth, height: 24)
                .background(RoundedRectangle(cornerRadius: scale.radius.medium).fill(background))
                .overlay(RoundedRectangle(cornerRadius: scale.radius.medium).strokeBorder(border, lineWidth: 0.75))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title), \(isEnabled ? "On" : "Off")")
            .disabled(isDisabled)
            .opacity(isDisabled ? 0.5 : 1)
            .help(help ?? title)
        }
        .frame(height: 24)
        .font(scale.meta.font(weight: .medium))
    }

    private func infoRow(_ title: String, value: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
            Spacer(minLength: 8)
            Text(value)
                .foregroundStyle(theme.color("fg-muted"))
                .lineLimit(1)
        }
        .frame(height: 24)
        .font(scale.meta.font(weight: .medium))
    }
}

/// Sizes the transcript's tail spacer works from.
enum ACPComposerMetrics {
    /// An empty composer with a one-row toolbar: 12pt insets, a 44pt field, 6pt
    /// spacing and the 26pt action button.
    static let restingPillHeight: CGFloat = 100
    /// Room the end of the transcript keeps above whatever sits on the composer.
    static let tailSpacerClearance: CGFloat = 10
    /// The gap between a /btw card docked above the composer and the composer.
    static let sideQuestionCardGap: CGFloat = 8

    /// The transcript's tail spacer, as tall as everything stacked on its bottom
    /// edge: the bottom inset and the composer stack (notice banner, background
    /// tray and pill, measured; never less than a resting pill), plus a little
    /// clearance. A docked /btw card is not counted: the greedy composer above
    /// it pushes the card to the top of the chat, away from the tail.
    static func tailSpacerHeight(composerStack: CGFloat) -> CGFloat {
        let bottomInset = ACPComposerPlacement.bottomInset(for: .bottom, containerHeight: 0)
        return bottomInset + max(composerStack, restingPillHeight) + tailSpacerClearance
    }

    /// The tail spacer before anything has been measured.
    static let restingTailSpacerHeight = tailSpacerHeight(composerStack: 0)
}

extension View {
    /// The one drop shadow raised transcript surfaces share. A border does most
    /// of the separating; this only lifts them off the transcript.
    func acpElevation(darkMode: Bool) -> some View {
        shadow(color: .black.opacity(darkMode ? 0.25 : 0.08), radius: 6, y: 2)
    }
}

/// The floating pill that frames the composer: tinted gradient under a
/// material, a hairline border that strengthens while focused, and the shared
/// drop shadow. Shared with the mirrored peer composer.
struct ACPComposerPillChrome: ViewModifier {
    let focused: Bool
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            let shape = RoundedRectangle(cornerRadius: scale.radius.medium)
            // Glass draws its own edge and lift, so only the focus ring stays.
            content
                .clipShape(shape)
                .glassEffect(.regular, in: shape)
                .overlay(shape.strokeBorder(theme.color("add").opacity(focused ? 0.7 : 0), lineWidth: 0.75))
        } else {
            legacyChrome(content)
        }
    }

    private func legacyChrome(_ content: Content) -> some View {
        content
            .background {
                // Two layered BACKGROUNDS — both sit behind the content. An
                // earlier version put the dark gradient as `.overlay`, which
                // painted it OVER the chips and text and washed them out.
                // Material goes closest to the content; the tint sits
                // behind it.
                ZStack {
                    RoundedRectangle(cornerRadius: scale.radius.medium)
                        .fill(
                            LinearGradient(
                                colors: [theme.color("bg-2").opacity(0.55),
                                         theme.color("bg-1").opacity(0.65)],
                                startPoint: .top, endPoint: .bottom
                            )
                        )
                    RoundedRectangle(cornerRadius: scale.radius.medium)
                        .fill(.ultraThinMaterial)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
            .overlay(
                RoundedRectangle(cornerRadius: scale.radius.medium)
                    .strokeBorder(focused ? theme.color("add").opacity(0.7) : theme.color("line"), lineWidth: 0.75)
            )
            .acpElevation(darkMode: theme.darkMode)
    }
}

extension View {
    func acpComposerPill(focused: Bool) -> some View {
        modifier(ACPComposerPillChrome(focused: focused))
    }
}
