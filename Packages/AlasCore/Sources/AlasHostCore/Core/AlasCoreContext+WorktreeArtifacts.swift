import Foundation
import AlasModel
import AlasFeatures

/// A worktree's Artifacts tab, served to a peer from the host's own
/// artifact library, as the local tab reads it.
extension AlasCoreContext {
    /// `worktree`'s library, attached to its folder and read again. Only a
    /// worktree on this machine: a Machine worktree's folder is on another.
    @discardableResult
    func artifactLibrary(of worktree: Worktree) async throws -> ArtifactLibrary {
        guard projects.projects.first(where: { $0.id == worktree.projectId })?.host == nil else {
            throw HostError.invalidRequest(reason: "This worktree's artifacts are on another machine.")
        }
        let library = artifactLibrary(forOwnerKey: SessionOwnerID.worktree(worktree.id).storageKey)
        if !library.isLoaded { await library.load() }
        library.attachFolder(ArtifactPathPolicy.folder(ownerRoot: worktree.path))
        await library.refreshFolder()
        return library
    }

    /// The tab's Published and Unpublished lists. Kept artifacts of other
    /// owners are not listed.
    func artifactRail(of worktree: Worktree) async throws -> HostArtifactRail {
        let library = try await artifactLibrary(of: worktree)
        let model = ArtifactRailModel.make(
            artifacts: library.artifacts, folder: library.folder, workingCopies: library.workingCopyStates, kept: []
        )
        return HostArtifactRail(
            folder: ArtifactFolderGitExclusion.entryPath, published: model.published,
            unpublished: model.unpublished, isTruncated: model.isTruncated
        )
    }
}
