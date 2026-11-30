import Foundation
import Testing
import UserNotifications
@testable import Alas
@_spi(Testing) @_spi(AppHost) import AlasCore

@MainActor
struct AlasCLICommandRouterTests {
    private func makeFile(_ name: String, contents: String = "x\n") throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-cli-router-\(UUID().uuidString)")
            .appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @Test func resolvesOriginFromCwdWhenSessionMapsToCheckoutStorageKey() async throws {
        let root = try makeFile("repo/a.txt").deletingLastPathComponent()
        let worktree = Worktree(
            id: "member-wt", projectId: "p1", name: "member", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        var opened: [(worktreeId: String, relativePath: String)] = []
        let router = AlasCLICommandRouter(
            host: AlasHost.routerFixture([worktree], sessionWorktree: { _ in "workspace-checkout-storage-key" }),
            openRelativeFile: { relativePath, worktreeId in opened.append((worktreeId, relativePath)) },
            openExternalFile: { _, _ in Issue.record("expected relative open") },
            activateApp: {}
        )

        let response = await router.handle(.init(
            version: 1,
            sessionId: "checkout-leaf",
            cwd: root.path,
            command: .open(paths: [root.appendingPathComponent("a.txt").path])
        ))

        #expect(response == .ok)
        #expect(opened.count == 1)
        #expect(opened.first?.worktreeId == "member-wt")
        #expect(opened.first?.relativePath == "a.txt")
    }

    @Test func notifyRoutesToOriginatingSessionAndWorktree() async throws {
        let root = try makeFile("repo/a.txt").deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let harness = HarnessService()
        var posted: [UNNotificationRequest] = []
        harness.notifications.notificationAdder = { posted.append($0) }
        let router = AlasCLICommandRouter(
            host: AlasHost.routerFixture([worktree], sessionWorktree: { $0 == "acp-1" ? "wt1" : nil }, harness: harness),
            openRelativeFile: { _, _ in },
            openExternalFile: { _, _ in },
            activateApp: {}
        )

        let response = await router.handle(.init(
            version: 1,
            sessionId: "acp-1",
            cwd: nil,
            command: .notify(body: "Blocked", title: "Need input", level: .attention)
        ))

        #expect(response == .ok)
        let content = try #require(posted.first).content
        #expect(content.title == "Need input")
        #expect(content.body == "Blocked")
        #expect(content.userInfo["sessionId"] as? String == "acp-1")
        #expect(content.userInfo["worktreeId"] as? String == "wt1")
        #expect(content.userInfo["sessionOwnerWorktreeId"] as? String == "wt1")
        #expect(harness.activityBySession["acp-1"]?.state == .awaitingInput)
    }

    @Test func checkoutOwnedNotifyDoesNotRequireRepositoryTarget() async throws {
        let checkoutOwner = SessionOwnerID.workspaceCheckout(
            UUID(uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")!,
            .local
        )
        let harness = HarnessService()
        var posted: [UNNotificationRequest] = []
        harness.notifications.notificationAdder = { posted.append($0) }
        let router = AlasCLICommandRouter(
            host: AlasHost.routerFixture([], sessionOwner: { $0 == "checkout-leaf" ? checkoutOwner : nil }, harness: harness),
            openRelativeFile: { _, _ in },
            openExternalFile: { _, _ in },
            activateApp: {}
        )

        let response = await router.handle(.init(
            version: 1,
            sessionId: "checkout-leaf",
            cwd: "/workspace/checkout-root",
            command: .notify(body: "Blocked", title: nil, level: .attention)
        ))

        #expect(response == .ok)
        let content = try #require(posted.first).content
        #expect(content.body == "Blocked")
        #expect(content.userInfo["sessionId"] as? String == "checkout-leaf")
        #expect(content.userInfo["worktreeId"] == nil)
        #expect(content.userInfo["sessionOwnerCheckoutId"] as? String == "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")
    }

    @Test func resolvesOriginFromSymlinkedWorktreeRootCwd() async throws {
        let realRoot = try makeFile("repo/a.txt").deletingLastPathComponent()
        let logicalRoot = realRoot.deletingLastPathComponent().appendingPathComponent("logical-repo")
        try FileManager.default.createSymbolicLink(at: logicalRoot, withDestinationURL: realRoot)
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: realRoot, status: .clean, lastActivity: Date()
        )
        let router = AlasCLICommandRouter(
            host: AlasHost.routerFixture([worktree]),
            openRelativeFile: { _, _ in },
            openExternalFile: { _, _ in },
            activateApp: {}
        )
        // cwd is the symlink pointing at the worktree root (logical $PWD).
        let owned = await router.handle(.init(version: 1, sessionId: nil, cwd: logicalRoot.path, command: .resolve))
        #expect(owned == .ok)
    }

    @Test func resolveCommandReturnsOkWhenCwdOwned() async throws {
        let root = try makeFile("repo/a.txt").deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let router = AlasCLICommandRouter(
            host: AlasHost.routerFixture([worktree]),
            openRelativeFile: { _, _ in },
            openExternalFile: { _, _ in },
            activateApp: {}
        )
        let owned = await router.handle(.init(version: 1, sessionId: nil, cwd: root.path, command: .resolve))
        #expect(owned == .ok)
        let notOwned = await router.handle(.init(version: 1, sessionId: nil, cwd: "/nope", command: .resolve))
        if case .error = notOwned {} else { Issue.record("expected error for unowned cwd") }
    }

    @Test func resolvesExactNestedWorktreeRootOverParentContainingMatch() async throws {
        let root = try makeFile("repo/pkg/tool/file.txt")
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let nestedRoot = root.appendingPathComponent("pkg/tool")
        let parent = Worktree(
            id: "parent", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let nested = Worktree(
            id: "nested", projectId: "p1", name: "tool", branch: "tool",
            path: nestedRoot, status: .clean, lastActivity: Date()
        )
        let router = AlasCLICommandRouter(
            host: AlasHost.routerFixture([parent, nested]),
            openRelativeFile: { _, _ in },
            openExternalFile: { _, _ in },
            activateApp: {}
        )

        // cwd is exactly the nested worktree's root, which is also strictly
        // inside the parent's tree. The nested worktree, not the parent, must
        // be treated as the origin.
        let response = await router.handle(.init(
            version: 1, sessionId: nil, cwd: nestedRoot.path, command: .worktree(.list)
        ))

        guard case .text(let rows) = response else {
            Issue.record("expected text response, got \(response)")
            return
        }
        let currentRows = rows.filter { $0.hasPrefix("*") }
        #expect(currentRows.count == 1)
        #expect(currentRows.first?.contains(nestedRoot.path) == true)
    }

    @Test func opensNestedWorktreeFileInMostSpecificVisibleWorktree() async throws {
        let root = try makeFile("repo/packages/tool/file.txt")
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let nestedRoot = root.appendingPathComponent("packages/tool")
        let parent = Worktree(
            id: "parent", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let nested = Worktree(
            id: "nested", projectId: "p1", name: "tool", branch: "tool",
            path: nestedRoot, status: .clean, lastActivity: Date()
        )
        var opened: [(worktreeId: String, relativePath: String)] = []

        let router = AlasCLICommandRouter(
            host: AlasHost.routerFixture([parent, nested], sessionWorktree: { _ in "parent" }),
            openRelativeFile: { relativePath, worktreeId in opened.append((worktreeId, relativePath)) },
            openExternalFile: { _, _ in Issue.record("expected relative open") },
            activateApp: {}
        )

        let response = await router.handle(.init(version: 1, sessionId: "s1", cwd: nil, command: .open(paths: [nestedRoot.appendingPathComponent("file.txt").path])))

        #expect(response == .ok)
        #expect(opened.count == 1)
        #expect(opened[0].worktreeId == "nested")
        #expect(opened[0].relativePath == "file.txt")
    }

    @Test func opensSymlinkedLogicalWorktreePathByRelativePath() async throws {
        let realRoot = try makeFile("repo/Sources/App.swift")
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let logicalRoot = realRoot.deletingLastPathComponent().appendingPathComponent("logical-repo")
        try FileManager.default.createSymbolicLink(at: logicalRoot, withDestinationURL: realRoot)
        let logicalFile = logicalRoot.appendingPathComponent("Sources/App.swift")
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: realRoot, status: .clean, lastActivity: Date()
        )
        var opened: [(worktreeId: String, relativePath: String)] = []

        let router = AlasCLICommandRouter(
            host: AlasHost.routerFixture([worktree], sessionWorktree: { _ in "wt1" }),
            openRelativeFile: { relativePath, worktreeId in opened.append((worktreeId, relativePath)) },
            openExternalFile: { _, _ in Issue.record("expected relative open") },
            activateApp: {}
        )

        let response = await router.handle(.init(version: 1, sessionId: "s1", cwd: nil, command: .open(paths: [logicalFile.path])))

        #expect(response == .ok)
        #expect(opened.count == 1)
        #expect(opened[0].worktreeId == "wt1")
        #expect(opened[0].relativePath == "Sources/App.swift")
    }

    @Test func opensCaseVariantWorktreePathByRelativePathOnCaseInsensitiveVolumes() async throws {
        let realRoot = try makeFile("repo/Sources/App.swift")
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let caseVariantRoot = realRoot.deletingLastPathComponent().appendingPathComponent(realRoot.lastPathComponent.uppercased())
        let caseVariantFile = caseVariantRoot.appendingPathComponent("Sources/App.swift")
        guard FileManager.default.fileExists(atPath: caseVariantFile.path) else {
            return
        }
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: realRoot, status: .clean, lastActivity: Date()
        )
        var opened: [(worktreeId: String, relativePath: String)] = []

        let router = AlasCLICommandRouter(
            host: AlasHost.routerFixture([worktree], sessionWorktree: { _ in "wt1" }),
            openRelativeFile: { relativePath, worktreeId in opened.append((worktreeId, relativePath)) },
            openExternalFile: { _, _ in Issue.record("expected relative open") },
            activateApp: {}
        )

        let response = await router.handle(.init(version: 1, sessionId: "s1", cwd: nil, command: .open(paths: [caseVariantFile.path])))

        #expect(response == .ok)
        #expect(opened.count == 1)
        #expect(opened[0].worktreeId == "wt1")
        #expect(opened[0].relativePath == "Sources/App.swift")
    }

    @Test func rejectsUnsafePrefixMatch() async throws {
        let repo = try makeFile("repo/a.txt").deletingLastPathComponent()
        let sibling = repo.deletingLastPathComponent().appendingPathComponent(repo.lastPathComponent + "-copy")
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        let siblingFile = sibling.appendingPathComponent("a.txt")
        try "x\n".write(to: siblingFile, atomically: true, encoding: .utf8)
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: repo, status: .clean, lastActivity: Date()
        )
        var externalCount = 0

        let router = AlasCLICommandRouter(
            host: AlasHost.routerFixture([worktree], sessionWorktree: { _ in "wt1" }),
            openRelativeFile: { _, _ in Issue.record("must not treat sibling as in-worktree") },
            openExternalFile: { _, _ in externalCount += 1 },
            activateApp: {}
        )

        let response = await router.handle(.init(version: 1, sessionId: "s1", cwd: nil, command: .open(paths: [siblingFile.path])))

        #expect(response == .ok)
        #expect(externalCount == 1)
    }

