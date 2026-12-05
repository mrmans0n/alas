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

    /// Keeps, unkeeps or deletes `path`, as the local tab's row menu does. A
    /// delete removes the file first, resolved exactly inside the folder, so a
    /// path check that fails leaves a published artifact's Versions alone.
    func changeArtifact(_ path: String, change: HostArtifactChange, in worktree: Worktree) async throws {
        let library = try await artifactLibrary(of: worktree)
        do {
            switch change {
            case .keep, .unkeep:
                try await ArtifactsAPI(core: self).setKept(
                    ownerKey: SessionOwnerID.worktree(worktree.id).storageKey, path: path, kept: change == .keep
                )
            case .delete:
                let published = library.artifact(path: path) != nil
                let folder = ArtifactPathPolicy.folder(ownerRoot: worktree.path)
                var status = stat()
                // Only a file confirmed absent: a permission or I/O error must not cost the Versions.
                let fileGone = lstat(folder.appendingPathComponent(path).path, &status) != 0 && errno == ENOENT
                // A published artifact whose file is already gone has only its Versions to remove; the index
                // names its path, so nothing outside the folder is touched.
                switch published && fileGone ? .failure(.notFound(path)) : ArtifactPathPolicy.resolveExact(path, folder: folder) {
                case .success(let resolved):
                    try Self.discard(resolved.file)
                case .failure(.notFound) where published:
                    break // its file was already gone
                case .failure(let error):
                    throw error
                }
                if published {
                    try await library.delete(path: path)
                } else {
                    await library.refreshFolder()
                }
            }
        } catch let error as ArtifactPublishError {
            throw HostError.failed(message: error.message)
        }
    }

    /// The Trash where there is one, so a mistaken delete can be undone; else gone.
    nonisolated private static func discard(_ file: URL) throws {
        #if os(macOS)
        try FileManager.default.trashItem(at: file, resultingItemURL: nil)
        #else
        try FileManager.default.removeItem(at: file)
        #endif
    }

    /// The tab's Published, Unpublished and Kept lists.
    func artifactRail(of worktree: Worktree) async throws -> HostArtifactRail {
        let library = try await artifactLibrary(of: worktree)
        let model = ArtifactRailModel.make(
            artifacts: library.artifacts, folder: library.folder, workingCopies: library.workingCopyStates, kept: []
        )
        var rail = HostArtifactRail(
            folder: ArtifactFolderGitExclusion.entryPath, published: model.published,
            unpublished: model.unpublished, isTruncated: model.isTruncated
        )
        rail.kept = await keptArtifacts(of: worktree)
        rail.versionCounts = Dictionary(
            library.artifacts.map { ($0.path, $0.versions.count) }, uniquingKeysWith: { first, _ in first }
        )
        return rail
    }

    /// Version `number` of the published artifact `path`, or its latest when
    /// nil. Versions live in this host's store, a Machine worktree's too. A
    /// Version over `RemoteArtifactAccess.maxBytes` comes without its bytes,
    /// as a session's artifact card refuses it, but with the Versions listed.
    func artifactVersion(
        _ path: String, number: Int?, kept: ArtifactKeptItem.Source?, in worktree: Worktree
    ) async throws -> HostArtifactVersionRead {
        let library = if let kept {
            try await keptLibrary(kept, path: path, of: worktree)
        } else {
            artifactLibrary(forOwnerKey: SessionOwnerID.worktree(worktree.id).storageKey)
        }
        if !library.isLoaded { await library.load() }
        guard let artifact = library.artifact(path: path) else {
            throw HostError.notFound(what: "No artifact is published at \(path).")
        }
        guard let version = number.map({ artifact.version($0) }) ?? artifact.latest else {
            throw HostError.notFound(what: "Alas keeps the newest versions of an artifact; this one is no longer kept.")
        }
        let data = version.byteSize <= RemoteArtifactAccess.maxBytes
            ? try await library.data(path: path, version: version.number)
            : nil
        return HostArtifactVersionRead(kind: artifact.kind, versions: artifact.versions, number: version.number, data: data)
    }

    /// Kept artifacts of the other owners of `worktree`'s scope, as the local
    /// tab's Kept list shows them.
    func keptArtifacts(of worktree: Worktree) async -> [ArtifactKeptItem] {
        let api = ArtifactsAPI(core: self)
        let owner = SessionOwnerID.worktree(worktree.id)
        guard let scope = api.scope(of: owner) else { return [] }
        return await api.keptArtifacts(in: scope, excludingOwnerKey: owner.storageKey)
    }

    /// Removes `path` of `kept` from Kept, as the local tab's Kept row does: a
    /// live owner's artifact loses its Keep, a gone owner's is deleted.
    func removeKeptArtifact(_ path: String, kept: ArtifactKeptItem.Source, in worktree: Worktree) async throws {
        _ = try await keptLibrary(kept, path: path, of: worktree)
        let api = ArtifactsAPI(core: self)
        do {
            switch kept {
            case .owner(let key, _):
                try await api.setKept(ownerKey: key, path: path, kept: false)
            case .removed(let scope, let origin):
                try await api.deleteKept(scope: scope, ownerKey: origin.ownerKey, path: path)
            }
        } catch let error as ArtifactPublishError {
            throw HostError.failed(message: error.message)
        }
    }

    /// The store `kept` names, once `worktree`'s Kept list holds `path` from
    /// it: a peer reaches only what that list shows, never another scope's
    /// owner or an artifact that is not Kept.
    private func keptLibrary(
        _ kept: ArtifactKeptItem.Source, path: String, of worktree: Worktree
    ) async throws -> ArtifactLibrary {
        let listed = await keptArtifacts(of: worktree)
        guard listed.contains(where: { $0.artifact.path == path && $0.isSameStore(as: kept) }) else {
            throw HostError.notFound(what: "\(path) is no longer kept.")
        }
        switch kept {
        case .owner(let key, _): return artifactLibrary(forOwnerKey: key)
        case .removed(let scope, let origin): return keptArtifactLibrary(scope: scope, ownerKey: origin.ownerKey)
        }
    }
}
