import SwiftUI

/// Model, thinking, mode, parameter, fast-mode and boolean-option controls
/// shared by the local composer and the peer composer. Selection goes through
/// closures so each host decides how a change is routed.
@MainActor
struct ACPComposerChips {
    let theme: Theme
    let scale: DesignScale
    let chipState: ACPChipState
    let configOptions: [ACPConfigOption]
    let onSelect: (ChipSpec, String) -> Void
    let onConfigValue: (String, ACPConfigValue) -> Void
    /// Pin and hide for the model chip; nil on a peer's composer, which
    /// shows the host's curation as it is.
    var modelCuration: ModelCurationControls? = nil

    @ViewBuilder
    func fastModeToggle() -> some View {
        if let fastMode = fastModeParameter {
            selectFastModeToggle(fastMode)
        } else if let fastMode = fastModeBooleanOption {
            booleanFastModeToggle(fastMode)
        }
    }

    @ViewBuilder
    func selectFastModeToggle(_ parameter: ACPParameterChip) -> some View {
        if ACPComposerControlPresentation.isSpeedMenu(parameter.spec) {
            speedMenu(parameter.spec)
        } else {
            selectFastModeButton(parameter)
        }
    }

    private func speedMenu(_ spec: ChipSpec) -> some View {
        Menu {
            ForEach(spec.options, id: \.id) { option in
                Button {
                    onSelect(spec, option.id)
                } label: {
                    if option.id == spec.currentId {
                        Label(option.name, systemImage: "checkmark")
                    } else {
                        Text(option.name)
                    }
                }
            }
        } label: {
            fastModeIcon(isEnabled: isFastModeEnabled(spec))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Speed")
        .help(ACPComposerControlPresentation.speedMenuHelp(spec))
    }

    private func selectFastModeButton(_ parameter: ACPParameterChip) -> some View {
        Button {
            guard let targetId = fastModeToggleTarget(for: parameter.spec) else { return }
            onSelect(parameter.spec, targetId)
        } label: {
            fastModeIcon(isEnabled: isFastModeEnabled(parameter.spec))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Fast mode")
        .disabled(fastModeToggleTarget(for: parameter.spec) == nil)
        .opacity(fastModeToggleTarget(for: parameter.spec) == nil ? 0.5 : 1.0)
        .help(fastModeHelp(isEnabled: isFastModeEnabled(parameter.spec),
                           canToggle: fastModeToggleTarget(for: parameter.spec) != nil))
    }

    func booleanFastModeToggle(_ option: ACPConfigOption) -> some View {
        let isEnabled = option.currentBoolValue ?? false
        return Button {
            onConfigValue(option.id, .boolean(!isEnabled))
        } label: {
            fastModeIcon(isEnabled: isEnabled)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Fast mode")
        .help(fastModeHelp(isEnabled: isEnabled, canToggle: true))
    }

    private func fastModeIcon(isEnabled: Bool) -> some View {
        Image(systemName: ACPComposerControlPresentation.fastModeIconName(isEnabled: isEnabled))
            .font(scale.meta.font(weight: .bold))
            .foregroundStyle(fastModeFg(isEnabled: isEnabled))
            .frame(width: 28, height: 24)
            .background(
                RoundedRectangle(cornerRadius: scale.radius.medium).fill(fastModeBg(isEnabled: isEnabled))
            )
            .overlay(
                RoundedRectangle(cornerRadius: scale.radius.medium)
                    .strokeBorder(fastModeBorder(isEnabled: isEnabled), lineWidth: 0.75)
            )
    }

    func fastModeHelp(isEnabled: Bool, canToggle: Bool) -> String {
        ACPComposerControlPresentation.fastModeHelp(isEnabled: isEnabled, canToggle: canToggle)
    }

    var fastModeParameter: ACPParameterChip? {
        chipState.parameters.first {
            $0.presentation == .fastMode
                && ACPComposerControlPresentation.canRenderFastModeButton(for: $0.spec)
        }
    }

    var fastModeBooleanOption: ACPConfigOption? {
        configOptions.first {
            $0.type == "boolean"
                && $0.currentBoolValue != nil
                && ACPChipState.isFastModeConfigOption($0)
        }
    }

    var parameterChips: [ACPParameterChip] {
        chipState.parameters.filter {
            $0.presentation != .fastMode
                || !ACPComposerControlPresentation.canRenderFastModeButton(for: $0.spec)
        }
    }

    func fastModeToggleTarget(for spec: ChipSpec) -> String? {
        ACPComposerControlPresentation.fastModeToggleTarget(for: spec)
    }

    func isFastModeEnabled(_ spec: ChipSpec) -> Bool {
        ACPComposerControlPresentation.isFastModeEnabled(spec)
    }

    func fastModeBg(_ spec: ChipSpec) -> Color {
        fastModeBg(isEnabled: isFastModeEnabled(spec))
    }

    func fastModeBg(isEnabled: Bool) -> Color {
        isEnabled
            ? cursorFastAccent.opacity(0.20)
            : theme.color("bg-3").opacity(0.7)
    }

    func fastModeBorder(_ spec: ChipSpec) -> Color {
        fastModeBorder(isEnabled: isFastModeEnabled(spec))
    }

    func fastModeBorder(isEnabled: Bool) -> Color {
        isEnabled
            ? cursorFastAccent.opacity(0.55)
            : theme.color("line")
    }

    func fastModeFg(_ spec: ChipSpec) -> Color {
        fastModeFg(isEnabled: isFastModeEnabled(spec))
    }

    func fastModeFg(isEnabled: Bool) -> Color {
        isEnabled
            ? (theme.darkMode
                ? Color.blend(cursorFastAccent, .white, t: 0.45)
                : ACPSelectChip.labelForeground(accent: cursorFastAccent, theme: theme))
            : theme.color("fg-muted")
    }

    // MARK: - Chip builders driven by ACPChipState

    func modeChip(_ spec: ChipSpec) -> some View {
        // Icon and value, like the effort chip; the mode's own symbol (or a
        // generic one for modes without a kind) says what the chip is.
        return chip(spec: spec,
             label: selectedName(spec: spec, fallback: "Mode"),
             placeholder: "Mode",
             // `fullAccess` (bypassPermissions / agent-full-access) bypasses
             // per-action approval, so the chip switches to the warning
             // tint as a passive heads-up. Every other kind — including no
             // kind at all — keeps the standard accent.
             accent: modeAccent(spec),
             fallbackIcon: .system("slider.horizontal.3"))
    }

    func modeAccent(_ spec: ChipSpec) -> Color {
        ACPComposerControlPresentation.modeUsesWarningTint(spec)
            ? theme.color("warn") : theme.color("accent")
    }

    func thinkingChip(_ spec: ChipSpec) -> some View {
        chip(spec: spec,
             label: selectedName(spec: spec, fallback: "Thinking"),
             placeholder: "Thinking",
             accent: theme.color("warn"),
             fallbackIcon: .system("brain"))
    }

    func modelChip(_ spec: ChipSpec) -> some View {
        chip(spec: spec,
             label: spec.options.first(where: { $0.id == spec.currentId })?.name
                    ?? spec.currentId
                    ?? "Model",
             placeholder: "Model",
             accent: theme.color("syntax-keyword"),
             searchDescriptions: false,
             searchIdentifiers: false,
             curation: modelCuration)
    }

    @ViewBuilder
    func parameterChip(_ parameter: ACPParameterChip) -> some View {
        switch parameter.presentation {
        case .cursorContextWindow:
            chip(spec: parameter.spec,
                 label: selectedName(spec: parameter.spec, fallback: parameter.label),
                 placeholder: parameter.label,
                 accent: cursorContextAccent,
                 fallbackIcon: .system("macwindow"))
        case .fastMode:
            chip(spec: parameter.spec,
                 label: chipLabel(prefix: parameter.label, spec: parameter.spec),
                 placeholder: parameter.label,
                 accent: cursorFastAccent)
        case .standard:
            chip(spec: parameter.spec,
                 label: chipLabel(prefix: parameter.label, spec: parameter.spec),
                 placeholder: parameter.label,
                 accent: theme.color("fg-muted"))
        }
    }

    // Cursor's own hues are tuned for dark surfaces; on light the theme's
    // matching status tokens keep the chips legible.
    private var cursorContextAccent: Color {
        theme.darkMode ? Color(.sRGB, red: 0.28, green: 0.72, blue: 0.88, opacity: 1) : theme.color("info")
    }

    private var cursorFastAccent: Color {
        theme.darkMode ? Color(.sRGB, red: 0.48, green: 0.82, blue: 0.42, opacity: 1) : theme.color("add")
    }

    var booleanConfigOptions: [ACPConfigOption] {
        configOptions.filter {
            $0.type == "boolean" && $0.currentBoolValue != nil
                && !ACPChipState.isFastModeConfigOption($0)
        }
    }

    /// Agent-defined boolean options carry no icon, so they render as a
    /// labelled pill with the same outlined on/off treatment as the fast-mode
    /// and auto-run buttons.
    func booleanConfigToggle(_ option: ACPConfigOption) -> some View {
        let isEnabled = option.currentBoolValue ?? false
        let name = option.name.isEmpty ? option.id : option.name
        return Button {
            onConfigValue(option.id, .boolean(!isEnabled))
        } label: {
            Text(name)
                .font(scale.meta.font(weight: .semibold))
                .foregroundStyle(booleanOptionFg(isEnabled: isEnabled))
                .padding(.horizontal, scale.space[2])
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: scale.radius.medium).fill(booleanOptionBg(isEnabled: isEnabled))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: scale.radius.medium)
                        .strokeBorder(booleanOptionBorder(isEnabled: isEnabled), lineWidth: 0.75)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityValue(isEnabled ? "On" : "Off")
        .help("\(name): \(isEnabled ? "on" : "off")")
    }

    func booleanOptionBg(isEnabled: Bool) -> Color {
        isEnabled ? booleanOptionAccent.opacity(0.20) : theme.color("bg-3").opacity(0.7)
    }

    func booleanOptionBorder(isEnabled: Bool) -> Color {
        isEnabled ? booleanOptionAccent.opacity(0.55) : theme.color("line")
    }

    func booleanOptionFg(isEnabled: Bool) -> Color {
        isEnabled
            ? ACPSelectChip.labelForeground(accent: booleanOptionAccent, theme: theme)
            : theme.color("fg-muted")
    }

    // Every theme hue near the toolbar is already taken (mode accent,
    // thinking, auto-run, fast mode, model), so enabled options get a
    // magenta of their own. labelForeground keeps the light variant legible.
    private var booleanOptionAccent: Color {
        theme.darkMode
            ? Color(.sRGB, red: 0.90, green: 0.52, blue: 0.76, opacity: 1)
            : Color(.sRGB, red: 0.78, green: 0.25, blue: 0.56, opacity: 1)
    }

    func selectedName(spec: ChipSpec, fallback: String) -> String {
        if let id = spec.currentId,
           let item = spec.options.first(where: { $0.id == id }) {
            return item.name
        }
        return spec.currentId ?? fallback
    }

    func chip(spec: ChipSpec,
                      label: String,
                      placeholder: String,
                      accent: Color,
                      searchDescriptions: Bool = true,
                      searchIdentifiers: Bool = true,
                      fillsWidth: Bool = false,
                      fallbackIcon: ACPSelectChip.Icon? = nil,
                      curation: ModelCurationControls? = nil) -> some View {
        let items = spec.options.map {
            ACPSelectChip.Item(
                id: $0.id, name: $0.name, description: itemDescription($0),
                icon: $0.kind.map { .system($0.iconSystemName) },
                badge: $0.id == spec.recommendedId ? "Recommended" : nil)
        }
        let curated = curation?.curate(items, currentID: spec.currentId)
        return ACPSelectChip(
            label: label,
            placeholder: placeholder,
            accent: accent,
            items: curated?.items ?? items,
            selectedId: spec.currentId,
            searchDescriptions: searchDescriptions,
            searchIdentifiers: searchIdentifiers,
            fillsWidth: fillsWidth,
            fallbackIcon: fallbackIcon,
            onSelect: { item in onSelect(spec, item.id) },
            curationActions: curated?.actions
        )
    }

    /// A model's row names the effort levels that model offers, under its
    /// description, in the effort chip's own words.
    private func itemDescription(_ item: ChipSpec.Item) -> String? {
        guard let efforts = item.reasoningEfforts else { return item.description }
        let names = Dictionary(
            (chipState.thinking?.options ?? []).map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let summary = ACPModelEfforts.summary(efforts, names: names)
        guard let description = item.description, !description.isEmpty else { return summary }
        return description + "\n" + summary
    }

    /// "Fast: On" when a value is selected, the bare prefix while pending.
    private func chipLabel(prefix: String, spec: ChipSpec) -> String {
        if let id = spec.currentId,
           let item = spec.options.first(where: { $0.id == id }) {
            return "\(prefix): \(item.name)"
        }
        return prefix
    }
}

/// Auto-run pill visuals. Mirrors the design's outlined-pill treatment: dark
/// accent-tinted fill when active, plain dark when inactive. No glow or filled
/// gradient; that styling diverges from the handoff.
struct ACPAutoRunToggle: View {
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    let isEnabled: Bool
    let isDisabled: Bool
    let help: String
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            Image(systemName: ACPComposerControlPresentation.autoRunIconName(isEnabled: isEnabled))
                .font(scale.meta.font(weight: .bold))
                .foregroundStyle(foreground)
                .frame(width: 28, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: scale.radius.medium).fill(background)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: scale.radius.medium)
                        .strokeBorder(border, lineWidth: 0.75)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Auto-run")
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.5 : 1.0)
        .help(help)
    }

    private var background: Color { Self.background(isEnabled: isEnabled, theme: theme) }
    private var border: Color { Self.border(isEnabled: isEnabled, theme: theme) }
    private var foreground: Color { Self.foreground(isEnabled: isEnabled, theme: theme) }

    static func background(isEnabled: Bool, theme: Theme) -> Color {
        isEnabled
            ? theme.color("caution").opacity(0.20)
            : theme.color("bg-3").opacity(0.7)
    }

    static func border(isEnabled: Bool, theme: Theme) -> Color {
        isEnabled
            ? theme.color("caution").opacity(0.55)
            : theme.color("line")
    }

    static func foreground(isEnabled: Bool, theme: Theme) -> Color {
        isEnabled
            ? ACPSelectChip.labelForeground(accent: theme.color("caution"), theme: theme)
            : theme.color("fg-muted")
    }
}
