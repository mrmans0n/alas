import Foundation
import AlasRemoteKit

public struct ArtifactRailRow: Codable, Equatable, Sendable, Identifiable {
    public enum Status: Codable, Equatable, Sendable {
        case published(latest: Int, publishedAt: Date, edited: Bool, fileMissing: Bool)
        case unpublished(byteSize: Int, modifiedAt: Date)
    }

    public let path: String
    /// The Artifact's title, or the file name when Unpublished.
    public let title: String
    public let kind: ArtifactKind
    public let status: Status
    /// A published Artifact marked to outlive its owner; false when Unpublished.
    public let isKept: Bool
    public var id: String { path }

    public init(path: String, title: String, kind: ArtifactKind, status: Status, isKept: Bool = false) {
        self.path = path
        self.title = title
        self.kind = kind
        self.status = status
        self.isKept = isKept
    }
}

/// The Artifacts rail's sections.
public struct ArtifactRailModel: Equatable, Sendable {
    /// Newest publish first.
    public let published: [ArtifactRailRow]
    /// Newest modification first.
    public let unpublished: [ArtifactRailRow]
    /// The scope's Kept artifacts as given; the current owner is already excluded.
    public let kept: [ArtifactKeptItem]
    public let isTruncated: Bool
    public var isEmpty: Bool { published.isEmpty && unpublished.isEmpty && kept.isEmpty }

    public static func make(artifacts: [Artifact], folder: ArtifactFolderListing,
                            workingCopies: [String: ArtifactWorkingCopyState],
                            kept: [ArtifactKeptItem]) -> ArtifactRailModel {
        let published = artifacts.map { artifact in
            let state = workingCopies[artifact.path] ?? .missing
            return ArtifactRailRow(
                path: artifact.path, title: artifact.title, kind: artifact.kind,
                status: .published(
                    latest: artifact.latest.number, publishedAt: artifact.latest.publishedAt,
                    edited: state == .edited, fileMissing: state == .missing),
                isKept: artifact.isKept)
        }
        let publishedPaths = Set(artifacts.map(\.path))
        let unpublished = folder.entries.filter { !publishedPaths.contains($0.path) }.map { entry in
            ArtifactRailRow(
                path: entry.path, title: (entry.path as NSString).lastPathComponent, kind: entry.kind,
                status: .unpublished(byteSize: entry.byteSize, modifiedAt: entry.modifiedAt))
        }
        return ArtifactRailModel(
            published: published, unpublished: unpublished, kept: kept, isTruncated: folder.isTruncated)
    }
}
