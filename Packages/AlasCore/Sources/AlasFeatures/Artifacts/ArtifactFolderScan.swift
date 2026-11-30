import Foundation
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
    /// Files past `limit`: not listed, but an open tab can still tell they exist.
    public let unlistedPaths: Set<String>
    /// True when the folder held more than `limit` files.
    public var isTruncated: Bool { !unlistedPaths.isEmpty }
    public static let empty = ArtifactFolderListing(entries: [], unlistedPaths: [])

    public init(entries: [ArtifactFolderEntry], unlistedPaths: Set<String>) {
        self.entries = entries
        self.unlistedPaths = unlistedPaths
    }

    /// Whether the scan found `path`, listed or not.
    public func contains(path: String) -> Bool {
        unlistedPaths.contains(path) || entries.contains { $0.path == path }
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
        entries.sort { $0.modifiedAt != $1.modifiedAt ? $0.modifiedAt > $1.modifiedAt : $0.path < $1.path }
        let limit = max(0, limit)
        return ArtifactFolderListing(
            entries: Array(entries.prefix(limit)), unlistedPaths: Set(entries.dropFirst(limit).map(\.path)))
    }
}
