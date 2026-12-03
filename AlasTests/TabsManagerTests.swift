import AlasCore
import Testing
import Foundation
@testable import Alas

@MainActor
struct TabsManagerTests {
    @Test func createdReviewKeepsDraftTabWhenCommentsRemain() throws {
        let worktreeId = "created-review-with-comments"
        let commentsURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: commentsURL) }
        let comments = ReviewDraftCommentStore(url: commentsURL)
        let sessionID = ReviewDraftSessionID.draftReviewRequest(
            worktreeID: worktreeId, repositoryPath: URL(fileURLWithPath: "/tmp/review-comments"),
            base: "main", head: "feature"
        )
        try comments.save(ReviewDraftComment(
            id: "comment-1", sessionID: sessionID,
            fileID: DiffReviewFileID(namespace: "draft", path: "File.swift"),
            path: "File.swift", anchor: .file, bodyMarkdown: "Keep this note",
            state: .active, createdAt: .now, updatedAt: .now
        ))
        let manager = TabsManager(store: TestPersistenceStore(), draftCommentStore: comments)
        let remote = CodeHostRemote(kind: .github, host: "github.com", owner: "owner", repository: "repo", remoteName: "origin", webURL: URL(string: "https://github.com/owner/repo")!)
        let local = ReviewLoopLocalState(branchName: "feature", headSHA: "abc", baseBranch: "main", hasWorkingTreeChanges: false, hasStagedChanges: false, aheadCommitCount: 0, hasUpstream: true, needsPush: false)
        let missing = ReviewLoopSnapshot(local: local, remote: remote, reviewRequest: nil, providerAvailable: true, providerAuthenticated: true, providerCapabilities: .githubCLI, errorMessage: nil)
        let advanced = ReviewLoopLocalState(branchName: "feature", headSHA: "def", baseBranch: "main", hasWorkingTreeChanges: false, hasStagedChanges: false, aheadCommitCount: 1, hasUpstream: true, needsPush: true)
        let found = ReviewLoopSnapshot(local: advanced, remote: remote, reviewRequest: .placeholder(remote: remote, number: 42), providerAvailable: true, providerAuthenticated: true, providerCapabilities: .githubCLI, errorMessage: nil)
        let draft = manager.openOrFocusDraftReviewRequest(worktreeId: worktreeId, snapshot: missing)
        _ = manager.updateDraftReviewRequest(worktreeId: worktreeId, tabId: draft.id) {
            $0.createdURL = found.reviewRequest?.url
        }

        let review = try #require(manager.transitionPendingCreatedReview(worktreeId: worktreeId, snapshot: found))

        #expect(manager.activeTabId(forWorktree: worktreeId) == review.id)
        #expect(manager.tabs(forWorktree: worktreeId).map(\.id) == [draft.id, review.id])
        #expect(manager.transitionPendingCreatedReview(worktreeId: worktreeId, snapshot: found) == nil)
        #expect(try comments.load(sessionID: sessionID).map(\.bodyMarkdown) == ["Keep this note"])
        guard case .draftReviewRequest(let retained) = manager.tabs(forWorktree: worktreeId)[0] else {
            Issue.record("Expected retained draft review tab")
            return
        }
        #expect(retained.headSHA == "def")
        #expect(retained.matchesTarget(found))
    }

    @Test func offBranchDiscoveryKeepsCommentDraftAtItsCapturedHead() throws {
        let worktreeId = "created-review-off-branch-comments"
        let commentsURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: commentsURL) }
        let comments = ReviewDraftCommentStore(url: commentsURL)
        let sessionID = ReviewDraftSessionID.draftReviewRequest(
            worktreeID: worktreeId, repositoryPath: URL(fileURLWithPath: "/tmp/review-comments"),
            base: "main", head: "feature-a"
        )
        try comments.save(ReviewDraftComment(
            id: "comment-a", sessionID: sessionID,
            fileID: DiffReviewFileID(namespace: "draft", path: "File.swift"),
            path: "File.swift", anchor: .file, bodyMarkdown: "Keep A",
            state: .active, createdAt: .now, updatedAt: .now
        ))
        let manager = TabsManager(store: TestPersistenceStore(), draftCommentStore: comments)
        let remote = CodeHostRemote(kind: .github, host: "github.com", owner: "owner", repository: "repo", remoteName: "origin", webURL: URL(string: "https://github.com/owner/repo")!)
        let localA = ReviewLoopLocalState(branchName: "feature-a", headSHA: "aaa", baseBranch: "main", hasWorkingTreeChanges: false, hasStagedChanges: false, aheadCommitCount: 0, hasUpstream: true, needsPush: false)
        let localB = ReviewLoopLocalState(branchName: "feature-b", headSHA: "bbb", baseBranch: "main", hasWorkingTreeChanges: false, hasStagedChanges: false, aheadCommitCount: 0, hasUpstream: true, needsPush: false)
        let source = ReviewLoopSnapshot(local: localA, remote: remote, reviewRequest: nil, providerAvailable: true, providerAuthenticated: true, providerCapabilities: .githubCLI, errorMessage: nil)
        let foundOffBranch = ReviewLoopSnapshot(local: localB, remote: remote, reviewRequest: .placeholder(remote: remote, number: 42), providerAvailable: true, providerAuthenticated: true, providerCapabilities: .githubCLI, errorMessage: nil)
        let draft = manager.openOrFocusDraftReviewRequest(worktreeId: worktreeId, snapshot: source)
        _ = manager.updateDraftReviewRequest(worktreeId: worktreeId, tabId: draft.id) {
            $0.createdURL = foundOffBranch.reviewRequest?.url
        }

        _ = try #require(manager.transitionPendingCreatedReview(worktreeId: worktreeId, snapshot: foundOffBranch))

        guard case .draftReviewRequest(let retained) = manager.tabs(forWorktree: worktreeId)[0] else {
            Issue.record("Expected retained draft review tab")
            return
        }
        #expect(retained.headSHA == "aaa")
        #expect(retained.matchesTarget(source))
        #expect(try comments.load(sessionID: sessionID).count == 1)
    }

    @Test func createdReviewReplacesCommentFreeDraftBesideAnotherCommentedDraft() throws {
        let worktreeId = "created-review-two-drafts"
        let commentsURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: commentsURL) }
        let comments = ReviewDraftCommentStore(url: commentsURL)
        let commentedSession = ReviewDraftSessionID.draftReviewRequest(
            worktreeID: worktreeId, repositoryPath: URL(fileURLWithPath: "/tmp/review-comments"),
            base: "main", head: "feature-a"
        )
        try comments.save(ReviewDraftComment(
            id: "comment-a", sessionID: commentedSession,
            fileID: DiffReviewFileID(namespace: "draft", path: "File.swift"),
            path: "File.swift", anchor: .file, bodyMarkdown: "Keep A",
            state: .active, createdAt: .now, updatedAt: .now
        ))
        let manager = TabsManager(store: TestPersistenceStore(), draftCommentStore: comments)
        let remote = CodeHostRemote(kind: .github, host: "github.com", owner: "owner", repository: "repo", remoteName: "origin", webURL: URL(string: "https://github.com/owner/repo")!)
        let localA = ReviewLoopLocalState(branchName: "feature-a", headSHA: "aaa", baseBranch: "main", hasWorkingTreeChanges: false, hasStagedChanges: false, aheadCommitCount: 0, hasUpstream: true, needsPush: false)
        let localB = ReviewLoopLocalState(branchName: "feature-b", headSHA: "bbb", baseBranch: "main", hasWorkingTreeChanges: false, hasStagedChanges: false, aheadCommitCount: 0, hasUpstream: true, needsPush: false)
        let snapshotA = ReviewLoopSnapshot(local: localA, remote: remote, reviewRequest: nil, providerAvailable: true, providerAuthenticated: true, providerCapabilities: .githubCLI, errorMessage: nil)
        let snapshotB = ReviewLoopSnapshot(local: localB, remote: remote, reviewRequest: nil, providerAvailable: true, providerAuthenticated: true, providerCapabilities: .githubCLI, errorMessage: nil)
        let foundB = ReviewLoopSnapshot(local: localB, remote: remote, reviewRequest: .placeholder(remote: remote, number: 43), providerAvailable: true, providerAuthenticated: true, providerCapabilities: .githubCLI, errorMessage: nil)
        let draftA = manager.openOrFocusDraftReviewRequest(worktreeId: worktreeId, snapshot: snapshotA)
        let draftB = manager.openOrFocusDraftReviewRequest(worktreeId: worktreeId, snapshot: snapshotB)
        _ = manager.updateDraftReviewRequest(worktreeId: worktreeId, tabId: draftB.id) {
            $0.createdURL = foundB.reviewRequest?.url
        }

        let review = try #require(manager.transitionPendingCreatedReview(worktreeId: worktreeId, snapshot: foundB))

        #expect(manager.tabs(forWorktree: worktreeId).map(\.id) == [draftA.id, review.id])
        #expect(!manager.tabs(forWorktree: worktreeId).contains(draftB))
        #expect(try comments.load(sessionID: commentedSession).map(\.bodyMarkdown) == ["Keep A"])
    }

    @Test func createdReviewReplacesItsDraftAfterLaterRefreshWithoutStealingAnotherTab() throws {
        let manager = TabsManager(store: TestPersistenceStore())
        let worktreeId = "created-review"
        let remote = CodeHostRemote(kind: .github, host: "github.com", owner: "owner", repository: "repo", remoteName: "origin", webURL: URL(string: "https://github.com/owner/repo")!)
        let local = ReviewLoopLocalState(branchName: "feature", headSHA: "abc", baseBranch: "main", hasWorkingTreeChanges: false, hasStagedChanges: false, aheadCommitCount: 0, hasUpstream: true, upstreamAheadCommitCount: 0, needsPush: false)
        let missing = ReviewLoopSnapshot(local: local, remote: remote, reviewRequest: nil, providerAvailable: true, providerAuthenticated: true, providerCapabilities: .githubCLI, errorMessage: nil)
        let found = ReviewLoopSnapshot(local: local, remote: remote, reviewRequest: .placeholder(remote: remote, number: 42), providerAvailable: true, providerAuthenticated: true, providerCapabilities: .githubCLI, errorMessage: nil)
        let draft = manager.openOrFocusDraftReviewRequest(worktreeId: worktreeId, snapshot: missing)
        _ = manager.updateDraftReviewRequest(worktreeId: worktreeId, tabId: draft.id) {
            $0.createdURL = found.reviewRequest?.url
        }
        let other = manager.openOrFocusReviewChanges(worktreeId: worktreeId)
        let changedLocal = ReviewLoopLocalState(branchName: "renamed-feature", headSHA: "def", baseBranch: "release", hasWorkingTreeChanges: false, hasStagedChanges: false, aheadCommitCount: 0, hasUpstream: true, upstreamBranchName: "new-upstream", needsPush: false)
        let changed = ReviewLoopSnapshot(local: changedLocal, remote: remote, reviewRequest: nil, providerAvailable: true, providerAuthenticated: true, providerCapabilities: .githubCLI, errorMessage: nil)
        let lookup = try #require(manager.pendingCreatedReviewLookups(worktreeId: worktreeId, snapshot: changed).first)
        #expect(lookup.branch == "feature")
        #expect(lookup.baseBranch == "main")
        #expect(lookup.createdURL == found.reviewRequest?.url)

        #expect(manager.transitionPendingCreatedReview(worktreeId: worktreeId, snapshot: missing) == nil)
        let review = try #require(manager.transitionPendingCreatedReview(worktreeId: worktreeId, snapshot: found))

        #expect(manager.activeTabId(forWorktree: worktreeId) == other.id)
        #expect(manager.tabs(forWorktree: worktreeId).contains(review))
        #expect(!manager.tabs(forWorktree: worktreeId).contains(draft))
        guard case .reviewPR(let state) = review else {
            Issue.record("Expected review tab")
            return
        }
        #expect(state.number == 42)
    }

    @Test func delayedDraftDiscoveryUsesCreationRemoteAfterRemoteChanges() throws {
        let manager = TabsManager(store: TestPersistenceStore())
        let worktreeId = "created-review-remote-switch"
        let upstream = CodeHostRemote(kind: .github, host: "github.com", owner: "upstream", repository: "repo", remoteName: "upstream", webURL: URL(string: "https://github.com/upstream/repo")!)
        let origin = CodeHostRemote(kind: .github, host: "github.com", owner: "fork", repository: "repo", remoteName: "origin", webURL: URL(string: "https://github.com/fork/repo")!)
        let local = ReviewLoopLocalState(branchName: "feature", headSHA: "abc", baseBranch: "main", hasWorkingTreeChanges: false, hasStagedChanges: false, aheadCommitCount: 0, hasUpstream: true, needsPush: false)
        let source = ReviewLoopSnapshot(local: local, remote: upstream, reviewRequest: nil, providerAvailable: true, providerAuthenticated: true, providerCapabilities: .githubCLI, errorMessage: nil)
        let changed = ReviewLoopSnapshot(local: local, remote: origin, reviewRequest: nil, providerAvailable: true, providerAuthenticated: true, providerCapabilities: .githubCLI, errorMessage: nil)
        let createdURL = URL(string: "https://github.com/upstream/repo/pull/42")!
        let draft = manager.openOrFocusDraftReviewRequest(worktreeId: worktreeId, snapshot: source)
        _ = manager.updateDraftReviewRequest(worktreeId: worktreeId, tabId: draft.id) {
            $0.createdURL = createdURL
        }

        let lookup = try #require(manager.pendingCreatedReviewLookups(worktreeId: worktreeId, snapshot: changed).first)
        #expect(lookup.remote == upstream)
        #expect(lookup.createdURL == createdURL)

        let discovered = ReviewLoopSnapshot(
            local: local, remote: upstream,
            reviewRequest: .placeholder(remote: upstream, number: 42),
            providerAvailable: true, providerAuthenticated: true,
            providerCapabilities: .githubCLI, errorMessage: nil
        )
        let review = try #require(manager.transitionPendingCreatedReview(worktreeId: worktreeId, snapshot: discovered))
        guard case .reviewPR(let reviewState) = review else {
            Issue.record("Expected review tab")
            return
        }
        #expect(reviewState.lookupRemote(activeRemote: origin) == upstream)
    }

    @Test func restoredLegacyInspectRecoversRequestRemoteAfterRepositorySwitch() throws {
        let upstream = CodeHostRemote(
            kind: .github, host: "github.com", owner: "upstream", repository: "repo",
            remoteName: "upstream", webURL: URL(string: "https://github.com/upstream/repo")!
        )
        let origin = CodeHostRemote(
            kind: .github, host: "github.com", owner: "fork", repository: "repo",
            remoteName: "origin", webURL: URL(string: "https://github.com/fork/repo")!
        )
        let local = ReviewLoopLocalState(
            branchName: "feature", headSHA: "abc", baseBranch: "main",
            hasWorkingTreeChanges: false, hasStagedChanges: false,
            aheadCommitCount: 0, hasUpstream: true, needsPush: false
        )
        let snapshot = ReviewLoopSnapshot(
            local: local, remote: upstream, reviewRequest: .placeholder(remote: upstream, number: 42),
            providerAvailable: true, providerAuthenticated: true,
            providerCapabilities: .githubCLI, errorMessage: nil
        )
        let currentState = ReviewPRTabState(worktreeId: "wt", snapshot: snapshot)
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(currentState)) as? [String: Any])
        json.removeValue(forKey: "requestRemote")
        let restored = try JSONDecoder().decode(ReviewPRTabState.self, from: JSONSerialization.data(withJSONObject: json))

        #expect(restored.lookupRemote(activeRemote: origin, knownRemotes: [origin, upstream]) == upstream)
    }

    @Test(arguments: [CodeHostKind.github, .gitlab])
    func legacyPendingDraftRecoversCreationRemoteFromSavedURL(provider: CodeHostKind) throws {
        let manager = TabsManager(store: TestPersistenceStore())
        let worktreeId = "legacy-created-review-\(provider.rawValue)"
        let host = provider == .github ? "github.com" : "gitlab.example.com"
        let owner = provider == .github ? "upstream" : "group/subgroup"
        let upstream = CodeHostRemote(
            kind: provider, host: host, owner: owner, repository: "repo",
            remoteName: "upstream", webURL: URL(string: "https://\(host)/\(owner)/repo")!
        )
        let fork = CodeHostRemote(
            kind: provider, host: host, owner: "fork", repository: "repo",
            remoteName: "origin", webURL: URL(string: "https://\(host)/fork/repo")!
        )
        let local = ReviewLoopLocalState(branchName: "feature", headSHA: "abc", baseBranch: "main", hasWorkingTreeChanges: false, hasStagedChanges: false, aheadCommitCount: 0, hasUpstream: true, needsPush: false)
        let source = ReviewLoopSnapshot(local: local, remote: upstream, reviewRequest: nil, providerAvailable: true, providerAuthenticated: true, providerCapabilities: provider == .github ? .githubCLI : .gitlabCLI, errorMessage: nil)
        let changed = ReviewLoopSnapshot(local: local, remote: fork, reviewRequest: nil, providerAvailable: true, providerAuthenticated: true, providerCapabilities: provider == .github ? .githubCLI : .gitlabCLI, errorMessage: nil)
        let draft = manager.openOrFocusDraftReviewRequest(worktreeId: worktreeId, snapshot: source)
        _ = manager.updateDraftReviewRequest(worktreeId: worktreeId, tabId: draft.id) {
            $0.creationRemote = nil
            $0.createdURL = upstream.reviewRequestURL(number: 42)
        }

        let lookup = try #require(manager.pendingCreatedReviewLookups(worktreeId: worktreeId, snapshot: changed).first)
        #expect(lookup.remote.repositorySlug == upstream.repositorySlug)
        #expect(lookup.remote.webURL == upstream.webURL)
    }

    @Test func directMatchStillLeavesOtherCreatedReviewsForLookup() throws {
        let manager = TabsManager(store: TestPersistenceStore())
        let worktreeId = "multiple-created-reviews"
        let remote = CodeHostRemote(kind: .github, host: "github.com", owner: "owner", repository: "repo", remoteName: "origin", webURL: URL(string: "https://github.com/owner/repo")!)
        let localA = ReviewLoopLocalState(branchName: "feature-a", headSHA: "aaa", baseBranch: "main", hasWorkingTreeChanges: false, hasStagedChanges: false, aheadCommitCount: 0, hasUpstream: true, needsPush: false)
        let localB = ReviewLoopLocalState(branchName: "feature-b", headSHA: "bbb", baseBranch: "main", hasWorkingTreeChanges: false, hasStagedChanges: false, aheadCommitCount: 0, hasUpstream: true, needsPush: false)
        let sourceA = ReviewLoopSnapshot(local: localA, remote: remote, reviewRequest: nil, providerAvailable: true, providerAuthenticated: true, providerCapabilities: .githubCLI, errorMessage: nil)
        let sourceB = ReviewLoopSnapshot(local: localB, remote: remote, reviewRequest: nil, providerAvailable: true, providerAuthenticated: true, providerCapabilities: .githubCLI, errorMessage: nil)
        let draftA = manager.openOrFocusDraftReviewRequest(worktreeId: worktreeId, snapshot: sourceA)
        let draftB = manager.openOrFocusDraftReviewRequest(worktreeId: worktreeId, snapshot: sourceB)
        _ = manager.updateDraftReviewRequest(worktreeId: worktreeId, tabId: draftA.id) {
            $0.createdURL = remote.reviewRequestURL(number: 41)
        }
        _ = manager.updateDraftReviewRequest(worktreeId: worktreeId, tabId: draftB.id) {
            $0.createdURL = remote.reviewRequestURL(number: 42)
        }
        let foundA = ReviewLoopSnapshot(local: localA, remote: remote, reviewRequest: .placeholder(remote: remote, number: 41), providerAvailable: true, providerAuthenticated: true, providerCapabilities: .githubCLI, errorMessage: nil)

        let lookups = manager.resolveCreatedReviewsOnRefresh(worktreeId: worktreeId, snapshot: foundA)

        #expect(lookups.map(\.createdURL) == [remote.reviewRequestURL(number: 42)])
        #expect(manager.tabs(forWorktree: worktreeId).contains { tab in
            if case .reviewPR(let review) = tab { return review.number == 41 }
            return false
        })
    }

    @Test func createdReviewReplacesCompletedCommitEditorAfterLaterRefresh() async throws {
        let manager = TabsManager(store: TestPersistenceStore())
        let worktreeId = "published-review"
        let remote = CodeHostRemote(kind: .gitlab, host: "gitlab.com", owner: "owner", repository: "repo", remoteName: "origin", webURL: URL(string: "https://gitlab.com/owner/repo")!)
        let local = ReviewLoopLocalState(branchName: "feature", headSHA: "abc", baseBranch: "main", hasWorkingTreeChanges: false, hasStagedChanges: false, aheadCommitCount: 0, hasUpstream: true, upstreamAheadCommitCount: 0, needsPush: false)
        let advanced = ReviewLoopLocalState(branchName: "renamed-feature", headSHA: "def", baseBranch: "release", hasWorkingTreeChanges: false, hasStagedChanges: false, aheadCommitCount: 1, hasUpstream: true, upstreamBranchName: "feature", upstreamAheadCommitCount: 0, needsPush: true)
        let missing = ReviewLoopSnapshot(local: local, remote: remote, reviewRequest: nil, providerAvailable: true, providerAuthenticated: true, providerCapabilities: .gitlabCLI, errorMessage: nil)
        let found = ReviewLoopSnapshot(local: advanced, remote: remote, reviewRequest: .placeholder(remote: remote, number: 7), providerAvailable: true, providerAuthenticated: true, providerCapabilities: .gitlabCLI, errorMessage: nil)
        let draft = manager.openOrFocusDraftCommit(worktreeId: worktreeId)
        let target = CommitPublishReviewTarget(provider: .gitlab, host: "gitlab.com", owner: "owner", repository: "repo", repositorySlug: "owner/repo", remoteName: "origin", webURL: remote.webURL, branch: "feature", upstreamBranch: nil, headOwner: nil, baseBranch: "main", reviewRequestExisted: false, createAsDraft: false)
        let operations = CommitPublishOperations(
            createCommit: { _, _, _ in .init(commitSHA: "abc", comparisonBase: "main", editorTitle: "abc Subject") },
            currentHeadSHA: { "abc" }, remoteBranchContainsCommit: { _, _ in false }, push: { _, _ in },
            currentReviewRequestExists: { _ in false }, currentReviewRequestURL: { _ in nil }, createReviewRequest: { _, _, _ in found.reviewRequest!.url },
            syncGG: { _ in }, refreshAfterCompletion: {}
        )
        let task = try #require(manager.runCommitPublish(worktreeId: worktreeId, tabId: draft.id,
            subject: "Subject", body: "", amend: false, operations: operations,
            prepareDestination: { .review(target) }))
        await task.value
        let editor = try #require(manager.commitEditorTab(worktreeId: worktreeId, currentSha: "abc"))
        let lookup = try #require(manager.pendingCreatedReviewLookups(worktreeId: worktreeId, snapshot: found).first)
        #expect(lookup.branch == "feature")
        #expect(lookup.baseBranch == "main")
        #expect(lookup.createdURL == found.reviewRequest?.url)

        #expect(manager.transitionPendingCreatedReview(worktreeId: worktreeId, snapshot: missing) == nil)
        let unrelated = ReviewLoopSnapshot(local: advanced, remote: remote, reviewRequest: .placeholder(remote: remote, number: 8), providerAvailable: true, providerAuthenticated: true, providerCapabilities: .gitlabCLI, errorMessage: nil)
        #expect(manager.transitionPendingCreatedReview(worktreeId: worktreeId, snapshot: unrelated) == nil)
        let review = try #require(manager.transitionPendingCreatedReview(worktreeId: worktreeId, snapshot: found))

        #expect(manager.activeTabId(forWorktree: worktreeId) == review.id)
        #expect(manager.tabs(forWorktree: worktreeId) == [review])
        guard case .reviewPR(let state) = review else {
            Issue.record("Expected review tab")
            return
        }
        #expect(state.number == 7)
        #expect(state.provider == .gitlab)
    }

    @Test func tabsFileSkipsRemovedMissionCaseWithoutDroppingSupportedTabs() throws {
        let terminal = Tab.terminal(.init(id: "terminal-1", title: "Terminal", sessionId: "session-1"))
        let encodedTerminal = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(terminal)) as? [String: Any]
        )
        let data = try JSONSerialization.data(withJSONObject: [
            "version": 1,
            "tabs": [
                encodedTerminal,
                ["mission": ["_0": [
                    "id": "mission:legacy",
                    "missionID": ["rawValue": "legacy"],
                    "title": "Legacy Mission",
                ]]],
            ],
            "activeTabId": terminal.id,
        ])

        let decoded = try JSONDecoder().decode(TabsFile.self, from: data)

        #expect(decoded.tabs == [terminal])
        #expect(decoded.activeTabId == terminal.id)
    }

    @Test func restoreInsertsAtAnchoredPositionAndActivates() {
        let worktreeID = "tabs-manager-restore-position"
        let manager = TabsManager(store: TestPersistenceStore())
        let first = manager.appendTerminal(worktreeId: worktreeID, title: "a", sessionId: "a")
        let restored = Tab.terminal(.init(id: "b", title: "b", sessionId: "b"))
        let third = manager.appendTerminal(worktreeId: worktreeID, title: "c", sessionId: "c")

        let id = manager.restore(
            tab: restored,
            worktreeID: worktreeID,
            placement: .init(previousID: first.id, nextID: third.id, ordinal: 1)
        )

        #expect(id == restored.id)
        #expect(manager.tabs(forWorktree: worktreeID).map(\.id) == [first.id, restored.id, third.id])
        #expect(manager.activeTabId(forWorktree: worktreeID) == restored.id)
    }

    @Test func restoreFocusesExistingStableIDWithoutChangingOrder() {
        let worktreeID = "tabs-manager-restore-existing"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeID)) }
        let manager = TabsManager()
        let first = manager.appendTerminal(worktreeId: worktreeID, title: "a", sessionId: "a")
        let existing = manager.appendTerminal(worktreeId: worktreeID, title: "b", sessionId: "b")
        let originalIDs = manager.tabs(forWorktree: worktreeID).map(\.id)

        let id = manager.restore(
            tab: existing,
            worktreeID: worktreeID,
            placement: .init(previousID: nil, nextID: first.id, ordinal: 0)
        )

        #expect(id == existing.id)
        #expect(manager.tabs(forWorktree: worktreeID).map(\.id) == originalIDs)
        #expect(manager.activeTabId(forWorktree: worktreeID) == existing.id)

        let reloaded = TabsManager()
        reloaded.loadAll(worktreeIds: [worktreeID])
        #expect(reloaded.tabs(forWorktree: worktreeID).map(\.id) == originalIDs)
        #expect(reloaded.activeTabId(forWorktree: worktreeID) == existing.id)
    }

    /// A console that does not take focus leaves an active tab alone, but
    /// becomes active in a worktree with none, so the center is not empty.
    @Test(arguments: [false, true])
    func nonActivatingTerminalBecomesActiveOnlyWithoutAnActiveTab(hasActiveTab: Bool) {
        let worktreeID = "tabs-manager-non-activating"
        let manager = TabsManager(store: TestPersistenceStore())
        let existing = hasActiveTab ? manager.appendTerminal(worktreeId: worktreeID, title: "a", sessionId: "a") : nil
        let console = manager.appendTerminal(worktreeId: worktreeID, title: "run", sessionId: "run", activates: false)
        #expect(manager.activeTabId(forWorktree: worktreeID) == (existing ?? console).id)
    }

    @Test func artifactTabRoundTripsWithItsOwnerScopedIdentity() throws {
        let tab = Tab.artifact(ArtifactTabState(ownerKey: "owner-a", path: "reports/q3.md", title: "Q3", version: 2))
        let decoded = try JSONDecoder().decode(Tab.self, from: JSONEncoder().encode(tab))
        #expect(decoded == tab)
        #expect(decoded.id == "artifact:owner-a:reports/q3.md")
        #expect(decoded.title == "Q3")
        #expect(decoded.isRestorable)
    }

    @Test func openingAnArtifactAgainFocusesItsTabAtTheRequestedVersion() {
        let owner = SessionOwnerID.worktree("tabs-manager-artifact")
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: owner.storageKey)) }
        let mgr = TabsManager()
        let key = owner.storageKey
        mgr.openOrFocusArtifact(owner: owner, state: ArtifactTabState(ownerKey: key, path: "a.html", title: "A", version: 1))
        mgr.openOrFocusArtifact(owner: owner, state: ArtifactTabState(ownerKey: key, path: "b.html", title: "B", version: 1))
        let reopened = mgr.openOrFocusArtifact(
            owner: owner, state: ArtifactTabState(ownerKey: key, path: "a.html", title: "A", version: 3))
        let tabs = mgr.tabs(forWorktree: key)
        #expect(tabs.count == 2)
        #expect(mgr.activeTabId(forWorktree: key) == reopened.id)
        guard case .artifact(let state) = tabs.first(where: { $0.id == reopened.id }) else {
            Issue.record("No artifact tab for a.html")
            return
        }
        #expect(state.path == "a.html")
        #expect(state.version == 3)
        #expect(!state.showsWorkingCopy)

        mgr.openOrFocusArtifact(
            owner: owner, state: ArtifactTabState(ownerKey: key, path: "a.html", title: "A", version: nil, showsWorkingCopy: true))
        guard case .artifact(let workingCopy) = mgr.tabs(forWorktree: key).first(where: { $0.id == reopened.id }) else {
            Issue.record("No artifact tab for a.html")
            return
        }
        #expect(workingCopy.showsWorkingCopy)
        #expect(workingCopy.version == nil)
    }

    @Test func anArtifactTabSavedBeforeWorkingCopiesStillDecodes() throws {
        let json = #"{"id":"artifact:wt:a.html","ownerKey":"wt","path":"a.html","title":"A","version":2}"#
        let state = try JSONDecoder().decode(ArtifactTabState.self, from: Data(json.utf8))
        #expect(!state.showsWorkingCopy)
        #expect(state.version == 2)
        #expect(state.path == "a.html")
    }

    @Test func aKeptArtifactTabHasItsOwnIdentity() throws {
        let json = #"{"id":"artifact:wt:a.html","ownerKey":"wt","path":"a.html","title":"A","version":2}"#
        let saved = try JSONDecoder().decode(ArtifactTabState.self, from: Data(json.utf8))
        #expect(saved.keptScope == nil)
        #expect(saved.id == "artifact:wt:a.html")

        let live = ArtifactTabState(ownerKey: "wt", path: "a.html", title: "A", version: nil)
        let kept = ArtifactTabState(ownerKey: "wt", path: "a.html", title: "A", version: nil, keptScope: "project-p")
        #expect(live.id == saved.id)
        #expect(kept.id != live.id)
        let decoded = try JSONDecoder().decode(Tab.self, from: JSONEncoder().encode(Tab.artifact(kept)))
        #expect(decoded == .artifact(kept))
    }

    @Test func newTerminalAppendsAndActivates() {
        let worktreeId = "tabs-manager-new-terminal"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: worktreeId, title: "main", sessionId: "s")
        #expect(mgr.tabs(forWorktree: worktreeId).count == 1)
        #expect(mgr.activeTabId(forWorktree: worktreeId) == tab.id)
    }

    @Test func hiddenTerminalStaysInactiveUntilActivated() {
        let mgr = TabsManager(store: TestPersistenceStore())
        let visible = mgr.appendTerminal(worktreeId: "wt", title: "zsh", sessionId: "s1")
        let hidden = mgr.appendTerminal(
            worktreeId: "wt", title: "dev", sessionId: "s2", runScriptKey: "repo:dev.sh", isHidden: true
        )
        #expect(hidden.isHiddenRunTab)
        #expect(mgr.activeTabId(forWorktree: "wt") == visible.id)

        mgr.activate(worktreeId: "wt", tabId: hidden.id)

        #expect(mgr.activeTabId(forWorktree: "wt") == hidden.id)
        #expect(mgr.tabs(forWorktree: "wt").first { $0.id == hidden.id }?.isHiddenRunTab == false)
    }

    @Test func peerOpenedTerminalIsVisibleWithoutSelectingItInAnEmptyWorktree() {
        let mgr = TabsManager(store: TestPersistenceStore())
        let tab = mgr.appendTerminal(
            worktreeId: "wt", title: "Console", sessionId: "peer",
            activates: false, activatesWhenEmpty: false
        )
        #expect(mgr.tabs(forWorktree: "wt").filter { !$0.isHiddenRunTab }.map(\.id) == [tab.id])
        #expect(mgr.activeTabId(forWorktree: "wt") == nil)
    }

    @Test func closingTheActiveTabNeverSelectsAHiddenTab() {
        let mgr = TabsManager(store: TestPersistenceStore())
        let left = mgr.appendTerminal(worktreeId: "wt", title: "a", sessionId: "a")
        _ = mgr.appendTerminal(worktreeId: "wt", title: "dev", sessionId: "dev", runScriptKey: "repo:dev.sh", isHidden: true)
        let closing = mgr.appendTerminal(worktreeId: "wt", title: "b", sessionId: "b")
        mgr.close(worktreeId: "wt", tabId: closing.id)
        #expect(mgr.activeTabId(forWorktree: "wt") == left.id)

        _ = mgr.appendTerminal(worktreeId: "only-hidden", title: "dev", sessionId: "dev2", runScriptKey: "repo:dev.sh", isHidden: true)
        let last = mgr.appendTerminal(worktreeId: "only-hidden", title: "c", sessionId: "c")
        mgr.close(worktreeId: "only-hidden", tabId: last.id)
        #expect(mgr.activeTabId(forWorktree: "only-hidden") == nil)
        #expect(mgr.tabs(forWorktree: "only-hidden").count == 1)
    }

    @Test func hiddenFlagIsNotPersisted() throws {
        var state = TerminalTabState(id: "t", title: "dev", sessionId: "s", runScriptKey: "repo:dev.sh")
        state.isHidden = true

        let decoded = try JSONDecoder().decode(Tab.self, from: JSONEncoder().encode(Tab.terminal(state)))

        #expect(!decoded.isHiddenRunTab)
        guard case .terminal(let restored) = decoded else {
            Issue.record("expected terminal tab")
            return
        }
        #expect(restored.runScriptKey == "repo:dev.sh")
    }

    @Test func reloadingALoadedWorktreeKeepsItsHiddenRunsHidden() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-hidden-reload-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let mgr = TabsManager(store: PersistenceStore(), tabsDirectory: directory)
        _ = mgr.appendTerminal(worktreeId: "wt", title: "zsh", sessionId: "s1")
        let hidden = mgr.appendTerminal(
            worktreeId: "wt", title: "dev", sessionId: "s2", runScriptKey: "repo:dev.sh", isHidden: true
        )

        mgr.loadAll(worktreeIds: ["wt"])
        #expect(mgr.tabs(forWorktree: "wt").first { $0.id == hidden.id }?.isHiddenRunTab == true)

        let cold = TabsManager(store: PersistenceStore(), tabsDirectory: directory)
        cold.loadAll(worktreeIds: ["wt"])
        #expect(cold.tabs(forWorktree: "wt").first { $0.id == hidden.id }?.isHiddenRunTab == false)
    }

    @Test func closingActivatesNeighbour() {
        let worktreeId = "tabs-manager-closing-neighbour"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let t1 = mgr.appendTerminal(worktreeId: worktreeId, title: "a", sessionId: "s1")
        let t2 = mgr.appendTerminal(worktreeId: worktreeId, title: "b", sessionId: "s2")
        mgr.activate(worktreeId: worktreeId, tabId: t2.id)
        mgr.close(worktreeId: worktreeId, tabId: t2.id)
        #expect(mgr.activeTabId(forWorktree: worktreeId) == t1.id)
    }

    @Test func closingLastTabClearsActive() {
        let worktreeId = "tabs-manager-closing-last"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let t = mgr.appendTerminal(worktreeId: worktreeId, title: "x", sessionId: "s")
        mgr.close(worktreeId: worktreeId, tabId: t.id)
        #expect(mgr.tabs(forWorktree: worktreeId).isEmpty)
        #expect(mgr.activeTabId(forWorktree: worktreeId) == nil)
    }

    @Test func closingDiffTabsByPathClosesAllMatchingDiffsOnly() {
        let worktreeId = "tabs-manager-closing-diff-tabs-by-path"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let editor = mgr.appendEditor(worktreeId: worktreeId, title: "a.txt", relativePath: "a.txt")
        let unstaged = mgr.appendDiff(worktreeId: worktreeId, title: "a.txt", relativePath: "a.txt")
        let staged = mgr.appendDiff(worktreeId: worktreeId, title: "a.txt (staged)", relativePath: "a.txt", staged: true)
        let other = mgr.appendDiff(worktreeId: worktreeId, title: "b.txt", relativePath: "b.txt")

        let closed = mgr.closeDiffTabs(worktreeId: worktreeId, relativePaths: ["a.txt"])

        #expect(closed == [unstaged.id, staged.id])
        #expect(mgr.tabs(forWorktree: worktreeId).map(\.id) == [editor.id, other.id])
        #expect(mgr.activeTabId(forWorktree: worktreeId) == other.id)
    }

    @Test func activatingTabNumberUsesOneBasedWorktreeLocalOrder() {
        let worktreeId = "tabs-manager-activate-tab-number"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let first = mgr.appendTerminal(worktreeId: worktreeId, title: "one", sessionId: "s1")
        let second = mgr.appendTerminal(worktreeId: worktreeId, title: "two", sessionId: "s2")

        #expect(mgr.activateTabNumber(1, worktreeId: worktreeId) == first.id)
        #expect(mgr.activeTabId(forWorktree: worktreeId) == first.id)
        #expect(mgr.activateTabNumber(2, worktreeId: worktreeId) == second.id)
        #expect(mgr.activeTabId(forWorktree: worktreeId) == second.id)
    }

    @Test func activatingTabNumberIsScopedToWorktree() {
        let firstWorktreeId = "tabs-manager-activate-tab-number-a"
        let secondWorktreeId = "tabs-manager-activate-tab-number-b"
        defer {
            try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: firstWorktreeId))
            try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: secondWorktreeId))
        }
        let mgr = TabsManager()
        let firstA = mgr.appendTerminal(worktreeId: firstWorktreeId, title: "a1", sessionId: "a1")
        _ = mgr.appendTerminal(worktreeId: firstWorktreeId, title: "a2", sessionId: "a2")
        _ = mgr.appendTerminal(worktreeId: secondWorktreeId, title: "b1", sessionId: "b1")
        let secondB = mgr.appendTerminal(worktreeId: secondWorktreeId, title: "b2", sessionId: "b2")

        #expect(mgr.activateTabNumber(1, worktreeId: firstWorktreeId) == firstA.id)
        #expect(mgr.activeTabId(forWorktree: firstWorktreeId) == firstA.id)
        #expect(mgr.activeTabId(forWorktree: secondWorktreeId) == secondB.id)
    }

    @Test func activatingOutOfBoundsTabNumberIsNoOp() {
        let worktreeId = "tabs-manager-activate-tab-number-out-of-bounds"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        _ = mgr.appendTerminal(worktreeId: worktreeId, title: "one", sessionId: "s1")
        let second = mgr.appendTerminal(worktreeId: worktreeId, title: "two", sessionId: "s2")

        #expect(mgr.activateTabNumber(3, worktreeId: worktreeId) == nil)
        #expect(mgr.activeTabId(forWorktree: worktreeId) == second.id)
    }

    @Test func activatingInvalidTabNumberIsNoOp() {
        let worktreeId = "tabs-manager-activate-tab-number-invalid"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: worktreeId, title: "one", sessionId: "s1")

        #expect(mgr.activateTabNumber(0, worktreeId: worktreeId) == nil)
        #expect(mgr.activeTabId(forWorktree: worktreeId) == tab.id)
    }

    @Test func replacingTerminalSessionKeepsTabAndActiveSelection() {
        let worktreeId = "tabs-manager-replace-session"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let t = mgr.appendTerminal(worktreeId: worktreeId, title: "x", sessionId: "old")

        let updated = mgr.replaceTerminalSession(worktreeId: worktreeId, tabId: t.id, sessionId: "new")

        #expect(updated?.id == t.id)
        #expect(mgr.activeTabId(forWorktree: worktreeId) == t.id)
        guard case .terminal(let state) = mgr.tabs(forWorktree: worktreeId).first else {
            Issue.record("Expected terminal tab")
            return
        }
        #expect(state.root.find(leafId: state.focusedLeafId)?.leaf.sessionId == "new")
        #expect(state.title == "x")
    }

    @Test func nextTerminalTitleUsesStableNumericSuffix() {
        let worktreeId = "tabs-manager-terminal-title-suffix"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()

        #expect(mgr.nextTerminalTitle(worktreeId: worktreeId, baseTitle: "alas") == "alas")
        _ = mgr.appendTerminal(worktreeId: worktreeId, title: "alas", sessionId: "s1")
        #expect(mgr.nextTerminalTitle(worktreeId: worktreeId, baseTitle: "alas") == "alas 2")
        _ = mgr.appendTerminal(worktreeId: worktreeId, title: "alas 2", sessionId: "s2")
        #expect(mgr.nextTerminalTitle(worktreeId: worktreeId, baseTitle: "alas") == "alas 3")
    }

    @Test func renamingTerminalUpdatesTitleAndTrimsWhitespace() {
        let worktreeId = "tabs-manager-rename-terminal"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: worktreeId, title: "alas", sessionId: "s")

        let renamed = mgr.renameTerminal(worktreeId: worktreeId, tabId: tab.id, title: "  Server  ")

        #expect(renamed?.title == "Server")
        #expect(mgr.tabs(forWorktree: worktreeId).first?.title == "Server")
    }

    @Test func renamingTerminalRejectsEmptyTitle() {
        let worktreeId = "tabs-manager-rename-terminal-empty"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: worktreeId, title: "alas", sessionId: "s")

        let renamed = mgr.renameTerminal(worktreeId: worktreeId, tabId: tab.id, title: "   ")

        #expect(renamed == nil)
        #expect(mgr.tabs(forWorktree: worktreeId).first?.title == "alas")
    }

    @Test func renamingACPSessionTabsBySessionIdUpdatesAllMatchingTabsAndTrims() {
        let worktreeId = "tabs-manager-rename-acp-by-session"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        _ = mgr.append(acpSession: ACPSessionTabState(sessionId: "s1", title: "Old A"), to: worktreeId)
        _ = mgr.append(acpSession: ACPSessionTabState(sessionId: "s2", title: "Other"), to: worktreeId)
        _ = mgr.append(acpSession: ACPSessionTabState(sessionId: "s1", title: "Old B"), to: worktreeId)

        let count = mgr.renameACPSessionTabs(worktreeId: worktreeId, sessionId: "s1", title: "  Renamed  ")

        #expect(count == 2)
        let titles = mgr.tabs(forWorktree: worktreeId).map(\.title)
        #expect(titles == ["Renamed", "Other", "Renamed"])

        let reloaded = TabsManager()
        reloaded.loadAll(worktreeIds: [worktreeId])
        #expect(reloaded.tabs(forWorktree: worktreeId).map(\.title) == ["Renamed", "Other", "Renamed"])
    }

    @Test func renamingACPSessionTabsBySessionIdRejectsEmptyTitle() {
        let worktreeId = "tabs-manager-rename-acp-by-session-empty"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        _ = mgr.append(acpSession: ACPSessionTabState(sessionId: "s1", title: "Old"), to: worktreeId)

        let count = mgr.renameACPSessionTabs(worktreeId: worktreeId, sessionId: "s1", title: "   ")

        #expect(count == 0)
        #expect(mgr.tabs(forWorktree: worktreeId).first?.title == "Old")
    }

    @Test func renamingACPSessionTabsBySessionIdIgnoresUnchangedTitles() {
        let worktreeId = "tabs-manager-rename-acp-by-session-unchanged"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        _ = mgr.append(acpSession: ACPSessionTabState(sessionId: "s1", title: "Same"), to: worktreeId)

        let count = mgr.renameACPSessionTabs(worktreeId: worktreeId, sessionId: "s1", title: "  Same  ")

        #expect(count == 0)
        #expect(mgr.tabs(forWorktree: worktreeId).first?.title == "Same")
    }

    @Test func editorTabStateDecodesLegacyShape() throws {
        // Old shape: no externalAbsolutePath key.
        let json = #"""
        {"id":"x","title":"a.txt","relativePath":"a.txt"}
        """#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(EditorTabState.self, from: json)
        #expect(decoded.relativePath == "a.txt")
        #expect(decoded.isExternal == false)
        #expect(decoded.externalAbsolutePath == nil)
    }

    @Test func diffTabStateDecodesLegacyShapeAsUnstaged() throws {
        let json = #"""
        {"id":"d","title":"a.txt","relativePath":"a.txt"}
        """#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(DiffTabState.self, from: json)
        #expect(decoded.relativePath == "a.txt")
        #expect(decoded.staged == false)
        #expect(decoded.originalPath == nil)
        #expect(decoded.compareWithHEAD == false)
    }

    @Test func diffTabStateRoundTripsStagedFlag() throws {
        let state = DiffTabState(id: "d", title: "a.txt (staged)", relativePath: "a.txt", staged: true)
        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(DiffTabState.self, from: data)
        #expect(decoded == state)
        #expect(decoded.staged)
    }

    @Test func diffTabStateRoundTripsHeadComparisonFields() throws {
        let state = DiffTabState(
            id: "d",
            title: "new.txt vs HEAD",
            relativePath: "new.txt",
            originalPath: "old.txt",
            compareWithHEAD: true
        )
        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(DiffTabState.self, from: data)
        #expect(decoded == state)
        #expect(decoded.originalPath == "old.txt")
        #expect(decoded.compareWithHEAD)
    }

    @Test func openOrFocusReviewChangesCreatesStableWorktreeScopedTab() {
        let worktreeId = "tabs-manager-review-changes-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()

        let first = mgr.openOrFocusReviewChanges(worktreeId: worktreeId)
        let second = mgr.openOrFocusReviewChanges(worktreeId: worktreeId)

        #expect(first.id == "review-changes:\(worktreeId)")
        #expect(second.id == first.id)
        #expect(mgr.tabs(forWorktree: worktreeId).count == 1)
        #expect(mgr.activeTabId(forWorktree: worktreeId) == first.id)
        #expect(first.title == "Review Changes")
    }

    @Test func webPreviewStateRoundTripsWithStableOwnerScopedIdentity() throws {
        let url = URL(string: "http://127.0.0.1:5173")!
        let tab = Tab.webPreview(WebPreviewTabState(ownerKey: "owner-a", url: url, remoteHost: "devbox"))

        let decoded = try JSONDecoder().decode(Tab.self, from: JSONEncoder().encode(tab))

        #expect(decoded == tab)
        #expect(decoded.id == "web-preview:owner-a")
        #expect(decoded.title == "Web Preview")
        #expect(decoded.iconName == "globe")
    }

    @Test func webPreviewViewportRestoresIntoTheBrowserAndFollowsItsChanges() throws {
        var saved = WebPreviewTabState(ownerKey: "owner-a")
        saved.viewport = WebPreviewViewport(width: 390, height: 844)
        let decoded = try JSONDecoder().decode(Tab.self, from: JSONEncoder().encode(Tab.webPreview(saved)))
        #expect(decoded == .webPreview(saved))
        let manager = TabsManager(store: TestPersistenceStore(TabsFile(tabs: [decoded], activeTabId: decoded.id)))
        manager.loadAll(worktreeIds: ["owner-a"])

        let browser = manager.webPreviewBrowser(ownerKey: "owner-a", remoteHost: nil)
        defer { browser.close() }
        #expect(browser.viewport == saved.viewport)

        browser.viewport = nil
        guard case .webPreview(let state)? = manager.tabs(forWorktree: "owner-a").first else {
            Issue.record("Expected the preview tab")
            return
        }
        #expect(state.viewport == nil)
    }

    @Test func openWebPreviewReusesOneTabPerOwnerAndUpdatesURL() {
        let manager = TabsManager(store: TestPersistenceStore())
        let firstURL = URL(string: "http://127.0.0.1:3000")!
        let secondURL = URL(string: "http://127.0.0.1:5173/app")!

        let blank = manager.openWebPreview(worktreeId: "owner-a", remoteHost: "devbox")
        let updated = manager.openWebPreview(worktreeId: "owner-a", url: firstURL, remoteHost: "devbox")
        let reopenedWithoutHost = manager.openWebPreview(worktreeId: "owner-a")
        let explicitUpdate = manager.updateWebPreviewURL(worktreeId: "owner-a", url: secondURL)
        _ = manager.openWebPreview(worktreeId: "owner-b", url: firstURL, remoteHost: nil)

        #expect(blank.id == "web-preview:owner-a")
        #expect(updated.id == blank.id)
        #expect(reopenedWithoutHost.id == blank.id)
        #expect(explicitUpdate?.id == blank.id)
        #expect(manager.tabs(forWorktree: "owner-a").count == 1)
        #expect(manager.tabs(forWorktree: "owner-b").map(\.id) == ["web-preview:owner-b"])
        guard case .webPreview(let state) = manager.tabs(forWorktree: "owner-a").first else {
            Issue.record("Expected web preview tab")
            return
        }
        #expect(state.ownerKey == "owner-a")
        #expect(state.url == secondURL)
        #expect(state.remoteHost == "devbox")
        #expect(manager.activeTabId(forWorktree: "owner-a") == blank.id)
    }

    @Test func openVirtualMachineIsOnePerWorktreeAndGuest() {
        let manager = TabsManager(store: TestPersistenceStore())

        let mac = manager.openVirtualMachine(worktreeId: "wt")
        let linux = manager.openVirtualMachine(worktreeId: "wt", guest: .linux)
        let macView = manager.vmView(tabID: mac.id)
        let linuxView = manager.vmView(tabID: linux.id)
        #expect(manager.openVirtualMachine(worktreeId: "wt").id == mac.id)
        #expect(manager.openVirtualMachine(worktreeId: "wt", guest: .linux).id == linux.id)

        #expect(mac.id == "vm:wt")
        #expect(linux.id == "vm-linux:wt")
        #expect(manager.tabs(forWorktree: "wt").map(\.id) == [mac.id, linux.id])
        #expect(manager.activeTabId(forWorktree: "wt") == linux.id)
        #expect(macView !== linuxView)
        #expect(manager.vmView(tabID: mac.id) === macView)

        manager.close(worktreeId: "wt", tabId: mac.id)

        #expect(manager.tabs(forWorktree: "wt").map(\.id) == [linux.id])
        #expect(manager.vmView(tabID: mac.id) !== macView)
        #expect(manager.vmView(tabID: linux.id) === linuxView)
    }

    @Test func persistedVirtualMachineTabWithoutGuestRestoresAsMacOS() throws {
        let json = #"{"virtualMachine":{"_0":{"id":"vm:wt","ownerKey":"wt"}}}"#

        let tab = try JSONDecoder().decode(Tab.self, from: Data(json.utf8))

        #expect(tab == .virtualMachine(VirtualMachineTabState(ownerKey: "wt")))
        #expect(tab.id == "vm:wt")
    }

    /// Builds that predate Linux guests require `ownerKey`; a Linux tab must
    /// fail to decode there instead of restoring as a macOS VM tab.
    @Test(arguments: [VMGuestOS.macOS, .linux])
    func virtualMachineTabRoundTripsAndHidesLinuxFromOlderBuilds(_ guest: VMGuestOS) throws {
        let state = VirtualMachineTabState(ownerKey: "wt", guest: guest)

        let data = try JSONEncoder().encode(state)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(try JSONDecoder().decode(VirtualMachineTabState.self, from: data) == state)
        #expect((object["ownerKey"] != nil) == (guest == .macOS))
    }

    @Test func webPreviewURLUpdatePreservesRemoteHostAndActiveSelection() {
        let manager = TabsManager(store: TestPersistenceStore())
        let ownerKey = "owner-a"
        let preview = manager.openWebPreview(
            worktreeId: ownerKey,
            url: URL(string: "http://devbox:3000")!,
            remoteHost: "devbox"
        )
        let terminal = manager.appendTerminal(worktreeId: ownerKey, title: "Shell", sessionId: "shell")
        manager.activate(worktreeId: ownerKey, tabId: terminal.id)

        let updated = manager.updateWebPreviewURL(
            worktreeId: ownerKey,
            url: URL(string: "http://devbox:3000/dashboard")!
        )

        #expect(updated?.id == preview.id)
        #expect(manager.activeTabId(forWorktree: ownerKey) == terminal.id)
        guard case .webPreview(let state) = manager.tabs(forWorktree: ownerKey).first(where: { $0.id == preview.id }) else {
            Issue.record("Expected web preview tab")
            return
        }
        #expect(state.remoteHost == "devbox")
        #expect(state.url == URL(string: "http://devbox:3000/dashboard")!)
    }

    @Test func explicitLocalPreviewTargetClearsRemoteHostAndReplacesBrowser() throws {
        let manager = TabsManager(store: TestPersistenceStore())
        let original = manager.openWebPreview(worktreeId: "owner-a", remoteHost: "devbox")
        let remote = manager.webPreviewBrowser(ownerKey: "owner-a", remoteHost: "devbox")
        remote.onNavigate = { _ in }
        let url = URL(string: "http://127.0.0.1:3000")!

        let updated = manager.openWebPreview(worktreeId: "owner-a", url: url, remoteHost: nil)

        guard case .webPreview(let state) = updated else {
            Issue.record("Expected web preview tab")
            return
        }
        #expect(updated.id == original.id)
        #expect(state.remoteHost == nil)
        #expect(remote.onNavigate == nil)
        let local = manager.webPreviewBrowser(ownerKey: state.ownerKey, remoteHost: state.remoteHost)
        #expect(local !== remote)
        #expect(WebPreviewNavigation.allows(url, remoteHost: local.remoteHost))
    }

    @Test func webPreviewBrowserIsReusedUntilRemoteHostChangesOrTabCloses() {
        let manager = TabsManager(store: TestPersistenceStore())
        let tab = manager.openWebPreview(worktreeId: "owner-a", remoteHost: "devbox")
        let first = manager.webPreviewBrowser(ownerKey: "owner-a", remoteHost: "devbox")
        let second = manager.webPreviewBrowser(ownerKey: "owner-a", remoteHost: "devbox")
        let changedHost = manager.webPreviewBrowser(ownerKey: "owner-a", remoteHost: "otherbox")

        #expect(first === second)
        #expect(first !== changedHost)
        #expect(changedHost.remoteHost == "otherbox")

        manager.close(worktreeId: "owner-a", tabId: tab.id)
        let afterClose = manager.webPreviewBrowser(ownerKey: "owner-a", remoteHost: "otherbox")
        #expect(afterClose !== changedHost)
    }

    @Test func openOrFocusFileSnapshotReusesWorktreePathRefTab() {
        let worktreeId = "tabs-manager-file-snapshot-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let manager = TabsManager()
        let first = manager.openOrFocusFileSnapshot(worktreeId: worktreeId, relativePath: "a.txt", ref: "HEAD")
        let other = manager.appendTerminal(worktreeId: worktreeId, title: "other", sessionId: "s")
        manager.activate(worktreeId: worktreeId, tabId: other.id)

        let second = manager.openOrFocusFileSnapshot(worktreeId: worktreeId, relativePath: "a.txt", ref: "HEAD")

        #expect(first.id == second.id)
        #expect(manager.tabs(forWorktree: worktreeId).count == 2)
        #expect(manager.activeTabId(forWorktree: worktreeId) == first.id)
    }

    @Test func openOrFocusFileHistoryReusesWorktreePathTab() {
        let worktreeId = "tabs-manager-file-history-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let manager = TabsManager()
        let first = manager.openOrFocusFileHistory(worktreeId: worktreeId, relativePath: "a.txt")
        let other = manager.appendTerminal(worktreeId: worktreeId, title: "other", sessionId: "s")
        manager.activate(worktreeId: worktreeId, tabId: other.id)

        let second = manager.openOrFocusFileHistory(worktreeId: worktreeId, relativePath: "a.txt")

        #expect(first.id == second.id)
        #expect(manager.tabs(forWorktree: worktreeId).count == 2)
        #expect(manager.activeTabId(forWorktree: worktreeId) == first.id)
    }

    @Test func openOrFocusPluginTabRefreshesARenamedContributionInPlace() {
        let worktreeId = "tabs-manager-plugin-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let manager = TabsManager()
        let first = manager.openOrFocusPluginTab(
            worktreeId: worktreeId, state: PluginTabState(pluginID: "io.x.p", contributionID: "office", title: "Office"))

        let second = manager.openOrFocusPluginTab(
            worktreeId: worktreeId, state: PluginTabState(pluginID: "io.x.p", contributionID: "office", title: "Pixel Office"))

        #expect(first.id == second.id)
        #expect(manager.tabs(forWorktree: worktreeId).count == 1)
        #expect(manager.tabs(forWorktree: worktreeId).first?.title == "Pixel Office")
    }

    @Test func reviewChangesTabStateRoundTrips() throws {
        let state = ReviewChangesTabState(worktreeId: "wt")
        let tab = Tab.reviewChanges(state)

        let data = try JSONEncoder().encode(tab)
        let decoded = try JSONDecoder().decode(Tab.self, from: data)

        #expect(decoded == tab)
        #expect(decoded.title == "Review Changes")
        #expect(decoded.iconName == "diff")
    }

    @Test func imagePreviewTabStateRoundTrips() throws {
        let state = ImagePreviewTabState(id: "img", title: "logo.png", relativePath: "Assets/logo.png")
        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(ImagePreviewTabState.self, from: data)
        #expect(decoded == state)
    }

    @Test func imagePreviewTabRoundTripsAndExposesFilePath() throws {
        let tab = Tab.imagePreview(ImagePreviewTabState(id: "img", title: "logo.png", relativePath: "Assets/logo.png"))
        let data = try JSONEncoder().encode(tab)
        let decoded = try JSONDecoder().decode(Tab.self, from: data)
        #expect(decoded == tab)
        #expect(decoded.id == "img")
        #expect(decoded.title == "logo.png")
        #expect(decoded.iconName == "image")
        #expect(decoded.relativeFilePath == "Assets/logo.png")
    }

    @Test func editorTabStateRoundTripsExternalPath() throws {
        let s = EditorTabState(
            id: "y", title: "NSString.h",
            relativePath: "",
            externalAbsolutePath: "/usr/include/NSString.h"
        )
        let data = try JSONEncoder().encode(s)
        let back = try JSONDecoder().decode(EditorTabState.self, from: data)
        #expect(back == s)
        #expect(back.isExternal)
    }

    @Test func openEditorIncrementsRevealRevisionWhenRevealingExistingTab() {
        let worktreeId = "tabs-manager-editor-reveal-revision"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()

        let first = mgr.openEditor(
            worktreeId: worktreeId,
            relativePath: "Sources/App.swift",
            revealLine: 10,
            revealCharacter: 0
        )
        let second = mgr.openEditor(
            worktreeId: worktreeId,
            relativePath: "Sources/App.swift",
            revealLine: 10,
            revealCharacter: 0
        )

        #expect(first.id == second.id)
        if case .editor(let s) = second {
            #expect(s.revealRevision == 1)
        } else {
            Issue.record("expected editor tab")
        }
    }

    @Test func openEditorForcesMarkdownEditorModeWhenRevealing() {
        let worktreeId = "tabs-manager-markdown-reveal-mode"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()

        let first = mgr.openEditor(
            worktreeId: worktreeId,
            relativePath: "README.md",
            revealLine: nil,
            revealCharacter: nil
        )
        if case .editor(let s) = first {
            mgr.setMarkdownViewMode(worktreeId: worktreeId, tabId: s.id, mode: .preview)
        } else {
            Issue.record("expected editor tab")
        }

        let revealed = mgr.openEditor(
            worktreeId: worktreeId,
            relativePath: "README.md",
            revealLine: 3,
            revealCharacter: 0
        )

        if case .editor(let s) = revealed {
            #expect(s.markdownViewMode == .editor)
            #expect(s.revealLine == 3)
            #expect(s.revealCharacter == 0)
        } else {
            Issue.record("expected editor tab")
        }
    }

    @Test func standaloneMermaidRevealForcesEditorMode() {
        let manager = TabsManager()
        let worktreeID = "standalone-mermaid-reveal"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeID)) }

        let first = manager.openEditor(
            worktreeId: worktreeID,
            relativePath: "docs/flow.mmd",
            revealLine: nil,
            revealCharacter: nil
        )
        manager.setMarkdownViewMode(worktreeId: worktreeID, tabId: first.id, mode: .preview)

        let revealed = manager.openEditor(
            worktreeId: worktreeID,
            relativePath: "docs/flow.mmd",
            revealLine: 2,
            revealCharacter: 0
        )

        guard case .editor(let state) = revealed else {
            Issue.record("expected editor tab")
            return
        }
        #expect(state.markdownViewMode == .editor)
    }

    @Test func openExternalEditorAppendsAndActivates() {
        let worktreeId = "tabs-manager-open-external"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let tab = mgr.openExternalEditor(
            worktreeId: worktreeId,
            absoluteURL: URL(fileURLWithPath: "/usr/include/foo.h"),
            revealLine: 10, revealCharacter: 0
        )
        #expect(mgr.activeTabId(forWorktree: worktreeId) == tab.id)
        if case .editor(let s) = tab {
            #expect(s.isExternal)
            #expect(s.externalAbsolutePath == "/usr/include/foo.h")
            #expect(s.title == "foo.h")
            #expect(s.revealLine == 10)
        } else {
            Issue.record("expected editor tab")
        }
    }

    @Test func navigationTargetWithMatchingRemoteHostOpensWorktreeRelativeEditor() {
        let root = URL(fileURLWithPath: RemotePath.virtual(host: "devbox", realPath: "/srv/navigation-target"))
        let worktreeID = "navigation-remote-worktree"
        let manager = TabsManager(store: TestPersistenceStore())
        let target = EditorNavigationTarget(
            document: EditorDocumentID(
                host: "devbox",
                worktreeID: worktreeID,
                uri: root.appendingPathComponent("Sources/Remote.swift").lspURI
            ),
            position: LSPPosition(line: 8, character: 3)
        )

        manager.openNavigationTarget(
            target,
            worktreeRoot: root,
            originatingRelativePath: "Sources/Caller.swift",
            language: "swift"
        )

        guard case .editor(let tab)? = manager.tabs(forWorktree: worktreeID).first else {
            Issue.record("expected remote navigation to open an editor tab")
            return
        }
        #expect(tab.relativePath == "Sources/Remote.swift")
        #expect(tab.externalAbsolutePath == nil)
        #expect(tab.revealLine == 8)
        #expect(tab.revealCharacter == 3)
    }

    @Test func activeEditorContextExcludesExternalTabs() {
        let worktreeId = "tabs-manager-active-context-external"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        _ = mgr.openExternalEditor(
            worktreeId: worktreeId,
            absoluteURL: URL(fileURLWithPath: "/tmp/some-script.sh"),
            revealLine: nil, revealCharacter: nil,
            editable: true
        )

        // Save As / Rename assume a worktree-relative path; an active
        // external tab (e.g. an editable global run script) must not
        // satisfy this context, or those actions would write/rename inside
        // the external buffer's own root instead of the chosen worktree
        // location. See `activeEditorContext`'s doc comment.
        #expect(mgr.activeEditorContext(worktreeId: worktreeId) == nil)
    }

    @Test func openImagePreviewAppendsAndActivates() {
        let worktreeId = "tabs-manager-open-image-preview"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()

        let tab = mgr.openImagePreview(worktreeId: worktreeId, relativePath: "Assets/logo.png")

        #expect(mgr.activeTabId(forWorktree: worktreeId) == tab.id)
        #expect(mgr.tabs(forWorktree: worktreeId).count == 1)
        guard case .imagePreview(let state) = tab else {
            Issue.record("expected image preview tab")
            return
        }
        #expect(state.title == "logo.png")
        #expect(state.relativePath == "Assets/logo.png")
    }

    @Test(arguments: ["png", "jpg", "gif", "webp", "svg"])
    func editorNavigationReusesImagePreview(ext: String) {
        let worktreeId = "tabs-manager-reuse-image-preview-\(ext)"
        let mgr = TabsManager(store: TestPersistenceStore())
        let path = "Assets/logo.\(ext)"

        let first = mgr.openImagePreview(worktreeId: worktreeId, relativePath: path)
        _ = mgr.appendTerminal(worktreeId: worktreeId, title: "main", sessionId: "s")
        let second = mgr.openEditor(worktreeId: worktreeId, relativePath: path,
                                    revealLine: ext == "png" ? 7 : nil, revealCharacter: nil)

        guard case .imagePreview = second else {
            Issue.record("Expected image preview for editor navigation")
            return
        }
        #expect(first.id == second.id)
        #expect(mgr.tabs(forWorktree: worktreeId).count == 2)
        #expect(mgr.activeTabId(forWorktree: worktreeId) == first.id)
    }

    @Test(arguments: [false, true], [false, true])
    func svgSourceStaysVisibleAfterRestoration(external: Bool, legacy: Bool) throws {
        let mgr = TabsManager(store: TestPersistenceStore())
        let worktreeID = "svg-source-reveal"
        let tab = external
            ? mgr.openExternalEditor(worktreeId: worktreeID, absoluteURL: URL(fileURLWithPath: "/tmp/logo.svg"),
                                     revealLine: 7, revealCharacter: 2)
            : mgr.openEditor(worktreeId: worktreeID, relativePath: "logo.svg",
                             revealLine: 7, revealCharacter: 2)

        guard case .editor(let state) = tab else {
            Issue.record("Expected SVG source editor for a line reveal")
            return
        }
        #expect(state.revealLine == 7)
        #expect(!state.showsImagePreview)

        mgr.consumeReveal(worktreeId: worktreeID, tabId: tab.id)

        let consumed = try #require(mgr.editorTabState(worktreeId: worktreeID, tabId: tab.id))
        #expect(consumed.revealLine == nil)
        #expect(consumed.revealCharacter == nil)
        var payload = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(consumed)) as? [String: Any])
        if legacy { payload.removeValue(forKey: "prefersImageSource") }
        let restored = try JSONDecoder().decode(EditorTabState.self, from: JSONSerialization.data(withJSONObject: payload))
        #expect(!restored.showsImagePreview)
    }

    @Test func newExternalSVGWithoutSourceNavigationShowsImagePreview() throws {
        let mgr = TabsManager(store: TestPersistenceStore())
        let tab = mgr.openExternalEditor(worktreeId: "external-svg-preview",
                                        absoluteURL: URL(fileURLWithPath: "/tmp/logo.svg"),
                                        revealLine: nil, revealCharacter: nil)
        let state = try #require(mgr.editorTabState(worktreeId: "external-svg-preview", tabId: tab.id))
        let restored = try JSONDecoder().decode(EditorTabState.self, from: JSONEncoder().encode(state))
        #expect(restored.showsImagePreview)
    }

    @Test func openImagePreviewCreatesSeparateTabsForDifferentPaths() {
        let worktreeId = "tabs-manager-different-image-previews"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()

        let first = mgr.openImagePreview(worktreeId: worktreeId, relativePath: "Assets/logo.png")
        let second = mgr.openImagePreview(worktreeId: worktreeId, relativePath: "Assets/banner.png")

        #expect(first.id != second.id)
        #expect(mgr.tabs(forWorktree: worktreeId).count == 2)
        #expect(mgr.activeTabId(forWorktree: worktreeId) == second.id)
    }

    @Test func editorTabStateRoundTripsOriginatingRelativePath() throws {
        let s = EditorTabState(
            id: "z", title: "NSString.h",
            relativePath: "",
            externalAbsolutePath: "/usr/include/NSString.h",
            originatingRelativePath: "Foo/Bar.swift"
        )
        let data = try JSONEncoder().encode(s)
        let back = try JSONDecoder().decode(EditorTabState.self, from: data)
        #expect(back == s)
        #expect(back.originatingRelativePath == "Foo/Bar.swift")
    }

    @Test func editorTabStateDecodesLegacyShapeWithoutOriginatingRelativePath() throws {
        // Old shape: no originatingRelativePath key. Must decode cleanly.
        let json = #"""
        {"id":"z","title":"NSString.h","relativePath":"","externalAbsolutePath":"/usr/include/NSString.h"}
        """#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(EditorTabState.self, from: json)
        #expect(decoded.isExternal)
        #expect(decoded.originatingRelativePath == nil)
    }

    @Test func openExternalEditorReusesExistingTab() {
        let worktreeId = "tabs-manager-reuse-external"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let url = URL(fileURLWithPath: "/usr/include/foo.h")
        let first = mgr.openExternalEditor(worktreeId: worktreeId, absoluteURL: url, revealLine: 1, revealCharacter: 0)
        let second = mgr.openExternalEditor(worktreeId: worktreeId, absoluteURL: url, revealLine: 5, revealCharacter: 2)
        #expect(first.id == second.id)
        #expect(mgr.tabs(forWorktree: worktreeId).count == 1)
        if case .editor(let s) = second {
            #expect(s.revealLine == 5)
            #expect(s.revealCharacter == 2)
        }
    }

    @Test func openExternalEditorIncrementsRevealRevisionWhenRevealingExistingTab() {
        let worktreeId = "tabs-manager-external-reveal-revision"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let url = URL(fileURLWithPath: "/usr/include/foo.h")

        let first = mgr.openExternalEditor(worktreeId: worktreeId, absoluteURL: url, revealLine: 1, revealCharacter: 0)
        let second = mgr.openExternalEditor(worktreeId: worktreeId, absoluteURL: url, revealLine: 1, revealCharacter: 0)

        #expect(first.id == second.id)
        if case .editor(let s) = second {
            #expect(s.revealRevision == 1)
        } else {
            Issue.record("expected editor tab")
        }
    }

    @Test func openExternalMarkdownForcesEditorModeWhenRevealing() {
        let worktreeId = "tabs-manager-external-markdown-reveal"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let url = URL(fileURLWithPath: "/tmp/README.md")
        let first = mgr.openExternalEditor(
            worktreeId: worktreeId,
            absoluteURL: url,
            revealLine: nil,
            revealCharacter: nil
        )
        if case .editor(let state) = first {
            mgr.setMarkdownViewMode(worktreeId: worktreeId, tabId: state.id, mode: .preview)
        } else {
            Issue.record("expected editor tab")
        }

        let revealed = mgr.openExternalEditor(
            worktreeId: worktreeId,
            absoluteURL: url,
            revealLine: 3,
            revealCharacter: 0,
            revealEndLine: 5
        )

        if case .editor(let state) = revealed {
            #expect(state.markdownViewMode == .editor)
            #expect(state.revealLine == 3)
            #expect(state.revealEndLine == 5)
        } else {
            Issue.record("expected editor tab")
        }

        let newTab = mgr.openExternalEditor(
            worktreeId: worktreeId,
            absoluteURL: URL(fileURLWithPath: "/tmp/CHANGELOG.md"),
            revealLine: 1,
            revealCharacter: 0
        )
        if case .editor(let state) = newTab {
            #expect(state.markdownViewMode == .editor)
        } else {
            Issue.record("expected editor tab")
        }
    }

    @Test func openExternalEditorReuseRefreshesOriginatingRelativePath() {
        let worktreeId = "tabs-manager-reuse-refresh-origin"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let url = URL(fileURLWithPath: "/usr/include/foo.h")
        _ = mgr.openExternalEditor(
            worktreeId: worktreeId, absoluteURL: url,
            revealLine: 1, revealCharacter: 0,
            originatingRelativePath: "PkgA/Sources/main.swift"
        )
        let second = mgr.openExternalEditor(
            worktreeId: worktreeId, absoluteURL: url,
            revealLine: 5, revealCharacter: 2,
            originatingRelativePath: "PkgB/Sources/lib.swift"
        )
        if case .editor(let s) = second {
            #expect(s.originatingRelativePath == "PkgB/Sources/lib.swift")
            #expect(s.revealLine == 5)
        } else {
            Issue.record("expected editor tab")
        }
    }

    @Test func moveTabReordersTabs() {
        let worktreeId = "tabs-manager-move-tab"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let a = mgr.appendTerminal(worktreeId: worktreeId, title: "a", sessionId: "s1")
        let b = mgr.appendTerminal(worktreeId: worktreeId, title: "b", sessionId: "s2")
        let c = mgr.appendTerminal(worktreeId: worktreeId, title: "c", sessionId: "s3")

        mgr.moveTab(worktreeId: worktreeId, fromId: a.id, toId: c.id)

        let ids = mgr.tabs(forWorktree: worktreeId).map(\.id)
        #expect(ids == [b.id, c.id, a.id])
    }

    @Test func moveTabPreservesActiveTabId() {
        let worktreeId = "tabs-manager-move-tab-active"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let a = mgr.appendTerminal(worktreeId: worktreeId, title: "a", sessionId: "s1")
        let b = mgr.appendTerminal(worktreeId: worktreeId, title: "b", sessionId: "s2")
        mgr.activate(worktreeId: worktreeId, tabId: a.id)

        mgr.moveTab(worktreeId: worktreeId, fromId: a.id, toId: b.id)

        #expect(mgr.activeTabId(forWorktree: worktreeId) == a.id)
    }

    @Test func moveTabMissingSourceIsNoOp() {
        let worktreeId = "tabs-manager-move-tab-missing-source"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let a = mgr.appendTerminal(worktreeId: worktreeId, title: "a", sessionId: "s1")
        let b = mgr.appendTerminal(worktreeId: worktreeId, title: "b", sessionId: "s2")

        mgr.moveTab(worktreeId: worktreeId, fromId: "missing", toId: b.id)

        let ids = mgr.tabs(forWorktree: worktreeId).map(\.id)
        #expect(ids == [a.id, b.id])
    }

    @Test func moveTabMissingDestinationIsNoOp() {
        let worktreeId = "tabs-manager-move-tab-missing-destination"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let a = mgr.appendTerminal(worktreeId: worktreeId, title: "a", sessionId: "s1")
        let b = mgr.appendTerminal(worktreeId: worktreeId, title: "b", sessionId: "s2")

        mgr.moveTab(worktreeId: worktreeId, fromId: a.id, toId: "missing")

        let ids = mgr.tabs(forWorktree: worktreeId).map(\.id)
        #expect(ids == [a.id, b.id])
    }

    @Test func moveTabSameIdIsNoOp() {
        let worktreeId = "tabs-manager-move-tab-same"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let a = mgr.appendTerminal(worktreeId: worktreeId, title: "a", sessionId: "s1")
        let b = mgr.appendTerminal(worktreeId: worktreeId, title: "b", sessionId: "s2")

        mgr.moveTab(worktreeId: worktreeId, fromId: a.id, toId: a.id)

        let ids = mgr.tabs(forWorktree: worktreeId).map(\.id)
        #expect(ids == [a.id, b.id])
    }

    @Test func moveTabPersistsOrder() {
        let worktreeId = "tabs-manager-move-tab-persist"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let firstMgr = TabsManager()
        let a = firstMgr.appendTerminal(worktreeId: worktreeId, title: "a", sessionId: "s1")
        let b = firstMgr.appendTerminal(worktreeId: worktreeId, title: "b", sessionId: "s2")
        let c = firstMgr.appendTerminal(worktreeId: worktreeId, title: "c", sessionId: "s3")
        firstMgr.moveTab(worktreeId: worktreeId, fromId: a.id, toId: c.id)

        let secondMgr = TabsManager()
        secondMgr.loadAll(worktreeIds: [worktreeId])
        let ids = secondMgr.tabs(forWorktree: worktreeId).map(\.id)
        #expect(ids == [b.id, c.id, a.id])
    }

    @Test func commitEditorTabStateUsesOriginalShaForStableIdentity() {
        let state = CommitEditorTabState(
            worktreeId: "wt",
            baseRef: "origin/main",
            originalSha: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            currentSha: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            title: "bbbbbbb edited subject"
        )

        #expect(state.id == "commit-editor:wt:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        #expect(state.currentSha == "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
        #expect(state.title == "bbbbbbb edited subject")
    }

    @Test func commitEditorTabRoundTrips() throws {
        let tab = Tab.commitEditor(CommitEditorTabState(
            worktreeId: "wt",
            baseRef: "origin/main",
            originalSha: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            currentSha: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            title: "aaaaaaa subject"
        ))

        let data = try JSONEncoder().encode(tab)
        let decoded = try JSONDecoder().decode(Tab.self, from: data)

        #expect(decoded == tab)
        #expect(decoded.id == "commit-editor:wt:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        #expect(decoded.title == "aaaaaaa subject")
        #expect(decoded.iconName == "commit")
    }

    @Test func appendCommitEditorReusesOriginalShaIdentityWithoutOverwritingCurrentSha() {
        let worktreeId = "tabs-manager-commit-editor"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()

        let first = mgr.openCommitEditor(
            worktreeId: worktreeId,
            baseRef: "origin/main",
            originalSha: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            currentSha: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            title: "aaaaaaa original"
        )
        let second = mgr.openCommitEditor(
            worktreeId: worktreeId,
            baseRef: "origin/main",
            originalSha: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            currentSha: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            title: "bbbbbbb updated"
        )

        #expect(first.id == second.id)
        #expect(mgr.tabs(forWorktree: worktreeId).count == 1)
        #expect(mgr.activeTabId(forWorktree: worktreeId) == first.id)
        guard case .commitEditor(let state) = mgr.tabs(forWorktree: worktreeId).first else {
            Issue.record("Expected commit editor tab")
            return
        }
        #expect(state.currentSha == "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        #expect(state.title == "aaaaaaa original")
    }

    @Test func openCommitEditorReuseDoesNotRegressCurrentSha() {
        let worktreeId = "tabs-manager-commit-editor-no-regress"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()

        let first = mgr.openCommitEditor(
            worktreeId: worktreeId,
            baseRef: "origin/main",
            originalSha: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            currentSha: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            title: "bbbbbbb rewritten"
        )
        let second = mgr.openCommitEditor(
            worktreeId: worktreeId,
            baseRef: "origin/main",
            originalSha: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            currentSha: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            title: "aaaaaaa stale"
        )

        #expect(first.id == second.id)
        guard case .commitEditor(let state) = second else {
            Issue.record("Expected commit editor tab")
            return
        }
        #expect(state.currentSha == "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
        #expect(state.title == "bbbbbbb rewritten")
    }

    @Test func findsCommitEditorByCurrentShaAfterRewrite() {
        let worktreeId = "tabs-manager-commit-editor-current-sha"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()

        let editor = mgr.openCommitEditor(
            worktreeId: worktreeId,
            baseRef: "origin/main",
            originalSha: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            currentSha: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            title: "bbbbbbb updated"
        )
        _ = mgr.openCommitEditor(
            worktreeId: worktreeId,
            baseRef: "origin/main",
            originalSha: "cccccccccccccccccccccccccccccccccccccccc",
            currentSha: "cccccccccccccccccccccccccccccccccccccccc",
            title: "ccccccc other"
        )

        let found = mgr.commitEditorTab(worktreeId: worktreeId, currentSha: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")

        #expect(found?.id == editor.id)
    }

    @Test func updateCommitEditorShasAppliesShaMapToOpenCommitEditors() {
        let worktreeId = "tabs-manager-commit-editor-sha-map"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()

        let target = mgr.openCommitEditor(
            worktreeId: worktreeId,
            baseRef: "origin/main",
            originalSha: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            currentSha: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            title: "bbbbbbb target"
        )
        let descendant = mgr.openCommitEditor(
            worktreeId: worktreeId,
            baseRef: "origin/main",
            originalSha: "cccccccccccccccccccccccccccccccccccccccc",
            currentSha: "dddddddddddddddddddddddddddddddddddddddd",
            title: "ddddddd descendant"
        )

        mgr.updateCommitEditorShas(worktreeId: worktreeId, shaMap: [
            "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb": "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
            "dddddddddddddddddddddddddddddddddddddddd": "ffffffffffffffffffffffffffffffffffffffff"
        ])

        #expect(mgr.commitEditorTab(worktreeId: worktreeId, currentSha: "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee")?.id == target.id)
        #expect(mgr.commitEditorTab(worktreeId: worktreeId, currentSha: "ffffffffffffffffffffffffffffffffffffffff")?.id == descendant.id)
    }

    @Test func trackedCommitUpdateRekeysTabIdentityAndPreservesOrder() throws {
        let worktreeId = "tabs-manager-tracked-commit-update"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let manager = TabsManager()
        let first = manager.appendCommit(worktreeId: worktreeId, sha: "old", title: "Old subject")
        let second = manager.appendTerminal(worktreeId: worktreeId, title: "Other", sessionId: "other")
        let originalID = first.id
        let tracked = try #require(TrackedRevision(
            expression: "HEAD~2", baselineBranch: "feature", resolvedSHA: "old"
        ))

        let followed = manager.updateCommit(worktreeId: worktreeId, tabId: originalID) {
            $0.follow(tracked.resolving(.init(branch: "feature", sha: "new")))
            $0.title = "New subject"
        }
        let followedID = try #require(followed?.id)
        let reopenedOriginal = manager.appendCommit(worktreeId: worktreeId, sha: "old", title: "Old subject")
        let stopped = manager.updateCommit(worktreeId: worktreeId, tabId: followedID) {
            $0.fix(sha: "new")
        }

        #expect(followedID != originalID)
        #expect(reopenedOriginal.id == originalID)
        #expect(stopped?.id == "commit:\(worktreeId):new")
        #expect(manager.tabs(forWorktree: worktreeId).map(\.id) == [
            "commit:\(worktreeId):new",
            second.id,
            originalID,
        ])
        guard case .commit(let state) = manager.tabs(forWorktree: worktreeId)[0] else {
            Issue.record("Expected commit tab")
            return
        }
        #expect(state.revision == .fixed(sha: "new"))
        #expect(state.title == "New subject")
    }

    @Test func trackedCommitRekeyFocusesExistingTrackedDestination() throws {
        let worktreeId = "tabs-manager-tracked-commit-rekey-existing-tracked"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let manager = TabsManager()
        let first = manager.appendCommit(worktreeId: worktreeId, sha: "one", title: "One")
        let second = manager.appendCommit(worktreeId: worktreeId, sha: "two", title: "Two")
        let tracked = try #require(TrackedRevision(
            expression: "HEAD~2", baselineBranch: "feature", resolvedSHA: "tracked-sha"
        ))
        let existing = manager.updateCommit(worktreeId: worktreeId, tabId: first.id) {
            $0.follow(tracked)
        }

        let result = manager.updateCommit(worktreeId: worktreeId, tabId: second.id) {
            $0.follow(tracked)
        }

        #expect(result?.id == existing?.id)
        #expect(manager.tabs(forWorktree: worktreeId).map(\.id) == [try #require(existing?.id)])
        #expect(manager.activeTabId(forWorktree: worktreeId) == existing?.id)
    }

    @Test func trackedCommitRekeyFocusesExistingFixedDestination() throws {
        let worktreeId = "tabs-manager-tracked-commit-rekey-existing-fixed"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let manager = TabsManager()
        let fixed = manager.appendCommit(worktreeId: worktreeId, sha: "target", title: "Target")
        let followedSource = manager.appendCommit(worktreeId: worktreeId, sha: "source", title: "Source")
        let tracked = try #require(TrackedRevision(
            expression: "HEAD", baselineBranch: "feature", resolvedSHA: "target"
        ))
        let followed = manager.updateCommit(worktreeId: worktreeId, tabId: followedSource.id) {
            $0.follow(tracked)
        }

        let result = manager.updateCommit(worktreeId: worktreeId, tabId: try #require(followed?.id)) {
            $0.fix(sha: "target")
        }

        #expect(result?.id == fixed.id)
        #expect(manager.tabs(forWorktree: worktreeId).map(\.id) == [fixed.id])
        #expect(manager.activeTabId(forWorktree: worktreeId) == fixed.id)
    }
}

// MARK: - Pane tree mutations

@MainActor
struct TabsManagerPaneTests {
    @Test func setFocusedLeafUpdatesState() {
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: "wt", title: "t", sessionId: "s1")
        guard case .terminal(let initialState) = tab else {
            Issue.record("expected terminal tab")
            return
        }
        let originalFocus = initialState.focusedLeafId

        // Split the focused leaf so there's a second leaf to focus.
        _ = mgr.splitFocusedLeaf(worktreeId: "wt", tabId: tab.id, axis: .vertical,
                                  newLeafId: "new-leaf", newSessionId: "s2")

        _ = mgr.setFocusedLeaf(worktreeId: "wt", tabId: tab.id, leafId: originalFocus)
        guard let reread = mgr.tabs(forWorktree: "wt").first(where: { $0.id == tab.id }),
              case .terminal(let s) = reread else {
            Issue.record("expected terminal tab in store after setFocusedLeaf")
            return
        }
        #expect(s.focusedLeafId == originalFocus)
    }

    @Test func setFocusedLeafDoesNotImmediatelyPersist() {
        let worktreeId = "tabs-manager-focus-no-immediate-persist-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: worktreeId, title: "t", sessionId: "s1")
        guard case .terminal(let initialState) = tab else {
            Issue.record("expected terminal tab")
            return
        }
        let originalFocus = initialState.focusedLeafId
        _ = mgr.splitFocusedLeaf(
            worktreeId: worktreeId,
            tabId: tab.id,
            axis: .vertical,
            newLeafId: "new-leaf",
            newSessionId: "s2"
        )

        _ = mgr.setFocusedLeaf(worktreeId: worktreeId, tabId: tab.id, leafId: originalFocus)

        guard let current = mgr.tabs(forWorktree: worktreeId).first(where: { $0.id == tab.id }),
              case .terminal(let currentState) = current else {
            Issue.record("expected in-memory terminal tab after setFocusedLeaf")
            return
        }
        #expect(currentState.focusedLeafId == originalFocus)

        let reloaded = TabsManager()
        reloaded.loadAll(worktreeIds: [worktreeId])
        guard let persisted = reloaded.tabs(forWorktree: worktreeId).first(where: { $0.id == tab.id }),
              case .terminal(let persistedState) = persisted else {
            Issue.record("expected persisted terminal tab")
            return
        }
        #expect(persistedState.focusedLeafId == "new-leaf")
    }

    @Test func setFocusedLeafReturnsTabWhenLeafIsAlreadyFocused() {
        let worktreeId = "tabs-manager-refocus-active-leaf-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: worktreeId, title: "t", sessionId: "s1")
        guard case .terminal(let initialState) = tab else {
            Issue.record("expected terminal tab")
            return
        }

        let updated = mgr.setFocusedLeaf(
            worktreeId: worktreeId,
            tabId: tab.id,
            leafId: initialState.focusedLeafId
        )

        guard case .terminal(let updatedState) = updated else {
            Issue.record("expected terminal tab when re-focusing active leaf")
            return
        }
        #expect(updatedState.focusedLeafId == initialState.focusedLeafId)
    }

    @Test func splitFocusedLeafReplacesFocusedLeafWithSplit() {
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: "wt", title: "t", sessionId: "s1")
        let result = mgr.splitFocusedLeaf(
            worktreeId: "wt", tabId: tab.id, axis: .horizontal,
            newLeafId: "new", newSessionId: "s2"
        )
        guard case .terminal(let s) = result,
              case .split(let split) = s.root else {
            Issue.record("expected a split at root")
            return
        }
        #expect(split.axis == .horizontal)
        #expect(split.fraction == 0.5)
        #expect(split.children.count == 2)
        #expect(s.focusedLeafId == "new")
        // Re-read to confirm persistence
        guard let reread = mgr.tabs(forWorktree: "wt").first(where: { $0.id == tab.id }),
              case .terminal(let persisted) = reread,
              case .split(let persistedSplit) = persisted.root else {
            Issue.record("split did not persist into byWorktree")
            return
        }
        #expect(persistedSplit.axis == .horizontal)
        #expect(persistedSplit.children.count == 2)
        #expect(persisted.focusedLeafId == "new")
    }

    @Test func removeFocusedLeafReturnsClosedLeafId() throws {
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: "wt", title: "t", sessionId: "s1")
        _ = mgr.splitFocusedLeaf(
            worktreeId: "wt", tabId: tab.id, axis: .vertical,
            newLeafId: "new", newSessionId: "s2"
        )
        let outcome = try #require(mgr.removeFocusedLeaf(worktreeId: "wt", tabId: tab.id))
        guard case .leafRemoved(let outcomeTab, let closedLeafId) = outcome else {
            Issue.record("expected .leafRemoved")
            return
        }
        // The focused leaf after split is "new" (the new leaf id), so that's what's closed.
        #expect(closedLeafId == "new")
        if case .terminal(let s) = outcomeTab, case .leaf(let l) = s.root {
            #expect(l.sessionId == "s1")
            #expect(s.focusedLeafId == l.id)
        } else {
            Issue.record("expected leaf root after collapse")
        }
        // Re-read to confirm persistence
        guard let reread = mgr.tabs(forWorktree: "wt").first(where: { $0.id == tab.id }),
              case .terminal(let persisted) = reread,
              case .leaf(let persistedLeaf) = persisted.root else {
            Issue.record("collapse did not persist into byWorktree")
            return
        }
        #expect(persistedLeaf.sessionId == "s1")
        #expect(persisted.focusedLeafId == persistedLeaf.id)
    }

    @Test func removeFocusedLeafSignalsLastLeafRemoval() throws {
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: "wt", title: "t", sessionId: "s1")
        // Capture the leaf id before removal (it is a stable UUID, not the session id).
        guard case .terminal(let tabState) = tab, case .leaf(let initialLeaf) = tabState.root else {
            Issue.record("expected single-leaf terminal tab")
            return
        }
        let expectedLeafId = initialLeaf.id
        let outcome = try #require(mgr.removeFocusedLeaf(worktreeId: "wt", tabId: tab.id))
        guard case .tabRemoved(let closedLeafId) = outcome else {
            Issue.record("expected .tabRemoved")
            return
        }
        #expect(closedLeafId == expectedLeafId)
    }

    @Test func removeLeafBySpecificIdCollapsesSibling() throws {
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: "wt", title: "t", sessionId: "s1")
        guard case .terminal(let initial) = tab,
              case .leaf(let originalLeaf) = initial.root else {
            Issue.record("expected single-leaf terminal tab")
            return
        }
        _ = mgr.splitFocusedLeaf(
            worktreeId: "wt", tabId: tab.id, axis: .vertical,
            newLeafId: "new", newSessionId: "s2"
        )
        // Remove the ORIGINAL (non-focused) leaf by id. Focus is currently on "new".
        let outcome = try #require(mgr.removeLeaf(
            worktreeId: "wt", tabId: tab.id, leafId: originalLeaf.id
        ))
        guard case .leafRemoved(let outcomeTab, let closedLeafId) = outcome else {
            Issue.record("expected .leafRemoved")
            return
        }
        #expect(closedLeafId == originalLeaf.id)
        if case .terminal(let s) = outcomeTab, case .leaf(let l) = s.root {
            #expect(l.id == "new")
            #expect(s.focusedLeafId == "new")
        } else {
            Issue.record("expected leaf root after collapse")
        }
    }

    @Test func removeLeafResetsFocusWhenFocusedLeafRemoved() throws {
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: "wt", title: "t", sessionId: "s1")
        guard case .terminal(let initial) = tab,
              case .leaf(let originalLeaf) = initial.root else {
            Issue.record("expected single-leaf terminal tab")
            return
        }
        _ = mgr.splitFocusedLeaf(
            worktreeId: "wt", tabId: tab.id, axis: .vertical,
            newLeafId: "new", newSessionId: "s2"
        )
        // Remove the FOCUSED leaf ("new"). Focus must move to the surviving leaf.
        let outcome = try #require(mgr.removeLeaf(
            worktreeId: "wt", tabId: tab.id, leafId: "new"
        ))
        guard case .leafRemoved(_, let closedLeafId) = outcome else {
            Issue.record("expected .leafRemoved")
            return
        }
        #expect(closedLeafId == "new")
        guard case .terminal(let persisted) = (mgr.tabs(forWorktree: "wt").first(where: { $0.id == tab.id })!),
              case .leaf(let persistedLeaf) = persisted.root else {
            Issue.record("expected single-leaf root")
            return
        }
        #expect(persistedLeaf.id == originalLeaf.id)
        #expect(persisted.focusedLeafId == originalLeaf.id)
    }

    @Test func removeLeafReturnsTabRemovedForLastLeaf() throws {
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: "wt", title: "t", sessionId: "s1")
        guard case .terminal(let initial) = tab,
              case .leaf(let onlyLeaf) = initial.root else {
            Issue.record("expected single-leaf terminal tab")
            return
        }
        let outcome = try #require(mgr.removeLeaf(
            worktreeId: "wt", tabId: tab.id, leafId: onlyLeaf.id
        ))
        guard case .tabRemoved(let closedLeafId) = outcome else {
            Issue.record("expected .tabRemoved")
            return
        }
        #expect(closedLeafId == onlyLeaf.id)
    }

    @Test func removeLeafReturnsNilForUnknownLeaf() {
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: "wt", title: "t", sessionId: "s1")
        let outcome = mgr.removeLeaf(
            worktreeId: "wt", tabId: tab.id, leafId: "nope"
        )
        #expect(outcome == nil)
    }

    @Test func removeLeafReturnsNilForUnknownTab() {
        let mgr = TabsManager()
        let outcome = mgr.removeLeaf(
            worktreeId: "wt", tabId: "ghost-tab", leafId: "any"
        )
        #expect(outcome == nil)
    }

    @Test func removeLeafTwiceIsNoOp() throws {
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: "wt", title: "t", sessionId: "s1")
        _ = mgr.splitFocusedLeaf(
            worktreeId: "wt", tabId: tab.id, axis: .vertical,
            newLeafId: "new", newSessionId: "s2"
        )
        // First removal succeeds.
        let first = try #require(mgr.removeLeaf(
            worktreeId: "wt", tabId: tab.id, leafId: "new"
        ))
        guard case .leafRemoved = first else {
            Issue.record("expected .leafRemoved")
            return
        }
        // Second removal of the same leaf must be a quiet no-op — the
        // process-exit handler relies on this to race manual close.
        let second = mgr.removeLeaf(
            worktreeId: "wt", tabId: tab.id, leafId: "new"
        )
        #expect(second == nil)
    }

    @Test func removeLeafClearsStaleRunScriptMarkerWhenScriptLeafRemoved() throws {
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: "wt", title: "t", sessionId: "s1", runScriptKey: "repo:dev.sh")
        guard case .terminal(let initial) = tab, case .leaf(let scriptLeaf) = initial.root else {
            Issue.record("expected single-leaf terminal tab")
            return
        }
        #expect(initial.runScriptKey == "repo:dev.sh")
        #expect(initial.runScriptLeafId == scriptLeaf.id)
        _ = mgr.splitFocusedLeaf(
            worktreeId: "wt", tabId: tab.id, axis: .vertical,
            newLeafId: "new", newSessionId: "s2"
        )

        // The script's own pane exits/closes; a plain sibling pane survives.
        // The tab must stop reporting as the running script.
        _ = try #require(mgr.removeLeaf(worktreeId: "wt", tabId: tab.id, leafId: scriptLeaf.id))

        let surviving = try #require(mgr.tabs(forWorktree: "wt").first { $0.id == tab.id })
        guard case .terminal(let state) = surviving else {
            Issue.record("expected terminal tab")
            return
        }
        #expect(state.runScriptKey == nil)
        #expect(state.runScriptLeafId == nil)
        #expect(mgr.terminalTab(withRunScriptKey: "repo:dev.sh", worktreeId: "wt") == nil)
    }

    @Test func removeLeafKeepsRunScriptMarkerWhenOtherLeafRemoved() throws {
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: "wt", title: "t", sessionId: "s1", runScriptKey: "repo:dev.sh")
        _ = mgr.splitFocusedLeaf(
            worktreeId: "wt", tabId: tab.id, axis: .vertical,
            newLeafId: "new", newSessionId: "s2"
        )

        // The extra (non-script) pane the user split off is closed instead —
        // the script's own leaf is untouched, so it's still running.
        _ = try #require(mgr.removeLeaf(worktreeId: "wt", tabId: tab.id, leafId: "new"))

        let surviving = try #require(mgr.tabs(forWorktree: "wt").first { $0.id == tab.id })
        guard case .terminal(let state) = surviving else {
            Issue.record("expected terminal tab")
            return
        }
        #expect(state.runScriptKey == "repo:dev.sh")
        #expect(state.runScriptLeafId == "s1")
        #expect(mgr.terminalTab(withRunScriptKey: "repo:dev.sh", worktreeId: "wt")?.id == tab.id)
    }

    @Test func clearRunScriptMarkerLeavesTerminalTabOpen() throws {
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: "wt", title: "t", sessionId: "s1", runScriptKey: "repo:dev.sh")

        let updated = try #require(mgr.clearRunScriptMarker(worktreeId: "wt", tabId: tab.id))

        guard case .terminal(let state) = updated else {
            Issue.record("expected terminal tab")
            return
        }
        #expect(state.runScriptKey == nil)
        #expect(state.runScriptLeafId == nil)
        #expect(mgr.tabs(forWorktree: "wt").contains { $0.id == tab.id })
        #expect(mgr.terminalTab(withRunScriptKey: "repo:dev.sh", worktreeId: "wt") == nil)
    }

    @Test func setSplitFractionClampsBetween0_1And0_9() {
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: "wt", title: "t", sessionId: "s1")
        _ = mgr.splitFocusedLeaf(
            worktreeId: "wt", tabId: tab.id, axis: .vertical,
            newLeafId: "new", newSessionId: "s2"
        )
        guard case .terminal(let s) = (mgr.tabs(forWorktree: "wt").first(where: { $0.id == tab.id })!),
              case .split(let split) = s.root else {
            Issue.record("expected split")
            return
        }

        _ = mgr.setSplitFraction(worktreeId: "wt", tabId: tab.id, splitId: split.id, fraction: 1.5)
        if case .terminal(let s2) = (mgr.tabs(forWorktree: "wt").first(where: { $0.id == tab.id })!),
           case .split(let s2split) = s2.root {
            #expect(s2split.fraction == 0.9)
        }

        _ = mgr.setSplitFraction(worktreeId: "wt", tabId: tab.id, splitId: split.id, fraction: -0.5)
        if case .terminal(let s3) = (mgr.tabs(forWorktree: "wt").first(where: { $0.id == tab.id })!),
           case .split(let s3split) = s3.root {
            #expect(s3split.fraction == 0.1)
        }
    }

    @Test func setLeafCwdUpdatesLastCwd() {
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: "wt", title: "t", sessionId: "s1")
        guard case .terminal(let initialState) = tab else { Issue.record("not terminal")
        return }
        _ = mgr.setLeafCwd(worktreeId: "wt", tabId: tab.id,
                           leafId: initialState.focusedLeafId, cwd: "/Users/test")
        if case .terminal(let s) = (mgr.tabs(forWorktree: "wt").first(where: { $0.id == tab.id })!),
           case .leaf(let l) = s.root {
            #expect(l.lastCwd == "/Users/test")
        }
    }

    @Test func setLeafCwdUpdatesInMemoryWithoutImmediatePersistence() {
        let worktreeId = "tabs-manager-cwd-no-immediate-persist-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: worktreeId, title: "t", sessionId: "s1")
        guard case .terminal(let initialState) = tab else {
            Issue.record("expected terminal tab")
            return
        }

        let updated = mgr.setLeafCwd(
            worktreeId: worktreeId,
            tabId: tab.id,
            leafId: initialState.focusedLeafId,
            cwd: "/Users/test"
        )

        guard case .terminal(let updatedState) = updated,
              case .leaf(let updatedLeaf) = updatedState.root else {
            Issue.record("expected updated terminal tab")
            return
        }
        #expect(updatedLeaf.lastCwd == "/Users/test")

        let reloaded = TabsManager()
        reloaded.loadAll(worktreeIds: [worktreeId])
        guard let persisted = reloaded.tabs(forWorktree: worktreeId).first(where: { $0.id == tab.id }),
              case .terminal(let persistedState) = persisted,
              case .leaf(let persistedLeaf) = persistedState.root else {
            Issue.record("expected persisted terminal tab")
            return
        }
        #expect(persistedLeaf.lastCwd == nil)
    }

    @Test func setLeafCwdIgnoresUnchangedCwd() {
        let worktreeId = "tabs-manager-cwd-unchanged-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: worktreeId, title: "t", sessionId: "s1")
        guard case .terminal(let initialState) = tab else {
            Issue.record("expected terminal tab")
            return
        }

        _ = mgr.setLeafCwd(
            worktreeId: worktreeId,
            tabId: tab.id,
            leafId: initialState.focusedLeafId,
            cwd: "/Users/test"
        )
        let repeated = mgr.setLeafCwd(
            worktreeId: worktreeId,
            tabId: tab.id,
            leafId: initialState.focusedLeafId,
            cwd: "/Users/test"
        )

        #expect(repeated == nil)
    }

    @Test func replaceLeafSessionPreservesLastCwd() {
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: "wt", title: "t", sessionId: "old")
        guard case .terminal(let initial) = tab else { Issue.record("not terminal")
        return }

        // Seed a lastCwd on the leaf via setLeafCwd.
        _ = mgr.setLeafCwd(worktreeId: "wt", tabId: tab.id,
                           leafId: initial.focusedLeafId, cwd: "/tmp/work")

        // Swap the session for that leaf.
        _ = mgr.replaceLeafSession(worktreeId: "wt", tabId: tab.id,
                                   leafId: initial.focusedLeafId, sessionId: "new")

        guard let reread = mgr.tabs(forWorktree: "wt").first(where: { $0.id == tab.id }),
              case .terminal(let s) = reread,
              case .leaf(let l) = s.root else {
            Issue.record("expected single-leaf tab after replaceLeafSession")
            return
        }
        #expect(l.sessionId == "new")
        #expect(l.lastCwd == "/tmp/work",
                "lastCwd should be preserved across session replacement")
    }

    @Test func appendStashDiffCreatesStableReadOnlyPreviewTab() {
        let worktreeId = "wt1"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let stash = GitStash(ref: "stash@{0}", subject: "parser cleanup", relativeTime: "now", sha: "abc")
        let file = GitStashFile(path: "Sources/App.swift", status: "M", add: 2, del: 1)

        let tab = mgr.appendStashDiff(worktreeId: worktreeId, stash: stash, file: file)

        guard case .stashDiff(let state) = tab else {
            Issue.record("Expected stashDiff tab")
            return
        }
        #expect(state.id == "stash-diff:wt1:stash@{0}:abc:Sources/App.swift\u{0}false")
        #expect(state.title == "App.swift @ stash@{0}")
        #expect(state.stash == stash)
        #expect(state.file == file)
    }

    @Test func appendStashDiffIncludesShaInTabIdentity() {
        let worktreeId = "wt1"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId)) }
        let mgr = TabsManager()
        let oldStash = GitStash(ref: "stash@{0}", subject: "old", relativeTime: "1 minute ago", sha: "old-sha")
        let newStash = GitStash(ref: "stash@{0}", subject: "new", relativeTime: "now", sha: "new-sha")
        let file = GitStashFile(path: "Sources/App.swift", status: "M", add: 2, del: 1)

        let oldTab = mgr.appendStashDiff(worktreeId: worktreeId, stash: oldStash, file: file)
        let newTab = mgr.appendStashDiff(worktreeId: worktreeId, stash: newStash, file: file)

        #expect(oldTab.id != newTab.id)
        #expect(mgr.tabs(forWorktree: worktreeId).count == 2)
    }
}

struct TerminalSplitDragStateTests {
    @Test func transientFractionUsesStartFractionAndClampsBounds() {
        var drag = TerminalSplitDragState()

        let first = drag.changed(
            persistedFraction: 0.4,
            translation: 90,
            totalForFraction: 300
        )
        let second = drag.changed(
            persistedFraction: 0.7,
            translation: 180,
            totalForFraction: 300
        )
        let low = drag.changed(
            persistedFraction: 0.7,
            translation: -300,
            totalForFraction: 300
        )
        let committed = drag.ended(fallback: 0.4)

        #expect(first == 0.7)
        #expect(second == 0.9)
        #expect(low == 0.1)
        #expect(committed == 0.1)
        #expect(drag.currentFraction == nil)
    }

    @Test func transientFractionIgnoresInvalidGeometry() {
        var drag = TerminalSplitDragState()

        let fraction = drag.changed(
            persistedFraction: 0.4,
            translation: 30,
            totalForFraction: 0
        )

        #expect(fraction == 0.4)
        #expect(drag.ended(fallback: 0.4) == 0.4)
    }
}

// MARK: - Terminal runtime titles

@MainActor
struct TabsManagerRuntimeTitleTests {
    @Test func setTerminalRuntimeTitleStoresTitle() {
        let mgr = TabsManager()
        mgr.setTerminalRuntimeTitle(leafId: "leaf1", title: "vim foo")
        #expect(mgr.terminalRuntimeTitles["leaf1"] == "vim foo")
    }

    @Test func setTerminalRuntimeTitleIgnoresEmptyTitle() {
        let mgr = TabsManager()
        mgr.setTerminalRuntimeTitle(leafId: "leaf1", title: "vim foo")
        mgr.setTerminalRuntimeTitle(leafId: "leaf1", title: "")
        #expect(mgr.terminalRuntimeTitles["leaf1"] == "vim foo")
    }

    @Test func closingTerminalTabCleansUpRuntimeTitles() {
        let worktreeId = "wt"
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: worktreeId, title: "bash", sessionId: "s1")
        guard case .terminal(let state) = tab else {
            Issue.record("Expected terminal tab")
            return
        }
        let leafId = state.focusedLeafId
        mgr.setTerminalRuntimeTitle(leafId: leafId, title: "vim foo")
        mgr.close(worktreeId: worktreeId, tabId: tab.id)
        #expect(mgr.terminalRuntimeTitles[leafId] == nil)
    }

    @Test func displayTerminalTitleReturnsFocusedLeafTitle() {
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: "wt", title: "bash", sessionId: "s1")
        guard case .terminal(let state) = tab else {
            Issue.record("Expected terminal tab")
            return
        }
        mgr.setTerminalRuntimeTitle(leafId: state.focusedLeafId, title: "vim foo")
        #expect(mgr.displayTerminalTitle(for: tab) == "vim foo")
    }

    @Test func renamedTerminalKeepsItsTitleUntilTheTerminalReportsANewOne() {
        let mgr = TabsManager()
        let tab = mgr.appendTerminal(worktreeId: "wt", title: "bash", sessionId: "s1")
        guard case .terminal(let state) = tab else {
            Issue.record("Expected terminal tab")
            return
        }
        #expect(!mgr.prefersStoredTerminalTitle(for: tab))
        mgr.clearTerminalRuntimeTitles(forLeavesInTabId: tab.id)
        #expect(mgr.prefersStoredTerminalTitle(for: tab))
        mgr.setTerminalRuntimeTitle(leafId: state.focusedLeafId, title: "lazygit")
        #expect(!mgr.prefersStoredTerminalTitle(for: tab))
    }

    @Test func displayTerminalTitleReturnsNilForNonTerminalTab() {
        let mgr = TabsManager()
        let tab = mgr.appendEditor(worktreeId: "wt", title: "README.md", relativePath: "README.md")
        #expect(mgr.displayTerminalTitle(for: tab) == nil)
    }

    @Test func hasLoadedIsFalseBeforeLoadAll() {
        let mgr = TabsManager()
        #expect(mgr.hasLoaded == false)
    }

    @Test func hasLoadedIsTrueAfterLoadAll() {
        let mgr = TabsManager()
        mgr.loadAll(worktreeIds: [])
        #expect(mgr.hasLoaded == true)
    }
}
