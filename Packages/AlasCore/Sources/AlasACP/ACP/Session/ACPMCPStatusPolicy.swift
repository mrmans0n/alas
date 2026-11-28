import Foundation
import AlasModel

/// What keeps the built-in "alas" MCP server out of the attached agent.
public enum BuiltInMCPPolicyBlock: Equatable, Sendable {
    /// A managed MCP allowlist (Codex requirements), which allows servers by
    /// name and by URL or command. `source` names where it comes from.
    case allowlist(source: String)
    /// Claude Code's managed `disableSideloadFlags`: MCP servers only from
    /// sources an administrator approved, so no name or transport gets past it.
    case sideloadDisabled
}

/// Warning state for the built-in "alas" MCP server on the current attach.
/// Drives the status control's warning treatment and whether the
/// "switch to HTTP transport" action is offered.
public enum BuiltInMCPWarning: Equatable, Sendable {
    /// The built-in server is registered (or not requested) — no warning.
    case none
    /// Attached over stdio, not registered, and the adapter supports HTTP:
    /// switching transport is a viable remedy.
    case canSwitchToHTTP
    /// Already attached over HTTP but still not registered — switching
    /// transport would not help.
    case alreadyHTTP
    /// Attached over stdio, not registered, and the adapter has no HTTP MCP
    /// support, so offering the switch would loop back to stdio.
    case httpUnsupported
    /// The agent's managed policy disables the server before it can start,
    /// so neither a transport switch nor a reconnect alone helps.
    case blockedByAgentPolicy(BuiltInMCPPolicyBlock)
}

/// Presentation-only state for the MCP attachment status control. The
/// planner's summary never retains resolved commands, environment values, or
/// headers, and this policy deliberately keeps the same boundary.
public struct ACPMCPStatusState: Equatable, Sendable {
    public struct Row: Equatable, Identifiable, Sendable {
        public let id: String
        public let name: String
        public let transport: String
        public let detail: String
        public let isRequested: Bool
        /// Present on repo-defined rows the user can enable or disable
        /// right from this control.
        public let repoToggle: RepoToggle?
    }

    /// The enable/disable/approve affordance a repo-defined server's row carries.
    public enum RepoToggle: Equatable, Sendable {
        case enable
        case disable
        /// Re-approving a declined repo server from the status control.
        case approve
    }

    public let requestedCount: Int
    public let skippedCount: Int
    public let isStale: Bool
    public let rows: [Row]
    public let preambleDetail: String?
    public let externalRows: [Row]?
    public let showsAdapterInstallAction: Bool
    public let builtInWarning: BuiltInMCPWarning
    public let hasBuiltInWarning: Bool
    public let showsSwitchToHTTPAction: Bool
    /// A reconnect re-runs the attachment plan: it applies changed settings,
    /// retries a built-in server that did not start, and asks an SSH host's
    /// helper for a relay route again.
    public let showsReconnectAction: Bool

    /// Nil `currentServers` skips the stale check, for a reader without the project's configuration.
    public init?(
        summary: MCPAttachmentSummary?,
        currentServers: [ProjectMCPServer]?,
        preamblePending: Bool = false,
        preambleSent: Bool = false,
        externalStatus: ACPMCPExternalStatus? = nil,
        builtInRegistration: MCPServerRegistration = .unknown,
        builtInPolicyBlock: BuiltInMCPPolicyBlock? = nil,
        adapterSupportsHTTP: Bool = true
    ) {
        guard let summary,
              !summary.statuses.isEmpty || !(currentServers ?? []).isEmpty else {
            return nil
        }

        // Derive the transport from what the session actually attached with —
        // the built-in status row — not the (possibly newer) config preference.
        let attachedBuiltInTransport = summary.statuses
            .first { $0.id == BuiltInAlasMCP.statusId }?.transport
        if builtInRegistration != .notRegistered {
            builtInWarning = .none
        } else if let builtInPolicyBlock {
            builtInWarning = .blockedByAgentPolicy(builtInPolicyBlock)
        } else if attachedBuiltInTransport == .http {
            // Already on HTTP and still not registered — the switch cannot help.
            builtInWarning = .alreadyHTTP
        } else if adapterSupportsHTTP {
            builtInWarning = .canSwitchToHTTP
        } else {
            // stdio + not registered, but the adapter has no HTTP MCP support:
            // switching would fall back to stdio again and loop.
            builtInWarning = .httpUnsupported
        }
        hasBuiltInWarning = builtInWarning != .none
        showsSwitchToHTTPAction = builtInWarning == .canSwitchToHTTP

        isStale = currentServers.map {
            summary.configurationFingerprint != MCPAttachmentPlanner.configurationFingerprint(for: $0)
        } ?? false
        rows = summary.statuses.map { Self.row($0) }
        showsReconnectAction = isStale || hasBuiltInWarning || summary.statuses.contains {
            if case .skipped(.remoteRelayUnavailable) = $0.disposition { true } else { false }
        }

        if preamblePending {
            preambleDetail = "Context preamble pending — sent with the next prompt"
        } else if preambleSent {
            preambleDetail = "Context preamble sent"
        } else {
            preambleDetail = nil
        }

        if let externalStatus {
            let cliRow = Row(
                id: "external-cli", name: "alas tools",
                transport: "CLI",
                detail: externalStatus.cliActive
                    ? "via alas CLI (environment injected)"
                    : "unavailable (Alas CLI not injected)",
                isRequested: externalStatus.cliActive,
                repoToggle: nil)
            let availability = externalStatus.adapterServerAvailability
            let adapterDetail: String
            let adapterIsRequested: Bool
            let adapterCountsAsSkipped: Bool
            switch availability {
            case .available:
                adapterDetail = "via pi-mcp-adapter"
                adapterIsRequested = true
                adapterCountsAsSkipped = false
            case .userManaged:
                adapterDetail = "using your existing .pi/mcp.json"
                adapterIsRequested = false
                adapterCountsAsSkipped = true
            case .syncFailed:
                adapterDetail = "config sync failed — see logs"
                adapterIsRequested = false
                adapterCountsAsSkipped = true
            case .notInstalled:
                adapterDetail = "requires the pi-mcp-adapter extension"
                adapterIsRequested = false
                adapterCountsAsSkipped = true
            case .noServers:
                adapterDetail = "via pi-mcp-adapter"
                adapterIsRequested = false
                adapterCountsAsSkipped = false
            }
            let adapterRow = Row(
                id: "external-adapter", name: "user MCP servers",
                transport: "pi-mcp-adapter",
                detail: adapterDetail,
                isRequested: adapterIsRequested,
                repoToggle: nil)
            let skippedRows = externalStatus.skippedServerStatuses.map {
                Self.row($0, idPrefix: "external-skipped-")
            }
            // Repo-defined servers the plan requested get real rows here too:
            // `.external` injection replaces the attachment rows wholesale, so
            // without them an approved repo server would be invisible — and its
            // Disable action unreachable — in this presentation.
            let requestedRepoRows = externalStatus.requestedServerStatuses
                .filter { $0.id.hasPrefix(RepoConfig.repoServerIDPrefix) }
                .map { Self.row($0, idPrefix: "external-requested-") }
            let rows = [cliRow, adapterRow] + requestedRepoRows + skippedRows
            externalRows = rows
            requestedCount = rows.count(where: \.isRequested)
            skippedCount = (cliRow.isRequested ? 0 : 1)
                + (adapterCountsAsSkipped ? 1 : 0)
                + skippedRows.count
            showsAdapterInstallAction = availability == .notInstalled
                && externalStatus.canInstallAdapterLocally
        } else {
            externalRows = nil
            requestedCount = summary.statuses.count { $0.disposition == .requested }
            skippedCount = summary.statuses.count - requestedCount
            showsAdapterInstallAction = false
        }
    }

