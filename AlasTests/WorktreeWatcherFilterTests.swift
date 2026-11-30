import Testing
import Foundation
@testable import Alas

struct WorktreeWatcherFilterTests {
    @Test func dropsBatchOfOnlyGitLocks() {
        let paths = [
            "/repo/.git/index.lock",
            "/repo/.git/HEAD.lock",
            "/repo/.git/worktrees/feat/HEAD.lock",
        ]
        #expect(WorktreeWatcher.shouldRefresh(forEventPaths: paths) == false)
    }

    @Test func acceptsBatchWithAnyNonLockPath() {
        let paths = [
            "/repo/.git/index.lock",
            "/repo/src/main.swift",
        ]
        #expect(WorktreeWatcher.shouldRefresh(forEventPaths: paths) == true)
    }

    @Test func acceptsProjectLockfilesOutsideGitDir() {
        // Cargo.lock / package-lock.json are real changes, not git lockfiles.
        #expect(WorktreeWatcher.shouldRefresh(forEventPaths: ["/repo/Cargo.lock"]) == true)
    }

    @Test(arguments: [
        ("/Users/me/notes.md", true),
        ("/Users/me/code/app/main.swift", true),
        ("/Users/me/Library/Caches/x.db", false),
        ("/Users/me/.claude/history.jsonl", false),
        ("/Users/me/.zshrc", false),
    ])
    func homeWatchIgnoresLibraryAndDotFolders(path: String, refreshes: Bool) {
        let ignored = RightPaneState.homeWatchIgnoredPrefixes(home: "/Users/me")
        let relevant = WorktreeWatcher.paths([path], outside: ignored)
        #expect(WorktreeWatcher.shouldRefresh(forEventPaths: relevant) == refreshes)
    }
}
