import Foundation
import AlasModel

/// The group of Session Owners whose Kept artifacts are listed together, and
/// where those of a gone owner are kept.
public enum ArtifactScope: Hashable, Sendable {
    /// A primary Project id.
    case project(String)
    case workspace(UUID)
    /// A checkout with no Workspace, current or former.
    case checkout(UUID)

    /// The scope's directory under `artifacts/kept/`.
    public var directoryName: String {
        switch self {
        case .project(let id): "project-\(id)"
        case .workspace(let id): "workspace-\(id.uuidString.lowercased())"
        case .checkout(let id): "checkout-\(id.uuidString.lowercased())"
        }
    }

    /// A Linked Project shares its primary Project's scope.
    public static func of(project: ProjectConfig) -> ArtifactScope {
        .project(project.linkedProjectId ?? project.id)
    }

    /// A checkout of a deleted Workspace keeps that Workspace's scope; one that
    /// became former before the id was recorded is its own scope.
    public static func of(checkout: WorkspaceCheckout) -> ArtifactScope {
        (checkout.workspaceID ?? checkout.formerWorkspaceID).map(ArtifactScope.workspace) ?? .checkout(checkout.id)
    }
}

/// A Kept artifact of a scope: one of a live owner, or one whose owner is gone.
public struct ArtifactKeptItem: Codable, Equatable, Sendable, Identifiable {
    public enum Source: Codable, Equatable, Sendable {
        /// A live owner of the scope.
        case owner(key: String, displayName: String)
        /// The scope's kept area; `scope` is its directory name.
        case removed(scope: String, origin: ArtifactOrigin)
    }

    public let source: Source
    public let artifact: Artifact

    public init(source: Source, artifact: Artifact) {
        self.source = source
        self.artifact = artifact
    }

    public var ownerKey: String {
        switch source {
        case .owner(let key, _): key
        case .removed(_, let origin): origin.ownerKey
        }
    }

    /// Whether `other` names the same store: a live owner's key, or a gone
    /// owner's kept store in its scope. Its display name may have changed.
    public func isSameStore(as other: Source) -> Bool {
        switch (source, other) {
        case (.owner(let key, _), .owner(let otherKey, _)): key == otherKey
        case (.removed(let scope, let origin), .removed(let otherScope, let otherOrigin)):
            scope == otherScope && origin.ownerKey == otherOrigin.ownerKey
        default: false
        }
    }

    /// Carries the source: a live owner and a gone one can share a key and a path.
    public var id: String {
        switch source {
        case .owner(let key, _): "owner\u{0}\(key)\u{0}\(artifact.path)"
        case .removed(let scope, let origin): "kept\u{0}\(scope)\u{0}\(origin.ownerKey)\u{0}\(artifact.path)"
        }
    }
}