    @Test func returnsCombinedErrorForMissingFilesAndDirectoriesInOneRequest() async throws {
        let root = try makeFile("repo/a.txt").deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let missingPath = root.appendingPathComponent("missing.txt").path

        let router = AlasCLICommandRouter(
            host: AlasHost.routerFixture([worktree], sessionWorktree: { _ in "wt1" }),
            openRelativeFile: { _, _ in Issue.record("expected no opens") },
            openExternalFile: { _, _ in Issue.record("expected no opens") },
            activateApp: { Issue.record("expected no activation") }
        )

        let response = await router.handle(.init(version: 1, sessionId: "s1", cwd: nil, command: .open(paths: [missingPath, root.path])))

        guard case .error(let message) = response else {
            Issue.record("expected combined error")
            return
        }
        #expect(message.contains("\(missingPath) does not exist."))
        #expect(message.contains("\(root.path) is a directory."))
    }

    @Test func activatesOnceForMultiFileRequest() async throws {
        let first = try makeFile("repo/a.txt")
        let root = first.deletingLastPathComponent()
        let second = root.appendingPathComponent("b.txt")
        try "x\n".write(to: second, atomically: true, encoding: .utf8)
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        var activationCount = 0

        let router = AlasCLICommandRouter(
            host: AlasHost.routerFixture([worktree], sessionWorktree: { _ in "wt1" }),
            openRelativeFile: { _, _ in },
            openExternalFile: { _, _ in },
            activateApp: { activationCount += 1 }
        )

        let response = await router.handle(.init(version: 1, sessionId: "s1", cwd: nil, command: .open(paths: [first.path, second.path])))

        #expect(response == .ok)
        #expect(activationCount == 1)
    }

    @Test func listsCurrentProjectWorktrees() async throws {
        let current = Self.worktree(branch: "main", path: "/tmp/repo", projectId: "p1")
        let other = Self.worktree(branch: "feature/review", path: "/tmp/review", projectId: "p1")
        let differentProject = Self.worktree(branch: "main", path: "/tmp/other", projectId: "p2")
        let router = Self.router(origin: current, visibleWorktrees: [current, other, differentProject])

        let response = await router.handle(.init(version: 1, sessionId: "s1", cwd: nil, command: .worktree(.list)))

        #expect(response == .text(AlasCLIWorktreeResolver.rows(worktrees: [current, other], currentWorktreeId: current.id)))
    }

