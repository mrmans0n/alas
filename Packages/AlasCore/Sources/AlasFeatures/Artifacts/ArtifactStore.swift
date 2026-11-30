import Foundation
import AlasRemoteKit
import AlasModel

public struct ArtifactLimits: Equatable, Sendable {
    /// Clamped in `init`; `let` so nothing can set a limit that would empty a history.
    public let maxVersionBytes: Int
    public let keptVersions: Int
    public static let maxNoteCharacters = 500

    public init(maxVersionBytes: Int = 16 * 1024 * 1024, keptVersions: Int = 20) {
        self.maxVersionBytes = max(0, maxVersionBytes)
        self.keptVersions = max(1, keptVersions)
    }
}

public struct ArtifactVersion: Codable, Equatable, Sendable, Identifiable {
    public let number: Int
    public let sha256: String
    public let byteSize: Int
    public let publishedAt: Date
    public let sessionId: String?
    public let note: String?
    public var id: Int { number }
}

public struct Artifact: Codable, Equatable, Sendable, Identifiable {
    public let path: String
    public var title: String
    /// True once a publish named the title; a derived title follows the content.
    public var titleIsExplicit: Bool
    public let kind: ArtifactKind
    /// Oldest first, never empty.
    public var versions: [ArtifactVersion]
    public var id: String { path }
    public var latest: ArtifactVersion { versions[versions.count - 1] }

    public func version(_ number: Int) -> ArtifactVersion? {
        versions.first { $0.number == number }
    }
}

public struct ArtifactPublication: Equatable, Sendable {
    public let artifact: Artifact
    public let version: ArtifactVersion
    public let unchanged: Bool
}

