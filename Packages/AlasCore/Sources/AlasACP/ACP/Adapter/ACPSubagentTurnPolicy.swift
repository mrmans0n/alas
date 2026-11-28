import Foundation

/// Whether an adapter ends a foreground turn at its result while background
/// children it started keep running.
///
/// claude-agent-acp 0.108.1 does this for every client that declares
/// `clientCapabilities.subagents`, which Alas always sends: the subagents RFD
/// has the client keep reading child updates after the prompt response. The
/// RFD defines no agent-side capability, so the adapter says nothing back,
/// and only its identity tells Alas. Every other adapter keeps the turn open
/// until its children end.
public enum ACPSubagentTurnPolicy {
    static let minimumClaudeVersion = "0.108.1"

    public static func endsTurnsAtResult(agentInfo: ACPImplementationInfo?) -> Bool {
        guard let agentInfo,
              ACPManagedAdapterDescriptor.claude.verifiedPackageNames.contains(agentInfo.name)
        else { return false }
        // `-alas.N` marks a downstream build of that upstream release, not a prerelease.
        let version = agentInfo.version.components(separatedBy: "-alas.").first ?? agentInfo.version
        return ACPNativeDelegationControls.isVersion(version, atLeast: minimumClaudeVersion)
    }
}
