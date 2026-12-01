@testable import Alas
import AlasCore
import Foundation
import Testing

struct ArtifactFolderOwnerTests {
    enum Case: CaseIterable {
        case localWorktree, machineWorktree, localCheckout, sshCheckout
    }

    private static func worktree(path: String) -> Worktree {
        Worktree(
            id: "member", projectId: "p", name: "Member", branch: "topic",
            path: URL(fileURLWithPath: path), status: .clean, lastActivity: .now
        )
    }

    private static func checkout(_ location: ExecutionLocation) -> WorkspaceCheckout {
        WorkspaceCheckout(
            workspaceID: nil,
            fallbackWorkspaceName: "Workspace",
            executionLocation: location,
            branch: "topic",
            rootPath: "/checkout",
            members: []
        )
    }

    @Test(arguments: Case.allCases)
    func resolvesTheOwnerTheTranscriptUses(_ testCase: Case) {
        let worktree = Self.worktree(path: "/repo/member")
        switch testCase {
        case .localWorktree:
            let owner = ArtifactFolderOwner.resolve(worktree: worktree, projectHost: nil, checkout: nil)
            #expect(owner == ArtifactFolderOwner(owner: .worktree(worktree.id), root: worktree.path))
            #expect(owner?.isOnMachine == false)
        case .machineWorktree:
            let worktree = Self.worktree(path: "/.alas-remote/devbox/repo/member")
            let owner = ArtifactFolderOwner.resolve(worktree: worktree, projectHost: "devbox", checkout: nil)
            #expect(owner == ArtifactFolderOwner(owner: .worktree(worktree.id), root: worktree.path))
            #expect(owner?.remoteFolder?.host == "devbox")
            #expect(owner?.remoteFolder?.folder == "/.alas-remote/devbox/repo/member/.alas/artifacts")
        case .localCheckout:
            let checkout = Self.checkout(.local)
            let owner = ArtifactFolderOwner.resolve(worktree: worktree, projectHost: nil, checkout: checkout)
            #expect(owner == ArtifactFolderOwner(
                owner: .workspaceCheckout(checkout.id, .local),
                root: URL(fileURLWithPath: "/checkout", isDirectory: true)
            ))
            #expect(owner?.isOnMachine == false)
        case .sshCheckout:
            let checkout = Self.checkout(.ssh("devbox"))
            let owner = ArtifactFolderOwner.resolve(worktree: worktree, projectHost: nil, checkout: checkout)
            #expect(owner == ArtifactFolderOwner(
                owner: .workspaceCheckout(checkout.id, .ssh("devbox")),
                root: URL(fileURLWithPath: "/.alas-remote/devbox/checkout", isDirectory: true)
            ))
            #expect(owner?.remoteFolder?.host == "devbox")
            #expect(owner?.remoteFolder?.folder == "/.alas-remote/devbox/checkout/.alas/artifacts")
        }
    }

    /// A Machine owner whose root Alas cannot address over SSH has no artifacts surface.
    @Test func aMachineOwnerWithoutAnAddressableRootHasNone() {
        let unvirtualized = Self.worktree(path: "/repo/member")
        #expect(ArtifactFolderOwner.resolve(worktree: unvirtualized, projectHost: "devbox", checkout: nil) == nil)
        let badHost = Self.checkout(.ssh("-oProxyCommand=x"))
        #expect(ArtifactFolderOwner.resolve(worktree: unvirtualized, projectHost: nil, checkout: badHost) == nil)
    }
}
