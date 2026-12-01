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
        switch lookup(artifact, entry: entry, limit: limit) {
        case .decided(let state):
            return state
        case .hash(let entry):
            return record(artifact, entry: entry, digest: hash(folder.appendingPathComponent(entry.path), limit))
        }
    }

    /// The same comparison for a folder on a Machine. `read` returns a file's
    /// bytes, or nil when it is too large or unreadable. A file that could not
    /// be read is not recorded, so the next pass reads it again even with the
    /// same size and modification time; when `read` throws, the error is passed on.
    public mutating func state(of artifact: Artifact, entry: ArtifactFolderEntry?, limit: Int,
                               read: (String) async throws -> Data?) async throws -> ArtifactWorkingCopyState {
        switch lookup(artifact, entry: entry, limit: limit) {
        case .decided(let state):
            return state
        case .hash(let entry):
            guard let bytes = try await read(entry.path) else { return .unreadable }
            return record(artifact, entry: entry, digest: WorktreeFileVersion.contentHash(of: bytes))
        }
    }

    private enum Lookup {
        case decided(ArtifactWorkingCopyState)
        /// Size or modification time changed since the last hash.
        case hash(ArtifactFolderEntry)
    }

    private mutating func lookup(_ artifact: Artifact, entry: ArtifactFolderEntry?, limit: Int) -> Lookup {
        guard let entry else {
            records[artifact.path] = nil
            return .decided(.missing)
        }
        guard entry.byteSize <= limit else { return .decided(.unreadable) }
        guard let record = records[entry.path], record.size == entry.byteSize, record.modifiedAt == entry.modifiedAt
        else { return .hash(entry) }
        return .decided(Self.compare(record.hash, artifact))
    }

    private mutating func record(_ artifact: Artifact, entry: ArtifactFolderEntry,
                                 digest: String?) -> ArtifactWorkingCopyState {
        records[entry.path] = Record(size: entry.byteSize, modifiedAt: entry.modifiedAt, hash: digest)
        return Self.compare(digest, artifact)
    }

    private static func compare(_ digest: String?, _ artifact: Artifact) -> ArtifactWorkingCopyState {
        guard let digest else { return .unreadable }
        return digest == artifact.latest.sha256 ? .same : .edited
    }
}