    @Test func listsTheWholeLinkedGroupWithEachMachinesHost() async throws {
        let current = Self.worktree(branch: "main", path: "/tmp/repo", projectId: "p1")
        let remote = Self.worktree(branch: "feature/remote", path: RemotePath.virtual(host: "devbox", realPath: "/srv/remote"), projectId: "r1")
        let differentProject = Self.worktree(branch: "main", path: "/tmp/other", projectId: "p2")
        let router = Self.router(origin: current, visibleWorktrees: [current, remote, differentProject], linked: ["r1": "p1"])

        let response = await router.handle(.init(version: 1, sessionId: "s1", cwd: nil, command: .worktree(.list)))

        #expect(response == .text([
            "* main              /tmp/repo",
            "  feature/remote    devbox:/srv/remote",
        ]))
    }

    @Test func switchPrefersTheCallersOwnMachineWithinALinkedGroup() async throws {
        let localMain = Self.worktree(branch: "main", path: "/tmp/repo", projectId: "p1")
        let remoteMain = Self.worktree(branch: "main", path: RemotePath.virtual(host: "devbox", realPath: "/srv/repo"), projectId: "r1")
        let current = Self.worktree(branch: "feature/remote", path: RemotePath.virtual(host: "devbox", realPath: "/srv/feature"), projectId: "r1")
        let router = Self.router(origin: current, visibleWorktrees: [localMain, remoteMain, current], linked: ["r1": "p1"])

        let response = await router.handle(.init(version: 1, sessionId: "s1", cwd: nil, command: .worktree(.switch(target: "main"))))

        #expect(response == .ok)
    }

    @Test(arguments: [
        (fromRemote: false, host: "devbox", target: "devbox:/srv/repo"),
        (fromRemote: false, host: "user@2001:db8::1", target: "user@2001:db8::1:/srv/repo"),
        (fromRemote: true, host: "devbox", target: ":/tmp/repo"),
    ])
    func switchTakesAListedMachineQualifiedPath(fromRemote: Bool, host: String, target: String) async throws {
        let localMain = Self.worktree(branch: "main", path: "/tmp/repo", projectId: "p1")
        let remoteMain = Self.worktree(branch: "main", path: RemotePath.virtual(host: host, realPath: "/srv/repo"), projectId: "r1")
        let origin = fromRemote ? remoteMain : localMain
        let router = Self.router(origin: origin, visibleWorktrees: [localMain, remoteMain], linked: ["r1": "p1"])

        let list = await router.handle(.init(version: 1, sessionId: "s1", cwd: nil, command: .worktree(.list)))
        guard case .text(let rows) = list else {
            Issue.record("expected rows, got \(list)")
            return
        }
        #expect(rows.contains { $0.hasSuffix(target) })
        let response = await router.handle(.init(version: 1, sessionId: "s1", cwd: nil, command: .worktree(.switch(target: target))))

        #expect(response == .ok)
    }

    @Test func returnsWorktreeResolutionErrors() async throws {
        let current = Self.worktree(branch: "main", path: "/tmp/repo", projectId: "p1")
        let first = Self.worktree(branch: "feature/a", path: "/tmp/a", projectId: "p1")
        let second = Self.worktree(branch: "feature/b", path: "/tmp/b", projectId: "p1")
        let router = Self.router(origin: current, visibleWorktrees: [current, first, second])

        let missing = await router.handle(.init(version: 1, sessionId: "s1", cwd: nil, command: .worktree(.switch(target: "missing"))))
        let ambiguous = await router.handle(.init(version: 1, sessionId: "s1", cwd: nil, command: .worktree(.delete(target: "feature", force: false, keepBranch: false))))

        #expect(missing == .error("unknown worktree \"missing\""))
        #expect(ambiguous == .error("ambiguous worktree \"feature\"; matches: feature/a, feature/b"))
    }

    @Test func reviewCommandsHonorWorktreeOverride() async throws {
        let current = Self.worktree(branch: "main", path: "/tmp/repo", projectId: "p1")
        let sibling = Self.worktree(branch: "feature-x", path: "/tmp/repo-feature-x", projectId: "p1")
        var localReviewedIn: Worktree?
        var targetReviewedIn: Worktree?
        var reviewedTarget: String?
        var reviewCaller: HostCaller?
        let router = Self.router(
            origin: current,
            visibleWorktrees: [current, sibling],
            openReviewChanges: { localReviewedIn = $0 },
            openReview: { worktree, target, caller in
                targetReviewedIn = worktree
                reviewedTarget = target
                reviewCaller = caller
                return .ok
            }
        )

        let local = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.localChanges(worktree: "feature-x"))
        ))
        _ = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.target("main..HEAD", worktree: "feature-x"))
        ))

        if case .error(let message) = local { Issue.record("unexpected error: \(message)") }
        #expect(localReviewedIn?.branch == "feature-x")
        #expect(targetReviewedIn?.branch == "feature-x")
        #expect(reviewedTarget == "main..HEAD")
        // Opened as the session that asked, not as an unaffiliated CLI call.
        #expect(reviewCaller == .session(id: "s1"))
    }

    @Test func reviewWithUnknownWorktreeOverrideErrors() async throws {
        let current = Self.worktree(branch: "main", path: "/tmp/repo", projectId: "p1")
        let router = Self.router(
            origin: current,
            visibleWorktrees: [current]
        )

        let response = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.localChanges(worktree: "nope"))
        ))

        guard case .error(let message) = response else {
            Issue.record("expected error")
            return
        }
        #expect(message.contains("unknown worktree"))
    }

    private func makeDraftComment(
        id: String,
        worktreeID: String,
        state: ReviewDraftCommentState = .active
    ) -> ReviewDraftComment {
        ReviewDraftComment(
            id: id,
            sessionID: .localChanges(
                worktreeID: worktreeID,
                worktreePath: URL(fileURLWithPath: "/repo"),
                scope: .all
            ),
            fileID: DiffReviewFileID(namespace: "review", path: "a.swift"),
            path: "a.swift",
            originalPath: nil,
            side: .new,
            startLine: 5,
            endLine: nil,
            selectedText: nil,
            bodyMarkdown: "look at this",
            state: state,
            createdAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 1)
        )
    }

    @Test func reviewCommentWireDTODescribesNonLineAnchors() {
        var fileComment = makeDraftComment(id: "file", worktreeID: "wt1")
        fileComment.anchor = .file
        var imageComment = makeDraftComment(id: "image", worktreeID: "wt1")
        imageComment.anchor = .image(side: .new, normalizedX: 0.625, normalizedY: 0.25)

        let file = ReviewCommentWireDTO(fileComment)
        let image = ReviewCommentWireDTO(imageComment)

        #expect(file.anchorKind == "file")
        #expect(file.startLine == nil)
        #expect(image.anchorKind == "image")
        #expect(image.xPercent == 62.5)
        #expect(image.yPercent == 25)
    }

    private func makeReviewRouter(
        worktree: Worktree,
        store: ReviewDraftCommentStore,
        sessionStore: ReviewSessionStore? = nil,
        onChange: @escaping () -> Void = {},
        gitStatus: @escaping @MainActor (URL) async throws -> [ChangedFile] = { _ in [] },
        providerReviewOriginalPath: @escaping (ReviewDraftSessionID, String) async -> String? = { _, _ in nil },
        visibleWorktrees: [Worktree]? = nil
    ) -> AlasCLICommandRouter {
        AlasCLICommandRouter(
            // The origin is still the session's worktree when it is hidden.
            host: AlasHost.routerFixture(
                visibleWorktrees ?? [worktree],
                hidden: (visibleWorktrees ?? [worktree]).contains { $0.id == worktree.id } ? [] : [worktree],
                sessionWorktree: { $0 == "s1" ? worktree.id : nil },
                reviews: .init(
                    drafts: store,
                    sessions: sessionStore ?? ReviewSessionStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")),
                    gitStatus: gitStatus, originalPath: providerReviewOriginalPath, changed: onChange
                )
            ),
            openRelativeFile: { _, _ in },
            openExternalFile: { _, _ in },
            activateApp: {}
        )
    }

    @Test func listsActiveReviewCommentsForTheOriginWorktree() async throws {
        let root = try makeFile("repo/a.swift").deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("drafts.json")
        let store = ReviewDraftCommentStore(url: storeURL)
        try store.save(makeDraftComment(id: "mine", worktreeID: "wt1"))
        try store.save(makeDraftComment(id: "resolved", worktreeID: "wt1", state: .resolved))
        try store.save(makeDraftComment(id: "other", worktreeID: "wt2"))

        let router = makeReviewRouter(worktree: worktree, store: store)
        let response = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.comments(sessionID: nil, state: .active))
        ))

        guard case .text(let lines) = response, let line = lines.first else {
            Issue.record("expected .text response, got \(response)")
            return
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let decoded = try decoder.decode([ReviewCommentWireDTO].self, from: Data(line.utf8))
        #expect(decoded.map(\.id) == ["mine"])
        #expect(decoded[0].author.kind == "user")
        #expect(decoded[0].state == "active")

        let all = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.comments(sessionID: nil, state: .all))
        ))
        guard case .text(let allLines) = all, let allLine = allLines.first else {
            Issue.record("expected .text response")
            return
        }
        let allDecoded = try decoder.decode([ReviewCommentWireDTO].self, from: Data(allLine.utf8))
        #expect(Set(allDecoded.map(\.id)) == ["mine", "resolved"])
    }

    @Test func reviewCommentsIgnoresAnExplicitSessionIDFromAnotherWorktree() async throws {
        let root = try makeFile("repo/a.swift").deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("drafts.json")
        let store = ReviewDraftCommentStore(url: storeURL)
        let foreignComment = makeDraftComment(id: "foreign", worktreeID: "wt2")
        try store.save(foreignComment)

        let router = makeReviewRouter(worktree: worktree, store: store)
        let response = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.comments(sessionID: foreignComment.sessionID.rawValue, state: .all))
        ))

        guard case .text(let lines) = response, let line = lines.first else {
            Issue.record("expected .text response, got \(response)")
            return
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let decoded = try decoder.decode([ReviewCommentWireDTO].self, from: Data(line.utf8))
        #expect(decoded.isEmpty)
    }

    @Test func reviewCommentsAcceptsAnExplicitSessionIDFromASiblingWorktreeInTheSameProject() async throws {
        let root = try makeFile("repo/a.swift").deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let sibling = Worktree(
            id: "wt2", projectId: "p1", name: "feature", branch: "feature",
            path: URL(fileURLWithPath: "/tmp/sibling-repo"), status: .clean, lastActivity: Date()
        )
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("drafts.json")
        let store = ReviewDraftCommentStore(url: storeURL)
        let siblingComment = makeDraftComment(id: "sibling-comment", worktreeID: "wt2")
        try store.save(siblingComment)

        let router = makeReviewRouter(worktree: worktree, store: store, visibleWorktrees: [worktree, sibling])
        let response = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.comments(sessionID: siblingComment.sessionID.rawValue, state: .all))
        ))

        guard case .text(let lines) = response, let line = lines.first else {
            Issue.record("expected .text response, got \(response)")
            return
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let decoded = try decoder.decode([ReviewCommentWireDTO].self, from: Data(line.utf8))
        #expect(decoded.map(\.id) == ["sibling-comment"])
    }

    @Test func commentAddResolvesPathAgainstTheSiblingWorktreeForASiblingSession() async throws {
        let originRoot = try makeFile("origin/a.swift").deletingLastPathComponent()
        let siblingRoot = try makeFile("sibling/a.swift").deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: originRoot, status: .clean, lastActivity: Date()
        )
        let sibling = Worktree(
            id: "wt2", projectId: "p1", name: "feature", branch: "feature",
            path: siblingRoot, status: .clean, lastActivity: Date()
        )
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("drafts.json")
        let store = ReviewDraftCommentStore(url: storeURL)
        let session = ReviewDraftSessionID.localChanges(worktreeID: "wt2", worktreePath: siblingRoot, scope: .all)

        let router = makeReviewRouter(
            worktree: worktree, store: store,
            gitStatus: { _ in
                [ChangedFile(path: "a.swift", status: "M", stage: .unstaged, add: 1, del: 0, renameFrom: nil)]
            },
            visibleWorktrees: [worktree, sibling]
        )
        let response = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.commentAdd(
                path: siblingRoot.appendingPathComponent("a.swift").path,
                startLine: 4, endLine: nil, side: nil,
                body: "sibling comment", sessionID: session.rawValue
            ))
        ))

        guard case .text(let lines) = response, lines.count == 2 else {
            Issue.record("expected two-line text response, got \(response)")
            return
        }
        #expect(lines[1].contains("comment_id"))
        let saved = try store.load(sessionID: session)
        #expect(saved.count == 1)
        #expect(saved[0].path == "a.swift")
        #expect(saved[0].fileID == DiffReviewFileID(namespace: "unstaged", path: "a.swift"))
    }

    /// Regression test: the CLI (`alas review comment`) always absolutizes a
    /// relative `path` against the calling terminal's own cwd, regardless of
    /// which worktree the review session actually targets. When a session was
    /// opened against a sibling worktree via `--worktree`, but the comment is
    /// later filed from a terminal still rooted in `origin`, the path the CLI
    /// hands Swift is absolute and rooted in `origin`, not the sibling — even
    /// though the user typed an ordinary relative path. Recovering that
    /// relative form by relativizing against `origin` instead (once the
    /// primary attempt against the sibling fails) must still succeed.
    @Test func commentAddRecoversARelativePathWhenTheAbsolutizedPathIsRootedInTheOriginWorktree() async throws {
        let originRoot = try makeFile("origin/a.swift").deletingLastPathComponent()
        let siblingRoot = try makeFile("sibling/a.swift").deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: originRoot, status: .clean, lastActivity: Date()
        )
        let sibling = Worktree(
            id: "wt2", projectId: "p1", name: "feature", branch: "feature",
            path: siblingRoot, status: .clean, lastActivity: Date()
        )
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("drafts.json")
        let store = ReviewDraftCommentStore(url: storeURL)
        let session = ReviewDraftSessionID.localChanges(worktreeID: "wt2", worktreePath: siblingRoot, scope: .all)

        let router = makeReviewRouter(
            worktree: worktree, store: store,
            gitStatus: { _ in
                [ChangedFile(path: "Sources/Foo.swift", status: "M", stage: .unstaged, add: 1, del: 0, renameFrom: nil)]
            },
            visibleWorktrees: [worktree, sibling]
        )
        // Simulates exactly what the CLI parser produces: it absolutizes the
        // bare relative path "Sources/Foo.swift" against the caller's cwd
        // (`origin`), even though `sessionID` targets the sibling session.
        let response = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.commentAdd(
                path: originRoot.appendingPathComponent("Sources/Foo.swift").path,
                startLine: 10, endLine: nil, side: nil,
                body: "recovered path comment", sessionID: session.rawValue
            ))
        ))

        guard case .text(let lines) = response, lines.count == 2 else {
            Issue.record("expected two-line text response, got \(response)")
            return
        }
        #expect(lines[1].contains("comment_id"))
        let saved = try store.load(sessionID: session)
        #expect(saved.count == 1)
        #expect(saved[0].path == "Sources/Foo.swift")
    }

    @Test func reviewFinishSucceedsForASiblingWorktreeSession() async throws {
        let root = try makeFile("repo/a.swift").deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let siblingRoot = URL(fileURLWithPath: "/tmp/sibling-repo")
        let sibling = Worktree(
            id: "wt2", projectId: "p1", name: "feature", branch: "feature",
            path: siblingRoot, status: .clean, lastActivity: Date()
        )
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let sessionStore = ReviewSessionStore(url: directory.appendingPathComponent("sessions.json"))
        let target = ReviewSessionTarget.localChanges(worktreeID: "wt2", repositoryPath: siblingRoot, scope: .all)
        try sessionStore.save(ReviewSessionRecord(
            id: target.id,
            target: target,
            createdAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 1)
        ))
        var changed = 0

        let router = makeReviewRouter(
            worktree: worktree,
            store: ReviewDraftCommentStore(url: directory.appendingPathComponent("drafts.json")),
            sessionStore: sessionStore,
            onChange: { changed += 1 },
            visibleWorktrees: [worktree, sibling]
        )

        let response = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.finish(
                sessionID: target.draftSessionID.rawValue,
                verdict: .approve,
                summary: ""
            ))
        ))

        #expect(response == .ok)
        #expect(changed == 1)
        let record = try #require(try sessionStore.load(id: target.id))
        #expect(record.status == .reviewed)
        #expect(record.verdict?.verdict == .approve)
    }

    /// Regression test: `origin` can be a worktree the user has hidden for
    /// this project, which `visibleWorktrees()` (and thus `projectWorktrees`)
    /// excludes — but the CLI still resolves `origin` itself directly via
    /// `sessionId`/`cwd`, independent of visibility. A plain review session
    /// with no `--worktree` override, opened and used from that same hidden
    /// worktree, must keep resolving even though `origin` is absent from
    /// `projectWorktrees`.
    @Test func reviewFinishSucceedsForASessionOwnedByAHiddenOriginWorktree() async throws {
        let root = try makeFile("repo/a.swift").deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        var changed = 0

        // `origin` ("wt1") is deliberately absent from `visibleWorktrees`,
        // simulating a worktree hidden for this project — `projectWorktrees`
        // built from it is empty.
        let router = makeReviewRouter(
            worktree: worktree,
            store: ReviewDraftCommentStore(url: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
                .appendingPathComponent("drafts.json")),
            onChange: { changed += 1 },
            visibleWorktrees: []
        )

        let sessionID = ReviewDraftSessionID.localChanges(worktreeID: "wt1", worktreePath: root, scope: .all)
        let response = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.finish(
                sessionID: sessionID.rawValue,
                verdict: .approve,
                summary: ""
            ))
        ))

        #expect(response == .ok)
        #expect(changed == 1)
    }

    @Test func commentAddFilesAgentCommentIntoLocalChangesSession() async throws {
        let root = try makeFile("repo/a.swift").deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("drafts.json")
        let store = ReviewDraftCommentStore(url: storeURL)

        let router = makeReviewRouter(
            worktree: worktree, store: store,
            gitStatus: { _ in
                [ChangedFile(path: "a.swift", status: "M", stage: .unstaged, add: 1, del: 0, renameFrom: nil)]
            }
        )
        let response = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.commentAdd(
                path: "a.swift", startLine: 4, endLine: nil, side: nil, body: "add a guard", sessionID: nil
            ))
        ))

        guard case .text(let lines) = response, lines.count == 2 else {
            Issue.record("expected two-line text response, got \(response)")
            return
        }
        #expect(lines[1].contains("comment_id"))
        let expectedSession = ReviewDraftSessionID.localChanges(
            worktreeID: "wt1", worktreePath: root, scope: .all
        )
        let saved = try store.load(sessionID: expectedSession)
        #expect(saved.count == 1)
        #expect(saved[0].effectiveAuthor.isAgent)
        #expect(saved[0].path == "a.swift")
        #expect(saved[0].side == .new)
        #expect(saved[0].startLine == 4)
        #expect(saved[0].fileID == DiffReviewFileID(namespace: "unstaged", path: "a.swift"))
    }

    @Test func commentAddStampsOriginalPathForProviderReviewRenamedFile() async throws {
        let root = try makeFile("repo/Sources/New.swift").deletingLastPathComponent().deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("drafts.json")
        let store = ReviewDraftCommentStore(url: storeURL)
        let session = ReviewDraftSessionID.reviewRequest(
            worktreeID: "wt1", provider: .gitlab, host: "gitlab.com", repositorySlug: "group/repo", number: 42
        )
        var resolverCalls: [(ReviewDraftSessionID, String)] = []

        let router = makeReviewRouter(
            worktree: worktree, store: store,
            providerReviewOriginalPath: { sessionID, path in
                resolverCalls.append((sessionID, path))
                return path == "Sources/New.swift" ? "Sources/Old.swift" : nil
            }
        )
        let response = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.commentAdd(
                path: "Sources/New.swift", startLine: 3, endLine: nil, side: nil,
                body: "renamed file comment", sessionID: session.rawValue
            ))
        ))

        guard case .text = response else {
            Issue.record("expected .text response, got \(response)")
            return
        }
        #expect(resolverCalls.count == 1)
        #expect(resolverCalls.first?.1 == "Sources/New.swift")
        let saved = try store.load(sessionID: session)
        #expect(saved.count == 1)
        #expect(saved[0].originalPath == "Sources/Old.swift")
    }

    @Test func commentAddDoesNotResolveOriginalPathForGitHubReview() async throws {
        let root = try makeFile("repo/Sources/New.swift").deletingLastPathComponent().deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("drafts.json")
        let store = ReviewDraftCommentStore(url: storeURL)
        let session = ReviewDraftSessionID.reviewRequest(
            worktreeID: "wt1", provider: .github, host: "github.com", repositorySlug: "org/repo", number: 7
        )
        var resolverCalled = false

        let router = makeReviewRouter(
            worktree: worktree, store: store,
            providerReviewOriginalPath: { _, _ in
                resolverCalled = true
                return "Sources/Old.swift"
            }
        )
        _ = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.commentAdd(
                path: "Sources/New.swift", startLine: 3, endLine: nil, side: nil,
                body: "github comment", sessionID: session.rawValue
            ))
        ))

        // GitHub publishing ignores originalPath, so the resolver (which loads
        // the provider diff) must not run for a GitHub review.
        #expect(!resolverCalled)
        let saved = try store.load(sessionID: session)
        #expect(saved.count == 1)
        #expect(saved[0].originalPath == nil)
    }

    /// Local-changes comments land in the namespace the review surface reads:
    /// an `.all` session prefers unstaged when the path is both staged and
    /// unstaged, while a staged-only session honors its scope.
    @Test(arguments: [
        (ReviewDraftLocalChangesScope.all, "unstaged"),
        (ReviewDraftLocalChangesScope.staged, "staged"),
    ])
    func commentAddPicksNamespaceForPartiallyStagedPath(scope: ReviewDraftLocalChangesScope, expectedNamespace: String) async throws {
        let root = try makeFile("repo/a.swift").deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("drafts.json")
        let store = ReviewDraftCommentStore(url: storeURL)
        let session = ReviewDraftSessionID.localChanges(worktreeID: "wt1", worktreePath: root, scope: scope)

        let router = makeReviewRouter(
            worktree: worktree, store: store,
            gitStatus: { _ in
                [
                    ChangedFile(path: "a.swift", status: "M", stage: .staged, add: 1, del: 0, renameFrom: nil),
                    ChangedFile(path: "a.swift", status: "M", stage: .unstaged, add: 1, del: 0, renameFrom: nil),
                ]
            }
        )
        _ = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.commentAdd(
                path: "a.swift", startLine: 4, endLine: nil, side: nil, body: "add a guard",
                sessionID: session.rawValue
            ))
        ))

        let saved = try store.load(sessionID: session)
        #expect(saved.first?.fileID == DiffReviewFileID(namespace: expectedNamespace, path: "a.swift"))
    }

    @Test func commentAddRejectsPathOutsideAStagedOnlySessionScope() async throws {
        let root = try makeFile("repo/a.swift").deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("drafts.json")
        let store = ReviewDraftCommentStore(url: storeURL)
        let stagedSession = ReviewDraftSessionID.localChanges(worktreeID: "wt1", worktreePath: root, scope: .staged)

        let router = makeReviewRouter(
            worktree: worktree, store: store,
            gitStatus: { _ in
                [ChangedFile(path: "a.swift", status: "M", stage: .unstaged, add: 1, del: 0, renameFrom: nil)]
            }
        )
        let response = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.commentAdd(
                path: "a.swift", startLine: 4, endLine: nil, side: nil, body: "add a guard",
                sessionID: stagedSession.rawValue
            ))
        ))

        guard case .error(let message) = response else {
            Issue.record("expected error, got \(response)")
            return
        }
        #expect(message.contains("no staged changes found"))
        #expect(try store.load(sessionID: stagedSession).isEmpty)
    }

    @Test func commentAddRejectsPathWithNoLocalChanges() async throws {
        let root = try makeFile("repo/a.swift").deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("drafts.json")
        let store = ReviewDraftCommentStore(url: storeURL)

        let router = makeReviewRouter(worktree: worktree, store: store, gitStatus: { _ in [] })
        let response = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.commentAdd(
                path: "a.swift", startLine: 4, endLine: nil, side: nil, body: "add a guard", sessionID: nil
            ))
        ))

        guard case .error(let message) = response else {
            Issue.record("expected error, got \(response)")
            return
        }
        #expect(message.contains("no local changes found"))
        #expect(try store.load(sessionID: .localChanges(worktreeID: "wt1", worktreePath: root, scope: .all)).isEmpty)
    }

    @Test func commentAddRejectsAnAbsolutePathOutsideTheWorktree() async throws {
        let root = try makeFile("repo/a.swift").deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("drafts.json")
        let store = ReviewDraftCommentStore(url: storeURL)
        // A session kind that doesn't need a git-status lookup to resolve
        // its namespace, so an out-of-worktree path can't slip through by
        // virtue of the local-changes git-status check happening to reject
        // it for an unrelated reason.
        let target = ReviewSessionTarget.commit(
            worktreeID: "wt1", repositoryPath: root, sha: "abc123", title: "Review abc123"
        )

        let router = makeReviewRouter(worktree: worktree, store: store)
        let response = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.commentAdd(
                path: "/tmp/some-other-repo/foo.swift", startLine: 1, endLine: nil, side: nil,
                body: "add a guard", sessionID: target.draftSessionID.rawValue
            ))
        ))

        guard case .error(let message) = response else {
            Issue.record("expected error, got \(response)")
            return
        }
        #expect(message.contains("inside the worktree"))
        #expect(try store.load(sessionID: target.draftSessionID).isEmpty)
    }

    @Test func worktreeRelativePathNormalizesAlreadyRelativePaths() {
        #expect(ReviewsAPI.worktreeRelativePath("./Sources/App.swift", worktreeRoot: URL(fileURLWithPath: "/repo")) == "Sources/App.swift")
        #expect(ReviewsAPI.worktreeRelativePath("Sources/../Sources/App.swift", worktreeRoot: URL(fileURLWithPath: "/repo")) == "Sources/App.swift")
        #expect(ReviewsAPI.worktreeRelativePath("Sources//App.swift", worktreeRoot: URL(fileURLWithPath: "/repo")) == "Sources/App.swift")
        #expect(ReviewsAPI.worktreeRelativePath("a.swift", worktreeRoot: URL(fileURLWithPath: "/repo")) == "a.swift")
        // A leading `..` can't climb above the (already worktree-relative)
        // root — it's dropped rather than followed.
        #expect(ReviewsAPI.worktreeRelativePath("../a.swift", worktreeRoot: URL(fileURLWithPath: "/repo")) == "a.swift")
    }

    @Test func worktreeRelativePathResolvesCaseVariantRootOnACaseInsensitiveVolume() throws {
        // On the default case-insensitive-but-case-preserving macOS volume,
        // a case-variant of the tracked root's name (e.g. the shell's $PWD
        // differs only in casing) refers to the identical directory. A
        // string-prefix check can't see that; file identity can.
        let realRoot = try makeFile("case-repo/Sources/App.swift")
            .deletingLastPathComponent().deletingLastPathComponent()
        let variantRoot = realRoot.deletingLastPathComponent()
            .appendingPathComponent(realRoot.lastPathComponent.uppercased())
        let variantPath = variantRoot.appendingPathComponent("Sources/App.swift").path

        #expect(
            ReviewsAPI.worktreeRelativePath(variantPath, worktreeRoot: realRoot)
                == "Sources/App.swift"
        )
    }

    @Test func worktreeRelativePathResolvesSymlinkedRootAgainstTheRealWorktreePath() throws {
        // resolvingSymlinksInPath() needs the file to actually exist to
        // resolve the intermediate symlink, matching the real scenario:
        // agents comment on files that exist in the working tree.
        let realRoot = try makeFile("repo/Sources/App.swift").deletingLastPathComponent().deletingLastPathComponent()
        let logicalRoot = realRoot.deletingLastPathComponent().appendingPathComponent("logical-repo")
        try FileManager.default.createSymbolicLink(at: logicalRoot, withDestinationURL: realRoot)

        // The CLI absolutizes against the caller's logical $PWD, which
        // preserves the symlink the user cd'd through.
        let pathUnderSymlink = logicalRoot.appendingPathComponent("Sources/App.swift").path

        #expect(
            ReviewsAPI.worktreeRelativePath(pathUnderSymlink, worktreeRoot: realRoot)
                == "Sources/App.swift"
        )
    }

    @Test func commentAddRejectsSessionIDFromAnotherWorktree() async throws {
        let root = try makeFile("repo/a.swift").deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("drafts.json")
        let store = ReviewDraftCommentStore(url: storeURL)
        let foreignSession = ReviewDraftSessionID.localChanges(
            worktreeID: "wt2", worktreePath: URL(fileURLWithPath: "/other-repo"), scope: .all
        )

        let router = makeReviewRouter(worktree: worktree, store: store)
        let response = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.commentAdd(
                path: "a.swift", startLine: 4, endLine: nil, side: nil, body: "sneaky",
                sessionID: foreignSession.rawValue
            ))
        ))

        guard case .error(let message) = response else {
            Issue.record("expected error, got \(response)")
            return
        }
        #expect(message.contains("unknown review session id"))
        #expect(try store.load(sessionID: foreignSession).isEmpty)
    }

    @Test func reviewFinishRejectsChangeRequestWithoutSummary() async throws {
        let root = try makeFile("repo/a.swift").deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let sessionStore = ReviewSessionStore(
            url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        )
        let router = makeReviewRouter(
            worktree: worktree,
            store: ReviewDraftCommentStore(
                url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
            ),
            sessionStore: sessionStore
        )

        let response = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.finish(sessionID: nil, verdict: .requestChanges, summary: "  "))
        ))

        #expect(response == .error("request_changes requires a non-empty summary"))
        let target = ReviewSessionTarget.localChanges(worktreeID: "wt1", repositoryPath: root, scope: .all)
        #expect(try sessionStore.load(id: target.id) == nil)
    }

    @Test func replyAppendsAgentReplyAndNotifies() async throws {
        let root = try makeFile("repo/a.swift").deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("drafts.json")
        let store = ReviewDraftCommentStore(url: storeURL)
        try store.save(makeDraftComment(id: "c1", worktreeID: "wt1"))
        var changed = 0

        let router = makeReviewRouter(worktree: worktree, store: store, onChange: { changed += 1 })
        let response = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.reply(commentID: "c1", body: "on it"))
        ))

        #expect(response == .ok)
        #expect(changed == 1)
        let comment = try #require(try store.find(commentID: "c1"))
        #expect(comment.allReplies.count == 1)
        #expect(comment.allReplies[0].bodyMarkdown == "on it")
        #expect(comment.allReplies[0].author.isAgent)
    }

    @Test func resolveSetsStateProvenanceAndAddressesHandoffs() async throws {
        let root = try makeFile("repo/a.swift").deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = ReviewDraftCommentStore(url: dir.appendingPathComponent("drafts.json"))
        let sessionStore = ReviewSessionStore(url: dir.appendingPathComponent("sessions.json"))
        let comment = makeDraftComment(id: "c1", worktreeID: "wt1")
        try store.save(comment)
        let target = ReviewSessionTarget.localChanges(
            worktreeID: "wt1",
            repositoryPath: URL(fileURLWithPath: "/repo"),
            scope: .all
        )
        try sessionStore.save(ReviewSessionRecord(
            id: target.id,
            target: target,
            status: .sent,
            handoffs: [ReviewFeedbackHandoff(
                id: "h1",
                sessionID: target.id,
                commentIDs: ["c1"],
                target: .newChat(agentID: "claude", title: "New chat"),
                createdAt: Date(timeIntervalSince1970: 1),
                promptRevision: "rev",
                status: .sent
            )],
            createdAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 1)
        ))

        let router = makeReviewRouter(worktree: worktree, store: store, sessionStore: sessionStore)
        let response = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.resolve(commentID: "c1", reply: "fixed in abc123", reopen: false))
        ))

        #expect(response == .ok)
        let updated = try #require(try store.find(commentID: "c1"))
        #expect(updated.state == .resolved)
        #expect(updated.resolvedBy?.isAgent == true)
        #expect(updated.allReplies.map(\.bodyMarkdown) == ["fixed in abc123"])
        let record = try #require(try sessionStore.load(id: target.id))
        #expect(record.status == .addressed)
        #expect(record.handoffs.map(\.status) == [.addressed])
    }

    @Test func reopeningAResolvedCommentDemotesAnAddressedHandoff() async throws {
        let root = try makeFile("repo/a.swift").deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = ReviewDraftCommentStore(url: dir.appendingPathComponent("drafts.json"))
        let sessionStore = ReviewSessionStore(url: dir.appendingPathComponent("sessions.json"))
        var comment = makeDraftComment(id: "c1", worktreeID: "wt1", state: .resolved)
        comment.resolvedBy = .agent(name: "Agent")
        try store.save(comment)
        let target = ReviewSessionTarget.localChanges(
            worktreeID: "wt1",
            repositoryPath: URL(fileURLWithPath: "/repo"),
            scope: .all
        )
        try sessionStore.save(ReviewSessionRecord(
            id: target.id,
            target: target,
            status: .addressed,
            handoffs: [ReviewFeedbackHandoff(
                id: "h1",
                sessionID: target.id,
                commentIDs: ["c1"],
                target: .newChat(agentID: "claude", title: "New chat"),
                createdAt: Date(timeIntervalSince1970: 1),
                promptRevision: "rev",
                status: .addressed
            )],
            createdAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 1)
        ))

        let router = makeReviewRouter(worktree: worktree, store: store, sessionStore: sessionStore)
        let response = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.resolve(commentID: "c1", reply: nil, reopen: true))
        ))

        #expect(response == .ok)
        let updated = try #require(try store.find(commentID: "c1"))
        #expect(updated.state == .active)
        #expect(updated.resolvedBy == nil)
        let record = try #require(try sessionStore.load(id: target.id))
        #expect(record.status == .sent)
        #expect(record.handoffs.map(\.status) == [.sent])
    }

    private struct FailingReviewSessionPersistenceStore: PersistenceStoreProtocol {
        struct Failure: Error {}
        func write<T: Encodable>(_ value: T, to url: URL) throws { throw Failure() }
        func readIfExists<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? { throw Failure() }
    }

    @Test func resolveSucceedsAndNotifiesEvenWhenHandoffRecomputationFails() async throws {
        let root = try makeFile("repo/a.swift").deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = ReviewDraftCommentStore(url: dir.appendingPathComponent("drafts.json"))
        try store.save(makeDraftComment(id: "c1", worktreeID: "wt1"))
        let brokenSessionStore = ReviewSessionStore(
            store: FailingReviewSessionPersistenceStore(),
            url: dir.appendingPathComponent("sessions.json")
        )
        var changed = 0

        let router = makeReviewRouter(
            worktree: worktree, store: store, sessionStore: brokenSessionStore, onChange: { changed += 1 }
        )
        let response = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.resolve(commentID: "c1", reply: "fixed", reopen: false))
        ))

        #expect(response == .ok)
        #expect(changed == 1)
        let updated = try #require(try store.find(commentID: "c1"))
        #expect(updated.state == .resolved)
        #expect(updated.allReplies.map(\.bodyMarkdown) == ["fixed"])
    }

    @Test func mutationsRejectCommentsFromOtherWorktrees() async throws {
        let root = try makeFile("repo/a.swift").deletingLastPathComponent()
        let worktree = Worktree(
            id: "wt1", projectId: "p1", name: "main", branch: "main",
            path: root, status: .clean, lastActivity: Date()
        )
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("drafts.json")
        let store = ReviewDraftCommentStore(url: storeURL)
        try store.save(makeDraftComment(id: "foreign", worktreeID: "wt2"))

        let router = makeReviewRouter(worktree: worktree, store: store)
        let response = await router.handle(.init(
            version: 1, sessionId: "s1", cwd: nil,
            command: .review(.resolve(commentID: "foreign", reply: nil, reopen: false))
        ))

        guard case .error(let message) = response else {
            Issue.record("expected error, got \(response)")
            return
        }
        #expect(message.contains("unknown review comment id"))
    }

    @Test func sessionCommandsRequireAnOriginatingACPSession() async throws {
        let worktree = Self.worktree(branch: "main", path: "/tmp/repo", projectId: "p1")
        let router = AlasCLICommandRouter(
            host: AlasHost.routerFixture([worktree], sessionWorktree: { $0 == "terminal-1" ? worktree.id : nil }),
            openRelativeFile: { _, _ in },
            openExternalFile: { _, _ in },
            activateApp: {}
        )

        let terminal = await router.handle(.init(
            version: 1, sessionId: "terminal-1", cwd: nil, command: .sessionList
        ))
        let directory = await router.handle(.init(
            version: 1, sessionId: nil, cwd: worktree.path.path, command: .sessionList
        ))

        let discovery = await router.handle(.init(
            version: 1, sessionId: "terminal-1", cwd: worktree.path.path, command: .agentList(worktree: nil)
        ))

        #expect(terminal == .error("session commands require an originating ACP session"))
        #expect(directory == .error("session commands require an originating ACP session"))
        #expect(discovery == .error("session commands require an originating ACP session"))
    }

    /// The tool name an agent sees, with a command the CLI would send for it.
    private nonisolated static let peerChildRemovedCommands: [(tool: String, command: AlasCLIRequest.Command)] = [
        ("session_new", .sessionNew(prompt: "x", agentID: nil, worktree: .current)),
        ("session_wait", .sessionAction(.wait(.init(targetSessionIds: ["s"])))),
        ("session_interrupt", .sessionAction(.interrupt(targetSessionId: "s"))),
        ("computer_click", .computer(.init(action: .click, windowID: 1, ref: "e1"))),
        ("vm_status", .vmStatus(vm: nil)),
        ("preview_list", .preview(.init(action: .list))),
        ("open", .open(paths: ["a.txt"])),
        ("worktree_new", .worktree(.new(branch: "b", base: nil))),
        ("worktree_delete", .worktree(.delete(target: "b", force: false, keepBranch: false))),
        ("worktree_switch", .worktree(.switch(target: "b"))),
        ("workspace_list", .workspace(.list)),
    ]

    /// A store that cannot say whose session this is proves nothing, and these
    /// tools are the ones a paired Mac's child may never reach.
    @Test func routerRefusesARemovedToolWhenItCannotTellWhoIsAsking() async throws {
        let worktree = Self.worktree(branch: "main", path: "/tmp/repo", projectId: "p1")
        // A directory, which no store can open.
        let unreadable = FileManager.default.temporaryDirectory.appendingPathComponent("router-peer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: unreadable, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: unreadable) }
        let router = AlasCLICommandRouter(
            host: AlasHost.routerFixture(
                [worktree], sessionWorktree: { _ in worktree.id },
                orchestrationPersistence: ACPOrchestrationPersistence(path: unreadable.path)
            ),
            openRelativeFile: { _, _ in },
            openExternalFile: { _, _ in },
            workspaceCommand: { _, _ in .ok },
            activateApp: {}
        )

        let response = await router.handle(.init(version: 1, sessionId: "anyone", cwd: worktree.path.path, command: .workspace(.list)))

        #expect(response == .error("workspace_list is not available: Alas could not check whether this session was delegated from another machine."))
    }

    @Test(arguments: peerChildRemovedCommands.map(\.tool))
    func routerRefusesRemovedToolsFromPeerChild(tool: String) async throws {
        let command = try #require(Self.peerChildRemovedCommands.first { $0.tool == tool }).command
        let worktree = Self.worktree(branch: "main", path: "/tmp/repo", projectId: "p1")
        let persistence = ACPOrchestrationPersistence(
            path: FileManager.default.temporaryDirectory.appendingPathComponent("router-peer-\(UUID().uuidString).sqlite").path
        )
        for (child, parent) in [("peer-child", ACPPeerParent.sentinel(serverId: "mac-1")), ("local-child", "parent")] {
            try await persistence.insert(.init(
                childSessionId: child, parentSessionId: parent, projectId: "p1",
                parentWorktreeId: worktree.id, childWorktreeId: worktree.id, agentId: "codex",
                worktreeRequest: .current(worktreeId: worktree.id), pendingInitialPrompt: nil,
                phase: .ready, failureMessage: nil, createdAt: 1, updatedAt: 1
            ))
        }
        var workspaceCalls = 0
        let router = AlasCLICommandRouter(
            host: AlasHost.routerFixture(
                [worktree], sessionWorktree: { _ in worktree.id }, orchestrationPersistence: persistence
            ),
            openRelativeFile: { _, _ in },
            openExternalFile: { _, _ in },
            workspaceCommand: { _, _ in workspaceCalls += 1
            return .ok },
            activateApp: {}
        )

        let refused = await router.handle(.init(version: 1, sessionId: "peer-child", cwd: worktree.path.path, command: command))

        #expect(refused == .error("\(tool) is not available to a session delegated from another machine."))
        // Another delegated child is not subject to the table.
        let local = await router.handle(.init(version: 1, sessionId: "local-child", cwd: worktree.path.path, command: .workspace(.list)))
        #expect(local == .ok)
        #expect(workspaceCalls == 1)
    }

    @Test func workspaceCommandsRouteWithoutImplicitRepositoryFocus() async throws {
        let checkoutID = UUID()
        let memberID = UUID()
        var commands: [AlasCLIRequest.WorkspaceCommand] = []
        var callers: [HostCaller] = []
        let worktree = Self.worktree(branch: "main", path: "/tmp/repo", projectId: "p1")
        let router = AlasCLICommandRouter(
            host: AlasHost.routerFixture([worktree], sessionWorktree: { $0 == "s1" ? worktree.id : nil }),
            openRelativeFile: { _, _ in },
            openExternalFile: { _, _ in },
            workspaceCommand: { command, caller in
                commands.append(command)
                callers.append(caller)
                return .text([#"{"version":1}"#])
            },
            activateApp: {}
        )

        let list = await router.handle(.init(version: 1, sessionId: nil, cwd: "/outside", command: .workspace(.list)))
        let focus = await router.handle(.init(version: 1, sessionId: "s1", cwd: "/outside", command: .workspace(.focus(checkoutID: checkoutID, memberID: memberID))))

        #expect(list == .text([#"{"version":1}"#]))
        #expect(focus == .text([#"{"version":1}"#]))
        #expect(commands == [.list, .focus(checkoutID: checkoutID, memberID: memberID)])
        // Each command acts as its own caller: a session's focus is the session's.
        #expect(callers == [.cli, .session(id: "s1")])
    }

    @Test(arguments: [ACPVisualAid.Presentation.embedded, .card])
    func visualShowReplyIsJSONNamingTheResolvedPresentation(presentation: ACPVisualAid.Presentation) throws {
        let id = UUID()
        let reply = AlasCLICommandRouter.visualShowReply(id: id, presentation: presentation)

        let object = try #require(JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: String])
        #expect(object == ["visual_id": id.uuidString, "presentation": presentation.rawValue])
    }

    @Test func visualShowRequiresAnACPSession() async {
        let worktree = Self.worktree(branch: "main", path: "/tmp/repo", projectId: "p1")
        let router = AlasCLICommandRouter(
            host: AlasHost.routerFixture([worktree], sessionWorktree: { $0 == "terminal-1" ? worktree.id : nil }),
            openRelativeFile: { _, _ in },
            openExternalFile: { _, _ in },
            activateApp: {}
        )
        let command = AlasCLIRequest.Command.visualShow(title: "T", html: "<p>", question: nil, presentation: nil)

        let terminal = await router.handle(.init(version: 1, sessionId: "terminal-1", cwd: nil, command: command))
        let directory = await router.handle(.init(version: 1, sessionId: nil, cwd: worktree.path.path, command: command))

        #expect(terminal == .error("visual_show is only available to ACP agent sessions"))
        #expect(directory == .error("visual_show is only available to ACP agent sessions"))
    }

    /// A router whose `terminal-1` session belongs to a worktree in a fresh temp directory,
    /// with its artifact stores in another.
    private static func artifactRouter() throws -> (router: AlasCLICommandRouter, folder: URL) {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("alas-artifacts-\(UUID().uuidString)")
        let root = scratch.appendingPathComponent("repo")
        let folder = root.appendingPathComponent(".alas/artifacts")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let worktree = Self.worktree(branch: "main", path: root.resolvingSymlinksInPath().path, projectId: "p1")
        let host = AlasHost.routerFixture([worktree], sessionWorktree: { $0 == "terminal-1" ? worktree.id : nil })
        host.coreContext.artifactsRoot = scratch.appendingPathComponent("store")
        let router = AlasCLICommandRouter(
            host: host, openRelativeFile: { _, _ in }, openExternalFile: { _, _ in }, activateApp: {})
        return (router, folder)
    }

    @Test func aTerminalSessionPublishesWithoutATranscriptRow() async throws {
        let (router, folder) = try Self.artifactRouter()
        try "<title>Status</title><p>ok</p>".write(
            to: folder.appendingPathComponent("status.html"), atomically: true, encoding: .utf8)
        let request = AlasCLIRequest(
            version: 1, sessionId: "terminal-1", cwd: nil,
            command: .artifactPublish(path: "status.html", title: nil, note: nil))

        let first = try Self.publishReply(await router.handle(request))
        let second = try Self.publishReply(await router.handle(request))

        #expect(first["version"] as? Int == 1)
        #expect(first["unchanged"] as? Bool == false)
        #expect(first["path"] as? String == "status.html")
        #expect(first["kind"] as? String == "html")
        #expect(second["version"] as? Int == 1)
        #expect(second["unchanged"] as? Bool == true)
    }

    @Test("artifact_publish answers with its error code", arguments: [
        ("terminal-1", "missing.html", "not_found: "),
        ("terminal-1", "../x", "outside_artifacts_folder: "),
        (nil, "status.html", "artifact_publish needs an Alas session"),
    ] as [(String?, String, String)])
    func artifactPublishReportsItsErrorCode(sessionId: String?, path: String, expected: String) async throws {
        let (router, _) = try Self.artifactRouter()

        let response = await router.handle(.init(
            version: 1, sessionId: sessionId, cwd: nil, command: .artifactPublish(path: path, title: nil, note: nil)))

        guard case .error(let message) = response else {
            Issue.record("expected an error, got \(response)")
            return
        }
        #expect(message.hasPrefix(expected))
    }

    private static func publishReply(_ response: AlasCLIResponse) throws -> [String: Any] {
        guard case .text(let lines) = response, lines.count == 1 else {
            Issue.record("expected one line of text, got \(response)")
            return [:]
        }
        return try #require(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
    }

    private static func router(
        origin: Worktree,
        visibleWorktrees: [Worktree],
        linked: [String: String] = [:],
        openReviewChanges: @escaping (Worktree) -> Void = { _ in },
        openReview: @escaping (Worktree, String, HostCaller) async -> AlasCLIResponse = { _, _, _ in .ok }
    ) -> AlasCLICommandRouter {
        AlasCLICommandRouter(
            host: AlasHost.routerFixture(visibleWorktrees, linked: linked, sessionWorktree: { $0 == "s1" ? origin.id : nil }),
            openRelativeFile: { _, _ in Issue.record("expected no relative file open") },
            openExternalFile: { _, _ in Issue.record("expected no external file open") },
            openReviewChanges: openReviewChanges,
            openReview: openReview,
            activateApp: {}
        )
    }

    private static func worktree(branch: String, path: String, projectId: String) -> Worktree {
        Worktree(
            id: Worktree.makeId(path: URL(fileURLWithPath: path)),
            projectId: projectId,
            name: branch,
            branch: branch,
            path: URL(fileURLWithPath: path),
            status: .clean,
            lastActivity: Date()
        )
    }
}

extension AlasHost {
    /// A host listing `worktrees` and keeping `hidden` unlisted, whose
    /// terminal sessions belong to the worktree `sessionWorktree` names or
    /// the owner `sessionOwner` names.
    static func routerFixture(
        _ worktrees: [Worktree],
        hidden: [Worktree] = [],
        linked: [String: String] = [:],
        sessionWorktree: @escaping (String) -> String? = { _ in nil },
        sessionOwner: @escaping (String) -> SessionOwnerID? = { _ in nil },
        harness: HarnessService = HarnessService(),
        reviews: RouterReviews = RouterReviews(),
        sessionManagers: [SessionOwnerID: ACPSessionManager] = [:],
        checkouts: [WorkspaceCheckout] = [],
        orchestrationPersistence: ACPOrchestrationPersistence = ACPOrchestrationPersistence()
    ) -> AlasHost {
        let projects = ProjectsManager(persistedProjects: Set((worktrees + hidden).map(\.projectId)).sorted().map {
            var project = ProjectConfig(id: $0, name: $0, path: "/tmp/alas-router-\($0)", color: "blue", addedAt: .distantPast)
            if let primary = linked[$0] {
                project.host = "devbox"
                project.linkedProjectId = primary
            }
            return project
        })
        (worktrees + hidden).forEach(projects.insertOptimisticWorktree)
        for worktree in hidden {
            projects.setWorktreeHidden(projectId: worktree.projectId, path: worktree.path, hidden: true)
        }
        let terminals = RouterTerminals(reviews: reviews, checkouts: checkouts) { sessionOwner($0) ?? sessionWorktree($0).map(SessionOwnerID.worktree) }
        let core = AlasCoreContext(
            projects: projects, runHistoryStore: nil, environment: terminals, harness: harness,
            orchestrationPersistence: orchestrationPersistence,
            reviewDrafts: reviews.drafts, reviewSessions: reviews.sessions
        )
        core.reviewGitStatus = reviews.gitStatus
        core.sessionManagers = sessionManagers
        terminals.reviewChanges = core.reviewCommentChanges.observe(reviews.changed)
        return AlasHost(core: core)
    }
}

/// The review stores and hooks a router test reads and watches.
struct RouterReviews {
    var drafts = ReviewDraftCommentStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("alas-router-\(UUID().uuidString)/drafts.json"))
    var sessions = ReviewSessionStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("alas-router-\(UUID().uuidString).json"))
    var gitStatus: @MainActor (URL) async throws -> [ChangedFile] = { _ in [] }
    var originalPath: (ReviewDraftSessionID, String) async -> String? = { _, _ in nil }
    var changed: () -> Void = {}
}

/// Terminal sessions and review hooks a router test stands in for.
private final class RouterTerminals: AlasHostEnvironment {
    let owner: (String) -> SessionOwnerID?
    let reviews: RouterReviews
    let checkouts: [WorkspaceCheckout]
    var reviewChanges: ChangeSubscription?
    init(reviews: RouterReviews, checkouts: [WorkspaceCheckout], _ owner: @escaping (String) -> SessionOwnerID?) {
        self.reviews = reviews
        self.checkouts = checkouts
        self.owner = owner
    }
    func terminalSessionOwner(_ sessionID: String) -> SessionOwnerID? { owner(sessionID) }
    func workspaceCheckout(id: UUID) -> WorkspaceCheckout? { checkouts.first { $0.id == id } }
    func providerReviewOriginalPath(_ session: ReviewDraftSessionID, path: String, in core: AlasCoreContext) async -> String? {
        await reviews.originalPath(session, path)
    }
}
