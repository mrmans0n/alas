@testable import Alas
import AlasCore
import Foundation
import Testing

struct ArtifactFolderOwnerTests {
    enum Case: CaseIterable {
        case localWorktree, machineWorktree, localCheckout, sshCheckout
    }

    private static let worktree = Worktree(
        id: "member", projectId: "p", name: "Member", branch: "topic",
        path: URL(fileURLWithPath: "/repo/member"), status: .clean, lastActivity: .now
    )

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
        let worktree = Self.worktree
        switch testCase {
        case .localWorktree:
            let owner = ArtifactFolderOwner.resolve(worktree: worktree, projectHost: nil, checkout: nil)
            #expect(owner == ArtifactFolderOwner(owner: .worktree(worktree.id), root: worktree.path))
        case .machineWorktree:
            #expect(ArtifactFolderOwner.resolve(worktree: worktree, projectHost: "devbox", checkout: nil) == nil)
        case .localCheckout:
            let checkout = Self.checkout(.local)
            let owner = ArtifactFolderOwner.resolve(worktree: worktree, projectHost: nil, checkout: checkout)
            #expect(owner == ArtifactFolderOwner(
                owner: .workspaceCheckout(checkout.id, .local),
                root: URL(fileURLWithPath: "/checkout", isDirectory: true)
            ))
        case .sshCheckout:
            let checkout = Self.checkout(.ssh("devbox"))
            #expect(ArtifactFolderOwner.resolve(worktree: worktree, projectHost: nil, checkout: checkout) == nil)
        }
    }
}
