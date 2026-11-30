import Foundation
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
