import AlasCore
import Foundation

/// The Session Owner whose artifacts a worktree's right pane shows, and its root.
struct ArtifactFolderOwner: Equatable {
    let owner: SessionOwnerID
    let root: URL
    var ownerKey: String { owner.storageKey }
    var folder: URL { ArtifactPathPolicy.folder(ownerRoot: root) }

    /// Nil for owners slice 2 does not serve: a worktree on a Machine, or a checkout that is not local.
    /// A checkout wins over the worktree, as in `ACPTabView`: shared sessions publish into the checkout's store.
    static func resolve(worktree: Worktree, projectHost: String?, checkout: WorkspaceCheckout?) -> ArtifactFolderOwner? {
        if let checkout {
            guard checkout.executionLocation == .local else { return nil }
            return ArtifactFolderOwner(
                owner: .workspaceCheckout(checkout.id, checkout.executionLocation),
                root: URL(fileURLWithPath: checkout.rootPath, isDirectory: true)
            )
        }
        guard projectHost == nil else { return nil }
        return ArtifactFolderOwner(owner: .worktree(worktree.id), root: worktree.path)
    }
}

/// One watcher per owner, shared by every visible artifact surface.
/// Watches the owner root rather than the folder so `.alas/artifacts` being created is seen.
@MainActor final class ArtifactFolderMonitor {
    private let library: ArtifactLibrary
    private let root: URL
    private let watcher: WorktreeWatcher
    private var retainCount = 0
    var isRetained: Bool { retainCount > 0 }

    init(library: ArtifactLibrary, root: URL) {
        self.library = library
        self.root = root
        watcher = WorktreeWatcher(path: root, watchesGitDir: false)
        watcher.onChange = { [library] in
            Task { await library.refreshFolder() }
        }
    }

    /// The first retain attaches the folder, refreshes it and starts the watcher.
    func retain() {
        retainCount += 1
        guard retainCount == 1 else { return }
        let folder = ArtifactPathPolicy.folder(ownerRoot: root)
        if library.folderURL == folder {
            // Attached before: catch up on what changed while nothing watched.
            Task { [library] in await library.refreshFolder() }
        } else {
            // A first attach refreshes by itself.
            library.attachFolder(folder)
        }
        watcher.start()
    }

    /// The last release stops the watcher.
    func release() {
        guard retainCount > 0 else { return }
        retainCount -= 1
        if retainCount == 0 { watcher.stop() }
    }
}
