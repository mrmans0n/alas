import Foundation
import AlasPlatform
import AlasRemoteKit

/// One file in an Artifacts Folder, as the rail lists it.
public struct ArtifactFolderEntry: Equatable, Sendable, Identifiable {
    /// Relative to the folder, as the volume spells it.
    public let path: String
    public let kind: ArtifactKind
    public let byteSize: Int
    public let modifiedAt: Date
    public var id: String { path }

    public init(path: String, kind: ArtifactKind, byteSize: Int, modifiedAt: Date) {
        self.path = path
        self.kind = kind
        self.byteSize = byteSize
        self.modifiedAt = modifiedAt
    }
}

public struct ArtifactFolderListing: Equatable, Sendable {
    /// Newest first, at most `limit`.
    public let entries: [ArtifactFolderEntry]
    /// Files past `limit`, by path: not listed, but an open tab can still tell
    /// they exist, and an edit to one still changes the listing.
    public let unlisted: [String: ArtifactFolderEntry]
    /// True when the folder held more than `limit` files.
    public var isTruncated: Bool { !unlisted.isEmpty }
    public static let empty = ArtifactFolderListing(entries: [], unlisted: [:])

    public init(entries: [ArtifactFolderEntry], unlisted: [String: ArtifactFolderEntry]) {
        self.entries = entries
        self.unlisted = unlisted
    }

    /// Whether the scan found `path`, listed or not.
    public func contains(path: String) -> Bool {
        unlisted[path] != nil || entries.contains { $0.path == path }
    }
}

/// Lists what `artifact_publish` would take: visible regular files, no symlinks.
public enum ArtifactFolderScan {
    public static let limit = 500

    /// Never throws: a missing or unreadable folder is an empty listing.
    public static func scan(folder: URL, limit: Int = limit, fileManager: FileManager = .default)
        -> ArtifactFolderListing {
        // The real path, so relative paths use the spelling `ArtifactPathPolicy.resolve` returns.
        guard let pointer = realpath(folder.path, nil) else { return .empty }
        let root = String(cString: pointer)
        free(pointer)
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey,
                                      .contentModificationDateKey]
        guard let enumerator = fileManager.enumerator(
            at: URL(fileURLWithPath: root, isDirectory: true), includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return .empty }
        var entries: [ArtifactFolderEntry] = []
        for case let url as URL in enumerator {
            guard url.path.hasPrefix(root + "/") else { continue }
            let relative = String(url.path.dropFirst(root.count + 1))
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            // `.skipsHiddenFiles` is not honored everywhere; dot names are never listed.
            if relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }) {
                if values.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            guard values.isSymbolicLink != true, values.isRegularFile == true else { continue }
            entries.append(ArtifactFolderEntry(
                path: relative, kind: ArtifactKind.of(path: relative), byteSize: values.fileSize ?? 0,
                modifiedAt: values.contentModificationDate ?? .distantPast))
        }
        return listing(entries, limit: limit)
    }

    /// The same listing for a folder on a Machine. Throws when ssh fails, so a
    /// caller can keep what it shows instead of an empty folder.
    public static func scan(_ remote: RemoteArtifactFolder, limit: Int = limit) async throws -> ArtifactFolderListing {
        let entries = try await remote.list().map {
            ArtifactFolderEntry(path: $0.path, kind: ArtifactKind.of(path: $0.path), byteSize: $0.byteSize,
                                modifiedAt: $0.modifiedAt)
        }
        return listing(entries, limit: limit)
    }

    /// Newest first, cut at `limit`.
    private static func listing(_ entries: [ArtifactFolderEntry], limit: Int) -> ArtifactFolderListing {
        let entries = entries.sorted {
            $0.modifiedAt != $1.modifiedAt ? $0.modifiedAt > $1.modifiedAt : $0.path < $1.path
        }
        let limit = max(0, limit)
        return ArtifactFolderListing(
            entries: Array(entries.prefix(limit)),
            unlisted: Dictionary(entries.dropFirst(limit).map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first }))
    }
}
