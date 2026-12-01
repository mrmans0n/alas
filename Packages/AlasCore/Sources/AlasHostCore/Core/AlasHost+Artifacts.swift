import Foundation
import AlasFoundation
import AlasModel
import AlasFeatures
import AlasRemoteKit
import AlasAgents

@MainActor
public struct ArtifactsAPI {
    let core: AlasCoreContext

    public func library(forOwnerKey key: String) -> ArtifactLibrary {
        core.artifactLibrary(forOwnerKey: key)
    }

    /// Stores `path` from the owner's artifacts folder as a Version and, for
    /// a loaded ACP session, records its transcript card.
    /// Throws `ArtifactPublishError`.
    public func publish(path: String, title: String?, note: String?, toolCallId: String?,
                        sessionID: String, caller: HostCaller) async throws -> ArtifactPublication {
        caller.log("artifacts.publish", sessionID)
        guard let owner = CallersAPI(core: core).owner(ofSession: sessionID) else {
            throw ArtifactPublishError.unreadable("Unknown Alas session.")
        }
        let root = try ownerRoot(owner)
        let resolved = try ArtifactPathPolicy.resolve(path, folder: ArtifactPathPolicy.folder(ownerRoot: root)).get()
        let publication = try await library(forOwnerKey: owner.storageKey).publish(
            relativePath: resolved.relativePath, file: resolved.file, title: title, note: note, sessionId: sessionID)
        // Kept lists of other owners in the scope show its latest version and title.
        if publication.artifact.isKept { core.artifactKeptRevision += 1 }
        // Only an ACP session of this same owner gets a card: a terminal id
        // never reaches a transcript, whatever ACP session shares it.
        if core.environment.terminalSessionOwner(sessionID) == nil,
           let location = core.acpSessionLocation(sessionID), location.manager.owner == owner {
            let reference = ACPArtifactReference(
                id: UUID(), path: publication.artifact.path, version: publication.version.number,
                title: publication.artifact.title, kind: publication.artifact.kind,
                byteSize: publication.version.byteSize, publishedAt: publication.version.publishedAt,
                toolCallId: toolCallId)
            guard await location.manager.recordArtifact(reference, in: sessionID) else {
                throw ArtifactPublishError.storeFailed(
                    "Version \(publication.version.number) is stored, but its transcript card could not be written. "
                        + "Publish again to add the card.")
            }
        }
        return publication
    }

    /// The answer to a remote client's `readArtifact`: Version `version` of
    /// `path` from the store of session `sessionID`'s owner. A session the
    /// host does not know, a Machine owner, or a Version the store no longer
    /// keeps is `notFound`; a Version over `RemoteArtifactAccess.maxBytes` is
    /// `tooLarge` with its size.
    public func remoteRead(sessionID: String, path: String, version: Int) async -> RemoteServerMessage {
        func unavailable(_ reason: RemoteArtifactUnavailableReason, byteSize: Int? = nil) -> RemoteServerMessage {
            .artifactUnavailable(sessionId: sessionID, path: path, version: version, reason: reason, byteSize: byteSize)
        }
        guard let owner = CallersAPI(core: core).owner(ofSession: sessionID), scope(of: owner) != nil else {
            return unavailable(.notFound)
        }
        let library = library(forOwnerKey: owner.storageKey)
        let data: Data
        do {
            data = try await library.data(path: path, version: version)
        } catch ArtifactPublishError.notFound {
            return unavailable(.notFound)
        } catch {
            return unavailable(.unreadable)
        }
        guard data.count <= RemoteArtifactAccess.maxBytes else { return unavailable(.tooLarge, byteSize: data.count) }
        let kind = library.artifact(path: path)?.kind ?? ArtifactKind.of(path: path)
        return .artifactContents(sessionId: sessionID, path: path, version: version, kind: kind, data: data)
    }

