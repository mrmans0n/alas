import AlasCore
import Foundation

/// The Session Owner whose artifacts a worktree's right pane shows, and its root.
struct ArtifactFolderOwner: Equatable {
    let owner: SessionOwnerID
    /// A virtual `RemotePath` for an owner on a Machine.
    let root: URL
    var ownerKey: String { owner.storageKey }
    var folder: URL { ArtifactPathPolicy.folder(ownerRoot: root) }
    /// The folder over SSH, for an owner on a Machine: listed there and never
    /// watched; its files have no Trash and no Finder.
    var remoteFolder: RemoteArtifactFolder? { RemoteArtifactFolder(virtualFolder: folder.standardizedFileURL.path) }
    var isOnMachine: Bool { remoteFolder != nil }

    /// A checkout wins over the worktree, as in `ACPTabView`: shared sessions publish into the checkout's store.
    /// Nil for an owner on a Machine Alas cannot address: an SSH checkout whose host is not a valid
    /// ssh host, or a Machine worktree whose path is not virtual.
    static func resolve(worktree: Worktree, projectHost: String?, checkout: WorkspaceCheckout?) -> ArtifactFolderOwner? {
        if let checkout {
            let root = checkout.inAppWorktreePath(checkout.rootPath)
            let owner = ArtifactFolderOwner(
                owner: .workspaceCheckout(checkout.id, checkout.executionLocation),
                root: URL(fileURLWithPath: root, isDirectory: true)
            )
            return owner.isOnMachine == (checkout.executionLocation.sshHost != nil) ? owner : nil
        }
        let owner = ArtifactFolderOwner(owner: .worktree(worktree.id), root: worktree.path)
        return owner.isOnMachine == (projectHost != nil) ? owner : nil
    }
}

/// One monitor per owner, shared by every visible artifact surface. A local
/// folder is watched: the monitor watches the owner root rather than the
/// folder so `.alas/artifacts` being created is seen. A Machine's folder is
/// not watched: every surface that shows it refreshes it.
@MainActor final class ArtifactFolderMonitor {
    private let library: ArtifactLibrary
    private let folder: URL
    /// Nil for an owner on a Machine.
    private let watcher: WorktreeWatcher?
    private var retainCount = 0
    var isRetained: Bool { retainCount > 0 }

    init(library: ArtifactLibrary, owner: ArtifactFolderOwner) {
        self.library = library
        folder = owner.folder
        if owner.isOnMachine {
            watcher = nil
        } else {
            let watcher = WorktreeWatcher(path: owner.root, watchesGitDir: false)
            watcher.onChange = { [library] in
                Task { await library.refreshFolder() }
            }
            self.watcher = watcher
        }
    }

    /// The first retain attaches the folder, refreshes it and starts the
    /// watcher. On a Machine every retain refreshes: a surface becoming visible
    /// is when its listing catches up.
    func retain() {
        retainCount += 1
        guard retainCount == 1 || watcher == nil else { return }
        if library.folderURL == folder {
            // Attached before: catch up on what changed while nothing watched.
            Task { [library] in await library.refreshFolder() }
        } else if watcher == nil, !library.isLoaded {
            // Each Machine listing is an SSH command. Attached before the index loads,
            // the load would list the folder a second time; after it, the attach lists once.
            Task { [library, folder] in
                await library.load()
                library.attachFolder(folder)
            }
        } else {
            // A first attach refreshes by itself.
            library.attachFolder(folder)
        }
        watcher?.start()
    }

    /// The last release stops the watcher.
    func release() {
        guard retainCount > 0 else { return }
        retainCount -= 1
        if retainCount == 0 { watcher?.stop() }
    }
}
