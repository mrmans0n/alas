import AlasCore
import Foundation

extension AppState {
    /// The owner whose artifacts `worktree`'s right pane shows, local or on a Machine, or nil when there is none.
    func artifactFolderOwner(for worktree: Worktree) -> ArtifactFolderOwner? {
        ArtifactFolderOwner.resolve(
            worktree: worktree,
            projectHost: projectsManager.projects.first { $0.id == worktree.projectId }?.host,
            checkout: selectedWorkspaceCheckout
        )
    }

    /// Starts showing `owner`'s folder on one more surface; the first retain creates the monitor.
    func retainArtifactFolder(_ owner: ArtifactFolderOwner) {
        if let monitor = artifactFolderMonitors[owner.ownerKey] {
            monitor.retain()
            return
        }
        let monitor = ArtifactFolderMonitor(
            library: host.artifacts.library(forOwnerKey: owner.ownerKey),
            owner: owner
        )
        artifactFolderMonitors[owner.ownerKey] = monitor
        monitor.retain()
    }

    /// Balances `retainArtifactFolder`. The last release drops the monitor, so owners
    /// viewed once do not keep a watcher for the rest of the run.
    func releaseArtifactFolder(_ owner: ArtifactFolderOwner) {
        guard let monitor = artifactFolderMonitors[owner.ownerKey] else { return }
        monitor.release()
        if !monitor.isRetained { artifactFolderMonitors[owner.ownerKey] = nil }
    }
}
