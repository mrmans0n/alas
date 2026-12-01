import Foundation
import AlasModel

/// Launch-environment defaults for the built-in Claude adapter.
///
/// Claude Code leaves its `Artifact`, `ArtifactComments` and `ArtifactData`
/// tools off under the Agent SDK unless `CLAUDE_CODE_ARTIFACT` is set, and
/// opens a published artifact in the host's browser unless
/// `CLAUDE_CODE_ARTIFACT_AUTO_OPEN` is `0`. Alas turns the tools on and the
/// browser off, each only when the user has not set the variable: a value in
/// the spec's `extraEnv` (agent settings) or in `inheritedEnvironment` (the
/// environment the adapter process would otherwise inherit) is kept. Remote
/// launches pass `[:]` for `inheritedEnvironment` because the remote user's
/// environment is unknown here. Claude Code applies the `env` of its own
/// settings files after the process environment, so those still win.
public enum ACPClaudeLaunchPolicy {
    public static let defaultEnvironment: [String: String] = [
        "CLAUDE_CODE_ARTIFACT": "1",
        "CLAUDE_CODE_ARTIFACT_AUTO_OPEN": "0",
    ]

    public static func applyingDefaults(
        to spec: ACPLaunchSpec,
        inheritedEnvironment: [String: String]
    ) -> ACPLaunchSpec {
        guard spec.agentID == ACPManagedAdapterDescriptor.claude.agentID else { return spec }
        let missing = defaultEnvironment.filter { key, _ in
            (spec.extraEnv[key] ?? inheritedEnvironment[key]) == nil
        }
        return missing.isEmpty ? spec : spec.mergingExtraEnv(missing)
    }
}
