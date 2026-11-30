import AlasCore
import Foundation

extension AppState {
    /// The owner whose artifacts `worktree`'s right pane shows, or nil when slice 2 does not serve it.
    func artifactFolderOwner(for worktree: Worktree) -> ArtifactFolderOwner? {
        ArtifactFolderOwner.resolve(
            worktree: worktree,
            projectHost: projectsManager.projects.first { $0.id == worktree.projectId }?.host,
            checkout: selectedWorkspaceCheckout
        )
    }

    /// The shared monitor for `owner`, created on first use.
    func artifactFolderMonitor(for owner: ArtifactFolderOwner) -> ArtifactFolderMonitor {
        if let monitor = artifactFolderMonitors[owner.ownerKey] { return monitor }
        let monitor = ArtifactFolderMonitor(
            library: host.artifacts.library(forOwnerKey: owner.ownerKey),
            root: owner.root
        )
        artifactFolderMonitors[owner.ownerKey] = monitor
        return monitor
    }
}
