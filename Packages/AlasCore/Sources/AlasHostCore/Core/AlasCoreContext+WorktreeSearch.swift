import Foundation
import AlasModel
import AlasPlatform

/// What a peer's search dialog asks of a listed worktree: the same index,
/// ranking and content search the local dialog runs, on the host.
extension AlasCoreContext {
    /// Shared across requests, as the app's own dialog shares its caches,
    /// so typing a query does not walk the worktree on every keystroke.
    private enum SearchServices {
        static let fileIndex = FileIndex()
        static let statuses = GitStatusCache()
        static let ranker = FileSearchRanker()
        static let content = ContentSearcher()
    }

    /// The dialog's caps: 50 files, and 200 content hits in at most 50 files.
    static let searchMaxContentHits = 200
    static let searchMaxContentFiles = 50

    private func searchWorktree(_ worktree: Worktree) -> SearchWorktree {
        let project = projects.projects.first { $0.id == worktree.projectId }
        return SearchWorktree(
            id: worktree.id,
            projectId: worktree.projectId,
            displayName: worktree.branch,
            absolutePath: worktree.path,
            executionLocation: project?.host.map(ExecutionLocation.ssh),
            isFolder: project?.isFolder == true
        )
    }

    func searchFiles(_ query: String, in worktree: Worktree) async throws -> [HostFileMatch] {
        let target = searchWorktree(worktree)
        async let statuses = target.isFolder ? [:] : (try? await SearchServices.statuses.statuses(for: target)) ?? [:]
        let entries = try await SearchServices.fileIndex.entries(for: target)
        let rows = try await SearchServices.ranker.rank(query: query, sources: [FileSearchRankingSource(
            worktreeId: target.id, projectId: target.projectId,
            entries: entries, backendResults: nil, statuses: await statuses
        )])
        return rows.map {
            HostFileMatch(path: $0.relativePath, matchIndices: $0.matchIndices, status: $0.statusBadge?.rawValue, score: $0.score)
        }
    }

    /// The hits found up to the dialog's caps. A failure keeps the hits
    /// found before it, as the dialog shows them with its banner.
    func searchContent(
        _ query: String, options: HostContentSearchOptions, in worktree: Worktree
    ) async -> (matches: [HostContentMatch], failure: HostContentSearchFailure?) {
        guard !query.isEmpty else { return ([], nil) }
        let stream = SearchServices.content.search(
            query: query,
            options: SearchContentOptions(caseSensitive: options.caseSensitive, wholeWord: options.wholeWord, regex: options.regex),
            worktrees: [searchWorktree(worktree)]
        )
        var matches: [HostContentMatch] = []
        var files: Set<String> = []
        var consumed = 0
        do {
            for try await hit in stream {
                // A hit in a new file past the file cap is dropped but still
                // counts toward the hit cap, as the dialog counts it.
                if files.contains(hit.relativePath) || files.count < Self.searchMaxContentFiles {
                    files.insert(hit.relativePath)
                    matches.append(HostContentMatch(
                        path: hit.relativePath, line: hit.line, column: hit.column, revealColumn: hit.revealColumn,
                        snippet: hit.snippet, matchStart: hit.matchCharRange?.lowerBound, matchEnd: hit.matchCharRange?.upperBound
                    ))
                }
                consumed += 1
                if consumed >= Self.searchMaxContentHits { break }
            }
            return (matches, nil)
        } catch ContentSearcher.SearchError.rgNotFound {
            return (matches, .searchToolMissing)
        } catch ContentSearcher.SearchError.regexInvalid {
            return (matches, .invalidPattern)
        } catch {
            return (matches, .failed)
        }
    }
}
