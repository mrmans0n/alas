import Foundation
import AlasModel
import AlasFeatures
import AlasRemoteKit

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

    /// Version `number` of the published artifact `path`, or its latest when
    /// nil. Versions live in this host's store, a Machine worktree's too. A Version over `RemoteArtifactAccess.maxBytes` is refused, as a
    /// session's artifact card is.
    func artifactVersion(_ path: String, number: Int?, in worktree: Worktree) async throws -> HostArtifactVersionRead {
        let library = artifactLibrary(forOwnerKey: SessionOwnerID.worktree(worktree.id).storageKey)
        if !library.isLoaded { await library.load() }
        guard let artifact = library.artifact(path: path) else {
            throw HostError.notFound(what: "No artifact is published at \(path).")
        }
        guard let version = number.map({ artifact.version($0) }) ?? artifact.latest else {
            throw HostError.notFound(what: "Alas keeps the newest versions of an artifact; this one is no longer kept.")
        }
        guard version.byteSize <= RemoteArtifactAccess.maxBytes else {
            let size = ByteCountFormatter.string(fromByteCount: Int64(version.byteSize), countStyle: .file)
            throw HostError.failed(message: "This version is \(size), too large to open from another machine.")
        }
        let data = try await library.data(path: path, version: version.number)
        return HostArtifactVersionRead(kind: artifact.kind, versions: artifact.versions, number: version.number, data: data)
    }
}
