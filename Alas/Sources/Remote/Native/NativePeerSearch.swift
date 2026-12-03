import Foundation
import AlasHostCore
import AlasPlatform

/// The search dialog's environment for a peer worktree: its host ranks the
/// files and runs the content search, so the dialog behaves as it does for
/// a worktree on this Mac, scoped to that one worktree.
enum NativePeerSearch {
    /// A host's answer that never came, standing in for a dialog failure.
    struct Unanswered: Error {}

    static func environment(hosts: NativePeerHosts, serverId: String, worktree: PeerHostWorktree) -> SearchEnvironment {
        let listed = worktree.snapshot.worktree
        let target = SearchWorktree(
            id: listed.id, projectId: listed.projectId, displayName: listed.branch, absolutePath: listed.path
        )
        return SearchEnvironment(
            currentWorktreeId: { target.id },
            allWorktrees: { [target] },
            // The host ranks from its own index, so nothing is listed here.
            entries: { _ in [] },
            statuses: { _ in [:] },
            fileSearch: { _, _ in nil },
            rankFiles: { query, _ in
                guard let matches = await hosts.searchFiles(query, in: worktree, serverId: serverId) else { throw Unanswered() }
                return fileResults(matches, in: target)
            },
            contentSearch: { query, options, _ in
                AsyncThrowingStream { continuation in
                    let task = Task {
                        let answer = await hosts.searchContent(
                            query,
                            options: HostContentSearchOptions(
                                caseSensitive: options.caseSensitive, wholeWord: options.wholeWord, regex: options.regex),
                            in: worktree, serverId: serverId
                        )
                        guard let answer else { return continuation.finish(throwing: Unanswered()) }
                        for hit in contentHits(answer.matches, in: target) { continuation.yield(hit) }
                        continuation.finish(throwing: answer.failure.map(searchError))
                    }
                    continuation.onTermination = { _ in task.cancel() }
                }
            }
        )
    }

    static func fileResults(_ matches: [HostFileMatch], in worktree: SearchWorktree) -> [FileSearchResult] {
        matches.map {
            FileSearchResult(
                worktreeId: worktree.id, projectId: worktree.projectId, relativePath: $0.path,
                ext: (($0.path as NSString).pathExtension).lowercased(),
                statusBadge: $0.status.flatMap(GitStatusBadge.init(rawValue:)), matchIndices: $0.matchIndices, score: $0.score
            )
        }
    }

    static func contentHits(_ matches: [HostContentMatch], in worktree: SearchWorktree) -> [ContentSearchHit] {
        matches.map { match in
            ContentSearchHit(
                worktreeId: worktree.id, projectId: worktree.projectId, relativePath: match.path,
                line: match.line, column: match.column, revealColumn: match.revealColumn, snippet: match.snippet,
                matchCharRange: match.matchStart.flatMap { start in match.matchEnd.map { start ..< max(start, $0) } }
            )
        }
    }

    /// The error the dialog shows its banner for, as a local search would raise it.
    static func searchError(_ failure: HostContentSearchFailure) -> Error {
        switch failure {
        case .searchToolMissing: ContentSearcher.SearchError.rgNotFound
        case .invalidPattern: ContentSearcher.SearchError.regexInvalid
        case .failed: ContentSearcher.SearchError.rgFailed(exitCode: 2)
        }
    }
}
