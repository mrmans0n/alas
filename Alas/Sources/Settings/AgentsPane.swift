import SwiftUI

struct AgentsPane: View {
    @Environment(\.designScale) private var scale
    @Bindable var state: AppState
    @Environment(\.theme) var theme
    var onNavigate: (SettingsSection) -> Void = { _ in }

    @State private var editing: EditTarget?
    @State private var registryBrowser: RegistryBrowserRequest?
    @State private var piAdapterState: PiMCPAdapterInspector.State = .unknown
    /// The agent the Models group shows.
    @State private var modelsAgentID: String?
    /// Where the pane is scrolled to, by view id; set to show the Models group.
    @State private var scrolledTo: String?
    private static let modelsAnchor = "agent-models"

    /// Opens the ACP registry sheet, optionally pre-searched for one agent.
    struct RegistryBrowserRequest: Identifiable {
        let id = UUID()
        var query = ""
    }

    /// The sheet's content depends on what was clicked: existing agent (by
    /// id) or a brand-new custom (`.new`).
    enum EditTarget: Identifiable {
        case existing(String)
        case new
        var id: String {
            switch self {
            case .existing(let id): return id
            case .new: return "__new__"
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Agents").font(SettingsPaneStyle.titleFont)
                Text("CLI agents Alas can detect, launch on worktree create, and use for AI commit messages.")
                    .font(scale.metaFont).foregroundColor(theme.color("fg-dim"))
                    .padding(.bottom, scale.space[3])

                VStack(alignment: .leading, spacing: 0) {
                    Text("AVAILABLE AGENTS")
                        .font(scale.caption.font(weight: .semibold))
                        .tracking(0.6)
                        .foregroundColor(theme.color("fg-dim"))
                        .padding(.bottom, scale.space[4])
                    cardGrid
                    Text("Is your agent not on the list? [Browse the ACP registry](alas-agents:registry) or [add it manually](alas-agents:custom).")
                        .font(scale.metaFont)
                        .foregroundColor(theme.color("fg-dim"))
                        .tint(theme.color("accent"))
                        .padding(.top, scale.space[3])
                        .environment(\.openURL, OpenURLAction { url in
                            if url.absoluteString == "alas-agents:registry" {
                                registryBrowser = RegistryBrowserRequest()
                            } else {
                                editing = .new
                            }
                            return .handled
                        })
                }
                .padding(.bottom, scale.space[4])

                SettingsGroup(title: "Agent defaults") {
                    SettingsRow(
                        name: "Default agent",
                        desc: "Used for new worktrees and preselected in the agent launcher. Projects can override this default."
                    ) {
                        autoLaunchPicker
                    }
                    SettingsRow(
                        name: "Bypass permissions",
                        desc: "Append the agent's --bypass-permissions flag when auto-launching. Only applied when the selected agent supports it."
                    ) {
                        AlasToggle(on: state.bind(\.agents.worktreeAutoLaunch.useBypassPermissions))
                    }
                }

                AgentModelsSection(state: state, agentID: $modelsAgentID)
                    .id(Self.modelsAnchor)

                SettingsGroup(title: "Harness") {
                    SettingsRow(name: "Expose Alas tools to agents",
                                desc: "Give chat agents an MCP server with Alas actions: open files, manage worktrees, and open reviews. Applies to newly connected sessions.") {
                        AlasToggle(on: state.bind(\.harness.exposeAlasMCP))
                    }
                    SettingsRow(name: "Alas agent skills",
                                desc: "Skills that teach agents to drive Alas with the alas CLI: one that routes, and one each for reviews, delegation, previews, computer use and devices. Install them when an agent's MCP policy blocks or caps the Alas MCP server. They go to ~/.agents/skills, and to ~/.claude/skills when Claude Code is set up.") {
                        AlasSkillsControl(state: state)
                    }
                    SettingsRow(name: "Resume automatically after usage limits",
                                desc: "When a provider usage limit stops a session, continue it after the limit resets. When the reset time is unknown, check again periodically for up to a day.") {
                        AlasToggle(on: state.bind(\.harness.acpAutoResumeAfterUsageLimit))
                    }
                    SettingsRow(name: "Continue interrupted sessions after restart",
                                desc: "When a crash, update, or reboot ends a turn, ask the agent to continue it on the next launch and resend queued messages whose delivery could not be confirmed.") {
                        AlasToggle(on: state.bind(\.harness.acpContinueInterruptedSessions))
                    }
                    SettingsRow(name: "Alas MCP transport",
                                desc: "How the built-in Alas MCP server is delivered. Use HTTP if your agent restricts stdio MCP servers by policy. ACP serves it over the agent's own connection, falling back to HTTP for agents that do not support that.") {
                        Picker("", selection: state.bind(\.harness.alasMCPTransport)) {
                            Text("Standard I/O (default)").tag(AlasMCPTransport.stdio)
                            Text("HTTP (localhost)").tag(AlasMCPTransport.http)
                            Text("ACP connection").tag(AlasMCPTransport.acp)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .disabled(!state.config.harness.exposeAlasMCP)
                    }
                    SettingsRow(
                        name: "Terminal / Harness",
                        desc: "Configure harness notifications and install hooks."
                    ) {
                        AlasButton(title: "Open Terminal Settings", style: .subtle) {
                            onNavigate(.terminal)
                        }
                    }
                    if piAdapterState != .installed {
                        SettingsRow(name: "Pi MCP adapter",
                                    desc: "Pi reaches MCP servers through the pi-mcp-adapter extension.") {
                            AlasButton(title: "Install pi-mcp-adapter", style: .subtle) {
                                Task {
                                    _ = await state.installPiMCPAdapter()
                                    piAdapterState = PiMCPAdapterInspector.state()
                                }
                            }
                        }
                    }
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, scale.space[5]).padding(.vertical, scale.space[5])
        }
        .scrollPosition(id: $scrolledTo, anchor: .top)
        .onAppear {
            piAdapterState = PiMCPAdapterInspector.state()
            openPendingModels()
        }
        .onChange(of: state.pendingModelSettingsAgentID) { openPendingModels() }
        .sheet(item: $editing) { target in
            AgentEditView(
                state: state,
                target: target,
                onDismiss: { editing = nil }
            )
        }
        .sheet(item: $registryBrowser) { request in
            ACPRegistryBrowserView(
                state: state,
                initialQuery: request.query,
                onDismiss: { registryBrowser = nil }
            )
        }
    }

    /// Shows the agent a model picker's "Manage models…" asked for, the way
    /// Settings › Remote opens a paired Mac's sheet.
    private func openPendingModels() {
        guard let agentID = state.pendingModelSettingsAgentID else { return }
        state.pendingModelSettingsAgentID = nil
        modelsAgentID = agentID
        // Cleared first so a second request scrolls again; set after this
        // update lays the group out, since on the first open there is
        // nothing to scroll to before then.
        scrolledTo = nil
        DispatchQueue.main.async { withAnimation { scrolledTo = Self.modelsAnchor } }
    }

    private var autoLaunchPicker: some View {
        Picker("", selection: Binding(
            get: { state.config.agents.worktreeAutoLaunch.agentId ?? "none" },
            set: { newValue in
                state.config.agents.worktreeAutoLaunch.agentId =
                    (newValue == "none") ? nil : newValue
                state.saveConfig()
            }
        )) {
            Text("None").tag("none")
            ForEach(state.agentRegistry.enabled()) { agent in
                Label {
                    Text(agent.displayName)
                } icon: {
                    Image(nsImage: AgentLogoView.menuImage(for: agent, size: 14))
                }
                .tag(agent.id)
            }
        }
        .pickerStyle(.menu)
        .settingsDropdownFrame()
    }

    private var cardGrid: some View {
        let columns = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
        return LazyVGrid(columns: columns, spacing: 8) {
            ForEach(state.agentRegistry.agents) { agent in
                AgentCard(
                    agent: agent,
                    installed: installedIds.contains(agent.id),
                    onTap: {
                        if agent.acpRegistryID != nil {
                            registryBrowser = RegistryBrowserRequest(query: agent.displayName)
                        } else {
                            editing = .existing(agent.id)
                        }
                    },
                    onToggle: { isOn in toggleEnabled(agent: agent, isOn: isOn) }
                )
            }
        }
    }

    private var installedIds: Set<String> {
        Set(state.agentRegistry.installed().map(\.id))
    }

    private func toggleEnabled(agent: AgentDefinition, isOn: Bool) {
        if agent.isBuiltin {
            var entry = state.config.agents.builtinState[agent.id]
                ?? BuiltinAgentState(isEnabled: true, binaryOverride: nil)
            entry.isEnabled = isOn
            state.config.agents.builtinState[agent.id] = entry
        } else if let idx = state.config.agents.custom.firstIndex(where: { $0.id == agent.id }) {
            state.config.agents.custom[idx].isEnabled = isOn
        } else if let idx = state.config.agents.registry.firstIndex(where: { $0.id == agent.id }) {
            state.config.agents.registry[idx].isEnabled = isOn
        }
        state.saveConfig()
        state.rescanAgents()
    }
}

private struct AgentCard: View {
    @Environment(\.designScale) private var scale
    let agent: AgentDefinition
    let installed: Bool
    let onTap: () -> Void
    let onToggle: (Bool) -> Void
    @Environment(\.theme) var theme

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    AgentLogoView(agent: agent)
                    Text(agent.displayName)
                        .font(scale.emphasisFont)
                        .foregroundColor(theme.color("fg"))
                    statusPill
                    Spacer(minLength: 0)
                    AlasToggle(on: Binding(
                        get: { agent.isEnabled },
                        set: { onToggle($0) }
                    ))
                    .disabled(!installed)
                    .opacity(installed ? 1 : 0.4)
                }
                Text(agent.resolvedBinary)
                    .font(scale.meta.font(design: .monospaced))
                    .foregroundColor(theme.color("fg-dim"))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(scale.space[3])
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.color("bg-2"))
            .overlay(
                RoundedRectangle(cornerRadius: scale.radius.medium)
                    .stroke(theme.color("line-soft"), lineWidth: 0.5)
            )
            .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var statusPill: some View {
        if agent.acpRegistryID != nil {
            pill(text: "registry", fg: theme.color("accent"))
        } else if !agent.isBuiltin {
            pill(text: "custom", fg: theme.color("accent"))
        } else if installed {
            pill(text: "installed", fg: theme.color("add"))
        } else {
            pill(text: "missing", fg: theme.color("warn"))
        }
    }

    private func pill(text: String, fg: Color) -> some View {
        Text(text)
            .font(scale.caption.font(weight: .regular))
            .foregroundColor(fg)
            .padding(.horizontal, scale.space[2]).padding(.vertical, scale.space[0])
            .background(fg.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: scale.radius.small))
    }
}
