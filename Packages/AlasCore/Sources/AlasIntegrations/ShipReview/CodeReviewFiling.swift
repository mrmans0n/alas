import Foundation
import AlasModel
import AlasFeatures

/// The draft comment namespace a finding files under, so it lands on the
/// file the review tab loaded: draft comments are placed by exact `fileID`.
public enum CodeReviewFileNamespace: Equatable, Sendable {
    case fixed(String)
    /// Local changes "all": the diff section the finding is in ("staged" or
    /// "unstaged"), which is the tab's section namespace; `fallback` when the
    /// finding has none.
    case bySection(fallback: String)

    public func namespace(for finding: CodeReviewFinding) -> String {
        switch self {
        case let .fixed(namespace): namespace
        case let .bySection(fallback): finding.section ?? fallback
        }
    }
}

/// Files a reviewer's result in a review session: Ship's rounds and review tabs.
public enum CodeReviewFiling {
    public enum Mode: Sendable {
        /// Ship: each round has its own session, marked reviewed; a clean
        /// result settles every earlier finding of the push.
        case shipRound
        /// A review tab files into the session it reviews: its status stays,
        /// because `findActive` skips reviewed sessions, and only findings the
        /// reviewer names in `resolved` resolve. The tab asks it to leave
        /// still-open findings out, so a clean result says nothing about them.
        case reviewTab
    }

    /// Resolves the earlier agent findings the result reports fixed, saves
    /// its findings as active comments authored by the reviewer, and stores
    /// the verdict. The user's own comments are never resolved.
    @discardableResult
    public static func file(
        _ result: CodeReviewResult,
        findingIDs: [String],
        reviewerLabel: String,
        into session: ReviewSessionRecord,
        namespace: CodeReviewFileNamespace,
        earlierSessions: [ReviewSessionRecord],
        mode: Mode,
        drafts: ReviewDraftCommentStore,
        sessions: ReviewSessionStore,
        now: Date
    ) throws -> ReviewSessionRecord {
        let reviewer = ReviewDraftCommentAuthor.agent(name: reviewerLabel)
        // Earlier findings first, so a clean result can't resolve the ones this round files.
        let fixed = Set(result.resolvedIDs)
        let resolvesAll = mode == .shipRound && result.isClean
        for earlier in earlierSessions {
            for var comment in try drafts.load(sessionID: earlier.target.draftSessionID)
            where comment.isActive && comment.effectiveAuthor.isAgent && (resolvesAll || fixed.contains(comment.id)) {
                comment.state = .resolved
                comment.resolvedBy = reviewer
                comment.updatedAt = now
                try drafts.save(comment)
            }
        }
        for (commentID, finding) in zip(findingIDs, result.findings) {
            let anchor: ReviewDraftCommentAnchor = switch finding.anchor {
            case let .line(start, end): .line(side: .new, startLine: start, endLine: end == start ? nil : end, selectedText: nil)
            case .file: .file
            }
            try drafts.save(ReviewDraftComment(
                id: commentID,
                sessionID: session.target.draftSessionID,
                fileID: DiffReviewFileID(namespace: namespace.namespace(for: finding), path: finding.path),
                path: finding.path,
                anchor: anchor,
                bodyMarkdown: finding.body,
                state: .active,
                createdAt: now,
                updatedAt: now,
                author: reviewer
            ))
        }
        var filed = session
        switch mode {
        case .shipRound:
            filed = session.markedReviewed(verdict: result.verdict, summary: result.summary, now: now)
        case .reviewTab:
            filed.verdict = ReviewSessionVerdict(verdict: result.verdict, summary: result.summary, reviewedAt: now)
            filed.updatedAt = now
        }
        try sessions.save(filed)
        return filed
    }
}