/// The published Versions of one Session Owner: `index.json` plus
/// content-addressed blobs under `blobs/<sha256>`.
public actor ArtifactStore {
    private struct Index: Codable {
        var schema = 1
        var artifacts: [Artifact] = []
        /// The last Version number of each deleted path. A path published again
        /// continues after it, so a card for a deleted Version never opens
        /// another file's bytes. Optional so older indexes decode.
        var retiredNumbers: [String: Int]?
    }

    /// The store's own directory; a library follows it to see other processes' publishes.
    public let directory: URL
    public let limits: ArtifactLimits
    private let persistence = PersistenceStore()

    private var indexURL: URL { directory.appendingPathComponent("index.json") }
    private var blobsURL: URL { directory.appendingPathComponent("blobs", isDirectory: true) }

    public init(directory: URL, limits: ArtifactLimits = ArtifactLimits()) {
        self.directory = directory
        self.limits = limits
    }

    /// Throws `ArtifactPublishError`.
    public func publish(relativePath: String, file: URL, title: String?, note: String?,
                        sessionId: String?, at date: Date) throws -> ArtifactPublication {
        do {
            // Read and size the source before locking: a refused file never
            // creates the store, and the lock is held only for the index.
            let bytes = try readBounded(file)
            return try withStoreLock {
                try publishUnwrapped(
                    relativePath: relativePath, bytes: bytes, title: title, note: note, sessionId: sessionId, at: date)
            }
        } catch let error as ArtifactPublishError {
            throw error
        } catch {
            throw ArtifactPublishError.storeFailed(error.localizedDescription)
        }
    }

    /// Newest publish first.
    public func artifacts() throws -> [Artifact] {
        try wrapped {
            try withStoreLock(creating: false) {
                try loadIndex().artifacts.sorted { $0.latest.publishedAt > $1.latest.publishedAt }
            }
        }
    }

    /// Removes the Artifact and every blob no other Version names. Throws
    /// `ArtifactPublishError.notFound` for an unknown path.
    public func delete(path: String) throws {
        try wrapped {
            try withStoreLock(creating: false) {
                var index = try loadIndex()
                guard let position = index.artifacts.firstIndex(where: { $0.path == path }) else {
                    throw ArtifactPublishError.notFound("no artifact at \(path)")
                }
                let removed = index.artifacts.remove(at: position)
                index.retiredNumbers = (index.retiredNumbers ?? [:]).merging(
                    [path: removed.latest.number], uniquingKeysWith: max)
                // Save before deleting: a crash leaves an extra blob, never a missing one.
                try saveIndex(index)
                removeUnreferencedBlobs(index)
            }
        }
    }

    public func data(path: String, version: Int) throws -> Data {
        // Under the lock, so another process's garbage collection cannot remove the blob between reads.
        try wrapped {
            try withStoreLock(creating: false) {
                let index = try loadIndex()
                guard let artifact = index.artifacts.first(where: { $0.path == path }) else {
                    throw ArtifactPublishError.notFound("no artifact at \(path)")
                }
                guard let found = artifact.version(version) else {
                    throw ArtifactPublishError.notFound("\(path) has no version \(version)")
                }
                guard let data = try? Data(contentsOf: blobsURL.appendingPathComponent(found.sha256)) else {
                    throw ArtifactPublishError.notFound("the bytes of \(path) version \(version) are missing")
                }
                return data
            }
        }
    }

    /// Runs `body` holding an exclusive `flock` on `index.lock`, so a load,
    /// change, save and garbage collection never interleave with another
    /// process using this store: Alas Dev and the release app share the data
    /// directory. Reads pass `creating: false` and skip the lock while the
    /// store does not exist, so looking never creates one.
    private func withStoreLock<T>(creating: Bool = true, _ body: () throws -> T) throws -> T {
        let fileManager = FileManager.default
        let exists = fileManager.fileExists(atPath: directory.path)
        guard creating || exists else { return try body() }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        // `open` with O_CREAT and no O_TRUNC: every process locks the same
        // inode. `FileManager.createFile` replaces the file, so two racers
        // could each lock a different one. Read-only, because `flock` needs no
        // write access and closing a writable descriptor raises inotify's
        // IN_CLOSE_WRITE, which would wake the library watching this directory.
        let lock = open(Self.lockURL(in: directory).path, O_RDONLY | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0 else {
            throw ArtifactPublishError.storeFailed("cannot open the lock of the artifact store at \(directory.path)")
        }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else {
            throw ArtifactPublishError.storeFailed("cannot lock the artifact store at \(directory.path)")
        }
        defer { _ = flock(lock, LOCK_UN) }
        return try body()
    }

    /// The file every process locks around a change to the store in `directory`.
    public static func lockURL(in directory: URL) -> URL {
        directory.appendingPathComponent("index.lock")
    }

    private func publishUnwrapped(relativePath: String, bytes: Data, title: String?, note: String?,
                                  sessionId: String?, at date: Date) throws -> ArtifactPublication {
        var index = try loadIndex()
        let hash = WorktreeFileVersion.contentHash(of: bytes)
        let position = index.artifacts.firstIndex { $0.path == relativePath }
        let clampedTitle = title.map(ArtifactTitle.clamp)

        if let position, index.artifacts[position].latest.sha256 == hash {
            var artifact = index.artifacts[position]
            if let clampedTitle, clampedTitle != artifact.title || !artifact.titleIsExplicit {
                artifact.title = clampedTitle
                artifact.titleIsExplicit = true
                index.artifacts[position] = artifact
                try saveIndex(index)
            }
            return ArtifactPublication(artifact: artifact, version: artifact.latest, unchanged: true)
        }

        let blob = blobsURL.appendingPathComponent(hash)
        if !FileManager.default.fileExists(atPath: blob.path) {
            try FileManager.default.createDirectory(at: blobsURL, withIntermediateDirectories: true)
            try bytes.write(to: blob, options: .atomic)
        }

        let existing = position.map { index.artifacts[$0] }
        let version = ArtifactVersion(
            number: (existing?.latest.number ?? index.retiredNumbers?[relativePath] ?? 0) + 1,
            sha256: hash,
            byteSize: bytes.count,
            publishedAt: date,
            sessionId: sessionId,
            note: note.map { String(String.UnicodeScalarView($0.unicodeScalars.prefix(ArtifactLimits.maxNoteCharacters))) })
        let kind = existing?.kind ?? ArtifactKind.of(path: relativePath)
        let resolvedTitle: String
        let explicit: Bool
        if let clampedTitle {
            (resolvedTitle, explicit) = (clampedTitle, true)
        } else if let existing, existing.titleIsExplicit {
            (resolvedTitle, explicit) = (existing.title, true)
        } else {
            let fileName = (relativePath as NSString).lastPathComponent
            (resolvedTitle, explicit) = (ArtifactTitle.derive(from: bytes, kind: kind, fileName: fileName), false)
        }
        var versions = (existing?.versions ?? []) + [version]
        if versions.count > limits.keptVersions {
            versions.removeFirst(versions.count - limits.keptVersions)
        }
        let artifact = Artifact(
            path: relativePath, title: resolvedTitle, titleIsExplicit: explicit, kind: kind, versions: versions)
        if let position {
            index.artifacts[position] = artifact
        } else {
            index.artifacts.append(artifact)
            // The artifact carries the numbering again.
            index.retiredNumbers?[relativePath] = nil
        }
        // Save before deleting: a crash leaves an extra blob, never a missing one.
        try saveIndex(index)
        removeUnreferencedBlobs(index)
        return ArtifactPublication(artifact: artifact, version: version, unchanged: false)
    }

    /// Reads at most one byte past the limit, so an oversized or growing file
    /// is never read whole.
    private func readBounded(_ file: URL) throws -> Data {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: file)
        } catch {
            throw ArtifactPublishError.unreadable("cannot open \(file.path): \(error.localizedDescription)")
        }
        defer { try? handle.close() }
        let bytes: Data
        do {
            bytes = try handle.read(upToCount: limits.maxVersionBytes + 1) ?? Data()
        } catch {
            throw ArtifactPublishError.unreadable("cannot read \(file.path): \(error.localizedDescription)")
        }
        if bytes.count > limits.maxVersionBytes {
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? nil
            throw ArtifactPublishError.tooLarge(limit: limits.maxVersionBytes, actual: size ?? bytes.count)
        }
        return bytes
    }

    private func loadIndex() throws -> Index {
        guard FileManager.default.fileExists(atPath: indexURL.path) else { return Index() }
        let unreadable = ArtifactPublishError.storeFailed("the artifact index at \(indexURL.path) is unreadable")
        guard let index = try? persistence.read(Index.self, from: indexURL) else { throw unreadable }
        // Every history must be non-empty and strictly increasing, and paths unique,
        // or `latest` traps and numbering repeats.
        let historiesHold = index.artifacts.allSatisfy { artifact in
            !artifact.versions.isEmpty
                && zip(artifact.versions, artifact.versions.dropFirst()).allSatisfy { $0.number < $1.number }
        }
        guard historiesHold, Set(index.artifacts.map(\.path)).count == index.artifacts.count else { throw unreadable }
        return index
    }

    private func saveIndex(_ index: Index) throws {
        try persistence.write(index, to: indexURL)
    }

    private func removeUnreferencedBlobs(_ index: Index) {
        let named = Set(index.artifacts.flatMap { $0.versions.map(\.sha256) })
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: blobsURL.path) else { return }
        for name in names where !named.contains(name) {
            try? fileManager.removeItem(at: blobsURL.appendingPathComponent(name))
        }
    }

    private func wrapped<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as ArtifactPublishError {
            throw error
        } catch {
            throw ArtifactPublishError.storeFailed(error.localizedDescription)
        }
    }
}
