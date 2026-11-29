import Foundation
import AlasFoundation
import AlasModel

public enum CommitContextBuilder: Sendable {
    /// Build the stdin payload for the AI CLI: a `#`-commented header
    /// followed by `---` followed by the staged diff. Empty header
    /// sections are omitted.
    public static func build(
        branch: String?,
        base: String?,
        recentSubjects: [String],
        priorMessage: GitService.HeadMessage?,
        diff: String
    ) -> String {
        var lines: [String] = []
        lines.append("# Branch: \(branch ?? "(detached)")")
        if let base { lines.append("# Base: \(base)") }
        if !recentSubjects.isEmpty {
            lines.append("# Recent subjects on this branch:")
            for s in recentSubjects {
                lines.append("#   \(s)")
            }
        }
        if let prior = priorMessage {
            lines.append("# Amending previous commit:")
            lines.append("#   \(prior.subject)")
            if !prior.body.isEmpty {
                lines.append("#")
                for line in prior.body.split(separator: "\n", omittingEmptySubsequences: false) {
                    lines.append("#   \(line)")
                }
            }
        }
        lines.append("---")
        return lines.joined(separator: "\n") + "\n" + diff
    }

    public static func buildForCommitEdit(
        branch: String?,
        base: String?,
        nearbySubjects: [String],
        priorMessage: GitService.HeadMessage,
        diff: String
    ) -> String {
        var lines: [String] = []
        lines.append("# Editing existing commit message")
        lines.append("# Branch: \(branch ?? "(detached)")")
        if let base { lines.append("# Base: \(base)") }
        if !nearbySubjects.isEmpty {
            lines.append("# Nearby subjects on this branch:")
            for subject in nearbySubjects { lines.append("#   \(subject)") }
        }
        lines.append("# Current commit message:")
        lines.append("#   \(priorMessage.subject)")
        if !priorMessage.body.isEmpty {
            lines.append("#")
            for line in priorMessage.body.split(separator: "\n", omittingEmptySubsequences: false) {
                lines.append("#   \(line)")
            }
        }
        lines.append("---")
        return lines.joined(separator: "\n") + "\n" + diff
    }

    /// The `build` payload for what is staged in `worktreePath`.
    public static func staged(
        worktreePath: URL,
        base: String?,
        priorMessage: GitService.HeadMessage?
    ) async throws -> String {
        async let diff = Process.git(["diff", "--cached", "--no-color"], cwd: worktreePath)
        async let recent = Process.git(["log", "-3", "--pretty=format:%s"], cwd: worktreePath)
        async let branchResult = Process.git(["rev-parse", "--abbrev-ref", "HEAD"], cwd: worktreePath)
        let branch = try await branchResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await build(
            branch: branch == "HEAD" ? nil : branch,
            base: base,
            recentSubjects: recent.stdout.split(separator: "\n", omittingEmptySubsequences: true).map(String.init),
            priorMessage: priorMessage,
            diff: diff.stdout
        )
    }
}
