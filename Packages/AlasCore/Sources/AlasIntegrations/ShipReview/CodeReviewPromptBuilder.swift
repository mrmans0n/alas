import Foundation

/// A finding from an earlier round that is still open, with the owner's
/// replies, so the reviewer can check whether it was fixed.
public struct CodeReviewEarlierFinding: Equatable, Sendable {
    public let id: String
    public let path: String
    public let line: Int?
    public let body: String
    /// "Author: text", oldest first.
    public let replies: [String]

    public init(id: String, path: String, line: Int?, body: String, replies: [String]) {
        self.id = id
        self.path = path
        self.line = line
        self.body = body
        self.replies = replies
    }
}

public struct CodeReviewPromptInput: Equatable, Sendable {
    /// Why the review runs, which picks the verdict guidance.
    public enum Purpose: Equatable, Sendable {
        /// Review before push: findings hold the push back.
        case beforePush
        /// A review a review tab asked for.
        case review
    }

    public var globalPrompt: String
    public var instructions: CodeReviewInstructions
    public var purpose: Purpose
    /// The line under "What to review".
    public var subject: String
    public var diff: CodeReviewDiff
    public var earlierFindings: [CodeReviewEarlierFinding]
    /// Findings the author dismissed in earlier rounds.
    public var dismissedFindings: [CodeReviewEarlierFinding]
    /// The reviewer's working directory is not at the reviewed revision: an
    /// SSH worktree reviewing a commit it isn't at.
    public var workingDirectoryDiffers: Bool

    /// Characters of patch text the prompt carries before it lists the
    /// remaining files by path.
    public static let diffCap = 200_000

    public init(
        globalPrompt: String,
        instructions: CodeReviewInstructions,
        purpose: Purpose,
        subject: String,
        diff: CodeReviewDiff,
        earlierFindings: [CodeReviewEarlierFinding],
        dismissedFindings: [CodeReviewEarlierFinding] = [],
        workingDirectoryDiffers: Bool = false
    ) {
        self.globalPrompt = globalPrompt
        self.instructions = instructions
        self.purpose = purpose
        self.subject = subject
        self.diff = diff
        self.earlierFindings = earlierFindings
        self.dismissedFindings = dismissedFindings
        self.workingDirectoryDiffers = workingDirectoryDiffers
    }
}

public enum CodeReviewPromptBuilder {
    /// Global prompt, then the repo, project and local instruction layers
    /// (empty ones skipped), then the Alas section: what to review, earlier
    /// and dismissed findings, rules, the diff and the output format.
    public static func build(_ input: CodeReviewPromptInput) -> String {
        var sections: [String] = []
        if let global = nonBlank(input.globalPrompt) { sections.append(global) }
        let layers: [(String, String?)] = [
            ("## Repository review instructions", input.instructions.repoFile),
            ("## Project review instructions", input.instructions.project),
            ("## Your review instructions", input.instructions.localFile),
        ]
        for (heading, text) in layers {
            if let text = nonBlank(text) { sections.append("\(heading)\n\n\(text)") }
        }

        sections.append("## What to review\n\n\(input.subject)")

        if !input.earlierFindings.isEmpty {
            var lines = ["## Earlier findings", ""]
            for finding in input.earlierFindings {
                let location = finding.line.map { "\(finding.path):\($0)" } ?? finding.path
                lines.append("- [\(finding.id)] \(location) \(finding.body)")
                lines.append(contentsOf: finding.replies.map { "  - \($0)" })
            }
            lines.append("")
            // Ship files each round in a new session, so a finding that still
            // applies must be reported again; a tab files into the same one,
            // where it is still open.
            let stillApplying = switch input.purpose {
            case .beforePush: "Report any that still apply again as new findings."
            case .review: "Leave the ones that still apply out of `findings`: they stay open."
            }
            lines.append("Check each one. Put the ids of the ones now fixed in `resolved`. \(stillApplying)")
            sections.append(lines.joined(separator: "\n"))
        }

        if !input.dismissedFindings.isEmpty {
            var lines = ["## Dismissed findings", "", "The author dismissed these. Don't report them again."]
            for finding in input.dismissedFindings {
                let location = finding.line.map { "\(finding.path):\($0)" } ?? finding.path
                lines.append("- \(location) \(finding.body)")
            }
            sections.append(lines.joined(separator: "\n"))
        }

        var rules = "## Rules\n\nYou are reviewing, not editing. Don't modify files, run commands, or call Alas tools. You may read files in the worktree for context."
        if input.workingDirectoryDiffers {
            rules += " The files in your working directory are not at the reviewed revision: judge the change from the diff, and expect files you read to differ."
        }
        sections.append(rules)

        let split = input.diff.included(cap: CodeReviewPromptInput.diffCap)
        var diffSection = ["## Diff"]
        // A diff with sections (staged and unstaged changes) keeps them apart:
        // one path can change in both, and a finding names the one it means.
        var groups: [(name: String?, files: [CodeReviewDiff.File])] = []
        for file in split.included {
            if let last = groups.indices.last, groups[last].name == file.section {
                groups[last].files.append(file)
            } else {
                groups.append((file.section, [file]))
            }
        }
        for group in groups {
            let patches = group.files.map(\.patch).joined(separator: "\n")
            let fence = ShepherdPromptBuilder.fence(for: patches)
            let block = "\(fence)diff\n\(patches)\n\(fence)"
            diffSection.append(group.name.map { "Section `\($0)`:\n\n\(block)" } ?? block)
        }
        if !split.omitted.isEmpty {
            diffSection.append(
                "These files are part of the change but too large to include. Read these files from the worktree:\n"
                    + split.omitted.map { "- \($0)" }.joined(separator: "\n")
            )
        }
        sections.append(diffSection.joined(separator: "\n\n"))

        sections.append("## Output\n\n" + outputFormat(input.purpose, sectioned: input.diff.hasSections))
        return sections.joined(separator: "\n\n")
    }

    private static let outputSchema = """
        {"verdict": "approve" | "request_changes" | "comment",
         "summary": "<two or three sentences>",
         "findings": [{"path": "<repo-relative path>", "line": <new-side line>, "end_line": <optional>, "body": "<problem and concrete fix, Markdown>"}],
         "resolved": ["<earlier finding id>"]}
        """

    private static func outputFormat(_ purpose: CodeReviewPromptInput.Purpose, sectioned: Bool) -> String {
        let fence = ShepherdPromptBuilder.fence(for: outputSchema)
        let blocking = switch purpose {
        case .beforePush: "before pushing"
        case .review: "before this change merges"
        }
        let sectionRule = sectioned
            ? "\nGive each finding a \"section\" naming the diff section its line is in."
            : ""
        return """
            End your reply with exactly one JSON block in this shape and nothing after it:
            \(fence)json
            \(outputSchema)
            \(fence)
            Use "approve" when nothing needs fixing, "request_changes" when any finding must be fixed \(blocking), and "comment" for optional suggestions only.\(sectionRule)
            """
    }

    private static func nonBlank(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