    public var summaryText: String {
        "\(requestedCount) requested"
    }

    public var accessibilitySummary: String {
        var parts = ["MCP: \(requestedCount) requested"]
        if skippedCount > 0 {
            parts.append("\(skippedCount) skipped")
        }
        if isStale {
            parts.append("New settings apply on reconnect.")
        }
        if let builtInWarningText { parts.append(builtInWarningText) }
        return parts.joined(separator: ", ")
    }

    /// What is wrong with the built-in server, when something is.
    public var builtInWarningText: String? {
        switch builtInWarning {
        case .none: nil
        case .canSwitchToHTTP: "Alas MCP server not started — switch to HTTP transport"
        case .httpUnsupported: "Alas MCP server not started and this agent has no HTTP MCP support"
        case .alreadyHTTP: "Alas MCP server not started over HTTP"
        case .blockedByAgentPolicy: "Alas MCP server blocked by the agent's managed policy"
        }
    }

    private static func row(_ status: MCPAttachmentServerStatus, idPrefix: String = "") -> Row {
        let transport: String
        switch status.transport {
        case .stdio: transport = "stdio"
        case .http: transport = "HTTP"
        case .sse: transport = "Legacy SSE"
        case .acp: transport = "ACP"
        }

        switch status.disposition {
        case .requested:
            return .init(
                id: idPrefix + status.id,
                name: status.name,
                transport: transport,
                detail: "Requested",
                isRequested: true,
                repoToggle: status.id.hasPrefix(RepoConfig.repoServerIDPrefix) ? .disable : nil
            )
        case let .skipped(reason):
            return .init(
                id: idPrefix + status.id,
                name: status.name,
                transport: transport,
                detail: skipDetail(reason),
                isRequested: false,
                repoToggle: repoToggle(for: reason)
            )
        }
    }

    /// Declined repo servers carry an approve affordance so an accidental
    /// decline is recoverable; disabled ones keep their enable toggle; an
    /// unapproved server stays banner-owned.
    private static func repoToggle(for reason: MCPAttachmentSkipReason) -> RepoToggle? {
        switch reason {
        case .repoDisabled: return .enable
        case .repoDeclined: return .approve
        default: return nil
        }
    }

    private static func skipDetail(_ reason: MCPAttachmentSkipReason) -> String {
        switch reason {
        case .unsupportedTransport:
            return "Skipped: unsupported transport"
        case let .missingVariable(variable):
            return "Skipped: missing \(variable)"
        case .invalidConfiguration:
            return "Skipped: invalid configuration"
        case .unavailableMember:
            return "Skipped: checkout member unavailable"
        case .repoNotApproved:
            return "Skipped: not enabled (repo)"
        case .repoDeclined:
            return "Skipped: declined (repo)"
        case .repoDisabled:
            return "Skipped: disabled (repo)"
        case let .remoteRelayUnavailable(reason):
            return "Unavailable on the SSH host: \(reason)"
        }
    }
}