    private func ownerRoot(_ owner: SessionOwnerID) throws -> URL {
        switch owner {
        case .worktree(let id):
            guard let (project, worktree) = core.projectAndWorktree(withWorktreeId: id) else {
                throw ArtifactPublishError.unreadable("Unknown Alas session.")
            }
            guard project.host == nil else { throw Self.machineRefusal }
            return worktree.path
        case .workspaceCheckout(let id, let location):
            guard let checkout = core.environment.workspaceCheckout(id: id) else {
                throw ArtifactPublishError.unreadable("Unknown Alas session.")
            }
            guard location.normalized == .local else { throw Self.machineRefusal }
            return URL(fileURLWithPath: checkout.rootPath)
        }
    }

    private static let machineRefusal = ArtifactPublishError.unreadable("Artifacts on a Machine are not supported yet.")
}

private let artifactsLogger = Logger(subsystem: "io.nlopez.alas", category: "Artifacts")

// MARK: - Keep and owner removal

extension ArtifactsAPI {
    /// The scope of a local owner; nil for a Machine or unknown owner.
    public func scope(of owner: SessionOwnerID) -> ArtifactScope? {
        switch owner {
        case .worktree(let id):
            guard let (project, _) = core.projectAndWorktree(withWorktreeId: id), project.host == nil else { return nil }
            return .of(project: project)
        case .workspaceCheckout(let id, let location):
            guard location.normalized == .local, let checkout = core.environment.workspaceCheckout(id: id) else {
                return nil
            }
            return .of(checkout: checkout)
        }
    }

    /// The library of a gone owner's kept store; read-only by convention.
    public func keptLibrary(scope: String, ownerKey: String) -> ArtifactLibrary {
        core.keptArtifactLibrary(scope: scope, ownerKey: ownerKey)
    }

    /// Throws `ArtifactPublishError`.
    public func setKept(ownerKey: String, path: String, kept: Bool) async throws {
        try await library(forOwnerKey: ownerKey).setKept(path: path, kept: kept)
        core.artifactKeptRevision += 1
    }

    /// Deletes a kept artifact of a gone owner (Unkeep there means delete).
    /// The last one takes its kept store with it. Throws `ArtifactPublishError`.
    public func deleteKept(scope: String, ownerKey: String, path: String) async throws {
        let root = core.artifactsRoot
        let directory = Paths.artifactsKeptDir(scope: scope, ownerKey: ownerKey, root: root)
        let scopeDirectory = Paths.artifactsKeptScopeDir(scope: scope, root: root)
        try await Task.detached {
            try ArtifactStore.deleteKept(path: path, directory: directory, keptScopeRoot: scopeDirectory)
        }.value
        core.artifactKeptRevision += 1
        // Stays cached even when empty: a tab may still hold it, and removing
        // this owner key again must reload that same instance.
        await core.cachedKeptArtifactLibrary(scope: scope, ownerKey: ownerKey)?.reload()
    }

    /// Kept artifacts of every live local owner in the scope, except
    /// `excludingOwnerKey`, and of the scope's kept area. Newest publish first.
    public func keptArtifacts(in scope: ArtifactScope, excludingOwnerKey: String?) async -> [ArtifactKeptItem] {
        var owners: [(key: String, displayName: String)] = []
        switch scope {
        case .project:
            for project in core.projects.projects where project.host == nil && ArtifactScope.of(project: project) == scope {
                owners += core.projects.worktrees(projectId: project.id).map { ($0.id, $0.name) }
            }
        case .workspace, .checkout:
            if case .loaded(let state) = await core.workspaceStore.load() {
                for checkout in state.checkouts
                    where checkout.executionLocation.normalized == .local && ArtifactScope.of(checkout: checkout) == scope {
                    let owner = SessionOwnerID.workspaceCheckout(checkout.id, checkout.executionLocation)
                    owners.append((owner.storageKey, Self.displayName(of: checkout)))
                }
            }
        }
        var seen = Set<String>()
        let liveOwners = owners.filter { $0.key != excludingOwnerKey && seen.insert($0.key).inserted }
        let root = core.artifactsRoot
        let scopeName = scope.directoryName
        return await Task.detached {
            // One-off reads: a library per owner would watch every worktree of the scope.
            var items: [ArtifactKeptItem] = []
            for owner in liveOwners {
                let store = ArtifactStore(directory: Paths.artifactsDir(forOwnerKey: owner.key, root: root))
                let kept = ((try? await store.artifacts()) ?? []).filter(\.isKept)
                items += kept.map {
                    ArtifactKeptItem(source: .owner(key: owner.key, displayName: owner.displayName), artifact: $0)
                }
            }
            let scopeDirectory = Paths.artifactsKeptScopeDir(scope: scopeName, root: root)
            for directory in Self.keptStoreDirectories(in: scopeDirectory) {
                guard let origin = ArtifactStore.origin(in: directory) else { continue }
                let kept = (try? await ArtifactStore(directory: directory).artifacts()) ?? []
                items += kept.map { ArtifactKeptItem(source: .removed(scope: scopeName, origin: origin), artifact: $0) }
            }
            return items.sorted { $0.artifact.latest.publishedAt > $1.artifact.latest.publishedAt }
        }.value
    }

