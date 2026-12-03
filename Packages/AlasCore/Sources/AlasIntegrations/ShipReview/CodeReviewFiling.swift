import Foundation
import AlasModel
import AlasFeatures

/// The draft comment namespace a finding files under, so it lands on the
/// file the review tab loaded: draft comments are placed by exact `fileID`.
public enum CodeReviewFileNamespace: Equatable, Sendable {
    case fixed(String)
    /// Local changes "all": "unstaged" for a path with unstaged or untracked
    /// changes, else "staged".
    case localChanges(unstagedPaths: Set<String>)

    public func namespace(for path: String) -> String {
        switch self {
        case let .fixed(namespace): namespace
        case let .localChanges(unstaged): unstaged.contains(path) ? "unstaged" : "staged"
        }
    }
}

/// Files a reviewer's result in a review session: Ship's rounds and review tabs.
public enum CodeReviewFiling {
    /// Resolves the earlier agent findings the result reports fixed (all of
    /// them on a clean result), saves its findings as active comments
    /// authored by the reviewer, and stores the verdict. The user's own
    /// comments are never resolved. `marksReviewed` is Ship's: a tab's
    /// session keeps its status, because `findActive` skips reviewed sessions.
    @discardableResult
    public static func file(
        _ result: CodeReviewResult,
        findingIDs: [String],
        reviewerLabel: String,
        into session: ReviewSessionRecord,
        namespace: CodeReviewFileNamespace,
        earlierSessions: [ReviewSessionRecord],
        marksReviewed: Bool,
        drafts: ReviewDraftCommentStore,
        sessions: ReviewSessionStore,
        now: Date
    ) throws -> ReviewSessionRecord {
        let reviewer = ReviewDraftCommentAuthor.agent(name: reviewerLabel)
        // Earlier findings first, so a clean result can't resolve the ones this round files.
        let fixed = Set(result.resolvedIDs)
        for earlier in earlierSessions {
            for var comment in try drafts.load(sessionID: earlier.target.draftSessionID)
            where comment.isActive && comment.effectiveAuthor.isAgent && (result.isClean || fixed.contains(comment.id)) {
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
                fileID: DiffReviewFileID(namespace: namespace.namespace(for: finding.path), path: finding.path),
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
        if marksReviewed {
            filed = session.markedReviewed(verdict: result.verdict, summary: result.summary, now: now)
        } else {
            filed.verdict = ReviewSessionVerdict(verdict: result.verdict, summary: result.summary, reviewedAt: now)
            filed.updatedAt = now
        }
        try sessions.save(filed)
        return filed
    }
}
