import Foundation
import AlasRemoteKit

public enum ArtifactWorkingCopyState: Equatable, Sendable {
    /// No file in the folder.
    case missing
    /// The file's bytes are the latest Version's.
    case same
    /// The file differs from the latest Version.
    case edited
    /// Too large, or could not be read.
    case unreadable
}

/// Compares working copies with their latest Version, re-hashing a file
/// only when its size or modification time changed.
public struct ArtifactWorkingCopies: Sendable {
    private struct Record: Sendable, Equatable {
        let size: Int
        let modifiedAt: Date
        let hash: String?
    }

    private let hash: @Sendable (URL, Int) -> String?
    private var records: [String: Record] = [:]

    public init(hash: @escaping @Sendable (URL, Int) -> String? = ArtifactWorkingCopies.boundedHash) {
        self.hash = hash
    }

    /// Whether every compared file has the size, modification time and hash `other` saw.
    public func recordsMatch(_ other: ArtifactWorkingCopies) -> Bool {
        records == other.records
    }

    /// Nil when the file is larger than `limit` or unreadable.
    public static func boundedHash(_ file: URL, limit: Int) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: limit + 1) ?? Data(), bytes.count <= limit else { return nil }
        return WorktreeFileVersion.contentHash(of: bytes)
    }

    public mutating func state(of artifact: Artifact, entry: ArtifactFolderEntry?, folder: URL,
                               limit: Int) -> ArtifactWorkingCopyState {
        guard let entry else {
            records[artifact.path] = nil
            return .missing
        }
        guard entry.byteSize <= limit else { return .unreadable }
        let digest: String?
        if let record = records[entry.path], record.size == entry.byteSize, record.modifiedAt == entry.modifiedAt {
            digest = record.hash
        } else {
            digest = hash(folder.appendingPathComponent(entry.path), limit)
            records[entry.path] = Record(size: entry.byteSize, modifiedAt: entry.modifiedAt, hash: digest)
        }
        guard let digest else { return .unreadable }
        return digest == artifact.latest.sha256 ? .same : .edited
    }
}