    /// Moves the owner's Kept artifacts to its scope's kept area and deletes
    /// the rest. A Machine or unknown owner, or a nil scope, keeps nothing.
    /// Logs and swallows errors: the owner is already gone.
    public func removeOwner(_ owner: SessionOwnerID, scope: ArtifactScope?, displayName: String) async {
        let key = owner.storageKey
        let root = core.artifactsRoot
        let isLocal = owner.checkoutExecutionLocation.map { $0 == .local } ?? true
        let keptScope = isLocal ? scope?.directoryName : nil
        let directory = Paths.artifactsDir(forOwnerKey: key, root: root)
        let ownersRoot = Paths.artifactsOwnersRoot(root: root)
        let keptDirectory = keptScope.map { Paths.artifactsKeptDir(scope: $0, ownerKey: key, root: root) }
        let origin = ArtifactOrigin(ownerKey: key, displayName: displayName, removedAt: Date())
        do {
            try await Task.detached {
                try ArtifactStore.removeOwner(
                    directory: directory, ownersRoot: ownersRoot, keptDirectory: keptDirectory, origin: origin)
            }.value
        } catch {
            artifactsLogger.error(
                "Could not remove the artifacts of \(key, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
        await core.cachedArtifactLibrary(forOwnerKey: key)?.reload()
        if let keptScope {
            await core.cachedKeptArtifactLibrary(scope: keptScope, ownerKey: key)?.reload()
        }
        core.artifactKeptRevision += 1
    }

    /// `removeOwner` for a removed worktree, kept in its Project's scope.
    public func removeOwner(of worktree: Worktree) async {
        let project = core.projects.projects.first { $0.id == worktree.projectId }
        let scope = project.flatMap { $0.host == nil ? ArtifactScope.of(project: $0) : nil }
        await removeOwner(.worktree(worktree.id), scope: scope, displayName: worktree.name)
    }

    /// `removeOwner` for a forgotten checkout, kept in its Workspace's scope.
    func removeOwner(of checkout: WorkspaceCheckout) async {
        await removeOwner(
            .workspaceCheckout(checkout.id, checkout.executionLocation), scope: .of(checkout: checkout),
            displayName: Self.displayName(of: checkout))
    }

    /// As the sidebar names a checkout: by its branch.
    static func displayName(of checkout: WorkspaceCheckout) -> String {
        checkout.branch.isEmpty ? checkout.fallbackWorkspaceName : checkout.branch
    }

    /// Every store under a scope's kept area. Hidden directories are walked:
    /// a worktree's owner key holds `.worktrees`.
    nonisolated static func keptStoreDirectories(in scopeDirectory: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(at: scopeDirectory, includingPropertiesForKeys: nil)
        else { return [] }
        var directories: [URL] = []
        for case let url as URL in enumerator where url.lastPathComponent == "index.json" {
            directories.append(url.deletingLastPathComponent())
        }
        return directories
    }
}
