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
    /// Marked by the user to outlive its Session Owner.
    public var isKept: Bool
    public var id: String { path }
    public var latest: ArtifactVersion { versions[versions.count - 1] }

    public init(path: String, title: String, titleIsExplicit: Bool, kind: ArtifactKind, versions: [ArtifactVersion],
                isKept: Bool = false) {
        self.path = path
        self.title = title
        self.titleIsExplicit = titleIsExplicit
        self.kind = kind
        self.versions = versions
        self.isKept = isKept
    }

    /// Indexes written before Keep existed have no `isKept`.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decode(String.self, forKey: .path)
        title = try container.decode(String.self, forKey: .title)
        titleIsExplicit = try container.decode(Bool.self, forKey: .titleIsExplicit)
        kind = try container.decode(ArtifactKind.self, forKey: .kind)
        versions = try container.decode([ArtifactVersion].self, forKey: .versions)
        isKept = try container.decodeIfPresent(Bool.self, forKey: .isKept) ?? false
    }

    public func version(_ number: Int) -> ArtifactVersion? {
        versions.first { $0.number == number }
    }
}

/// Where a kept store came from: written as `origin.json` next to its index.
public struct ArtifactOrigin: Codable, Equatable, Sendable {
    public let ownerKey: String
    public let displayName: String
    public let removedAt: Date

    public init(ownerKey: String, displayName: String, removedAt: Date) {
        self.ownerKey = ownerKey
        self.displayName = displayName
        self.removedAt = removedAt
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
    /// The store's own directory; a library follows it to see other processes' publishes.
    public let directory: URL
    public let limits: ArtifactLimits
    private let files: ArtifactStoreFiles

    public init(directory: URL, limits: ArtifactLimits = ArtifactLimits()) {
        self.directory = directory
        self.limits = limits
        files = ArtifactStoreFiles(directory: directory)
    }

    /// Throws `ArtifactPublishError`.
    public func publish(relativePath: String, file: URL, title: String?, note: String?,
                        sessionId: String?, at date: Date) throws -> ArtifactPublication {
        // Read and size the source before locking: a refused file never
        // creates the store, and the lock is held only for the index.
        let bytes = try readBounded(file)
        return try publish(relativePath: relativePath, bytes: bytes, title: title, note: note, sessionId: sessionId, at: date)
    }

    /// `bytes` already read, as from a Machine. Throws `ArtifactPublishError`.
    public func publish(relativePath: String, bytes: Data, title: String?, note: String?,
                        sessionId: String?, at date: Date) throws -> ArtifactPublication {
        guard bytes.count <= limits.maxVersionBytes else {
            throw ArtifactPublishError.tooLarge(limit: limits.maxVersionBytes, actual: bytes.count)
        }
        do {
            return try files.withLock {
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
            try files.withLock(creating: false) {
                try files.loadIndex().artifacts.sorted { $0.latest.publishedAt > $1.latest.publishedAt }
            }
        }
    }

    /// Removes the Artifact and every blob no other Version names. Throws
    /// `ArtifactPublishError.notFound` for an unknown path.
    public func delete(path: String) throws {
        try wrapped {
            try files.withLock(creating: false) {
                _ = try files.deleteArtifact(path: path)
            }
        }
    }

    /// Throws `ArtifactPublishError.notFound` for an unknown path.
    public func setKept(path: String, kept: Bool) throws {
        try wrapped {
            try files.withLock(creating: false) {
                var index = try files.loadIndex()
                guard let position = index.artifacts.firstIndex(where: { $0.path == path }) else {
                    throw ArtifactPublishError.notFound("no artifact at \(path)")
                }
                guard index.artifacts[position].isKept != kept else { return }
                index.artifacts[position].isKept = kept
                try files.saveIndex(index)
            }
        }
    }

    public func data(path: String, version: Int) throws -> Data {
        // Under the lock, so another process's garbage collection cannot remove the blob between reads.
        try wrapped {
            try files.withLock(creating: false) {
                let index = try files.loadIndex()
                guard let artifact = index.artifacts.first(where: { $0.path == path }) else {
                    throw ArtifactPublishError.notFound("no artifact at \(path)")
                }
                guard let found = artifact.version(version) else {
                    throw ArtifactPublishError.notFound("\(path) has no version \(version)")
                }
                let blob = files.blobsURL.appendingPathComponent(found.sha256)
                guard FileManager.default.fileExists(atPath: blob.path) else {
                    throw ArtifactPublishError.notFound("the bytes of \(path) version \(version) are missing")
                }
                let data: Data
                do {
                    data = try Data(contentsOf: blob)
                } catch {
                    throw ArtifactPublishError.unreadable(
                        "cannot read the bytes of \(path) version \(version): \(error.localizedDescription)")
                }
                return data
            }
        }
    }

    /// The file every process locks around a change to the store in `directory`.
    public static func lockURL(in directory: URL) -> URL {
        directory.appendingPathComponent("index.lock")
    }

    /// Synchronous and lock-holding; call off the main actor. Moves the Kept
    /// artifacts of the store at `directory` into the store at `keptDirectory`
    /// (with `origin.json`), then deletes the owner's blobs and leaves its index
    /// as a tombstone: no artifacts, and the last Version number of each path in
    /// `retiredNumbers`. Session databases outlive a worktree, so an owner
    /// recreated at the same path continues the numbering and an old card never
    /// opens new bytes. A store that never had artifacts is deleted instead and
    /// empty directories are pruned up to `ownersRoot`. With
    /// `keptDirectory == nil`, nothing is kept. A missing owner store is a no-op.
    public nonisolated static func removeOwner(directory: URL, ownersRoot: URL, keptDirectory: URL?,
                                               origin: ArtifactOrigin) throws {
        let owner = ArtifactStoreFiles(directory: directory)
        var deleted = false
        try wrapped {
            guard FileManager.default.fileExists(atPath: directory.path) else { return }
            try owner.withLock(creating: false) {
                var index = try owner.loadIndex()
                let kept = index.artifacts.filter(\.isKept)
                if let keptDirectory, !kept.isEmpty {
                    try moveKept(kept, from: owner, to: ArtifactStoreFiles(directory: keptDirectory), origin: origin)
                }
                guard !index.artifacts.isEmpty || !(index.retiredNumbers ?? [:]).isEmpty else {
                    try owner.removeStoreFiles()
                    deleted = true
                    return
                }
                if !index.artifacts.isEmpty {
                    index.retiredNumbers = (index.retiredNumbers ?? [:]).merging(
                        index.artifacts.map { ($0.path, $0.latest.number) }, uniquingKeysWith: max)
                    index.artifacts = []
                    // Save before deleting: a crash leaves extra blobs, never an index naming missing ones.
                    try owner.saveIndex(index)
                }
                // The lock file stays: unlinking it while held would split the lock.
                if FileManager.default.fileExists(atPath: owner.blobsURL.path) {
                    try FileManager.default.removeItem(at: owner.blobsURL)
                }
            }
            if deleted { removeEmptyDirectories(from: directory, upTo: ownersRoot) }
        }
    }

    /// Synchronous and lock-holding; call off the main actor. Deletes the
    /// artifact at `path` from the kept store at `directory`; when it was the
    /// last one, deletes the store's files under the same lock and prunes
    /// empty directories up to `keptScopeRoot`. One lock session, so a merge
    /// from another process is either deleted from or kept whole. Throws
    /// `ArtifactPublishError.notFound` for an unknown path.
    public nonisolated static func deleteKept(path: String, directory: URL, keptScopeRoot: URL) throws {
        let kept = ArtifactStoreFiles(directory: directory)
        var emptied = false
        try wrapped {
            try kept.withLock(creating: false) {
                guard try kept.deleteArtifact(path: path).artifacts.isEmpty else { return }
                try kept.removeStoreFiles()
                emptied = true
            }
            if emptied { removeEmptyDirectories(from: directory, upTo: keptScopeRoot) }
        }
    }

    /// The origin of a kept store, or nil for an owner store.
    public nonisolated static func origin(in directory: URL) -> ArtifactOrigin? {
        try? PersistenceStore().read(ArtifactOrigin.self, from: originURL(in: directory))
    }

    static func originURL(in directory: URL) -> URL {
        directory.appendingPathComponent("origin.json")
    }

    /// Runs inside the owner's lock and takes the kept store's. Blobs, then the
    /// origin, then the index: a crash leaves extra files, never a Kept artifact
    /// without its bytes, and the owner's files go only after this returns.
    private static func moveKept(_ artifacts: [Artifact], from owner: ArtifactStoreFiles, to kept: ArtifactStoreFiles,
                                 origin: ArtifactOrigin) throws {
        try kept.withLock {
            var index = try kept.loadIndex()
            let fileManager = FileManager.default
            try fileManager.createDirectory(at: kept.blobsURL, withIntermediateDirectories: true)
            for hash in Set(artifacts.flatMap { $0.versions.map(\.sha256) }) {
                let target = kept.blobsURL.appendingPathComponent(hash)
                guard !fileManager.fileExists(atPath: target.path) else { continue }
                try Data(contentsOf: owner.blobsURL.appendingPathComponent(hash)).write(to: target, options: .atomic)
            }
            let keptVersions = ArtifactLimits().keptVersions
            for incoming in artifacts {
                guard let position = index.artifacts.firstIndex(where: { $0.path == incoming.path }) else {
                    var artifact = incoming
                    if let retired = index.retiredNumbers?[incoming.path] {
                        artifact.versions = incoming.versions.numbered(after: retired)
                    }
                    index.artifacts.append(artifact)
                    index.retiredNumbers?[incoming.path] = nil
                    continue
                }
                // The same owner key removed again: its history continues the kept one. Versions
                // already there came from an earlier removal that crashed before deleting the owner.
                let existing = index.artifacts[position]
                let fresh = incoming.versions.filter { version in
                    !existing.versions.contains { $0.sha256 == version.sha256 && $0.publishedAt == version.publishedAt }
                }
                var versions = existing.versions + fresh.numbered(after: existing.latest.number)
                if versions.count > keptVersions {
                    versions.removeFirst(versions.count - keptVersions)
                }
                index.artifacts[position] = Artifact(
                    path: existing.path, title: incoming.title, titleIsExplicit: incoming.titleIsExplicit,
                    kind: existing.kind, versions: versions, isKept: true)
            }
            try PersistenceStore().write(origin, to: originURL(in: kept.directory))
            try kept.saveIndex(index)
            kept.removeUnreferencedBlobs(index)
        }
    }

    /// Removes `directory` and its ancestors while they are empty, stopping at
    /// `root`. `rmdir` refuses a directory that is not empty, so a nested
    /// owner's store, or one created meanwhile, stays.
    private static func removeEmptyDirectories(from directory: URL, upTo root: URL) {
        let rootComponents = root.standardizedFileURL.pathComponents
        var current = directory.standardizedFileURL
        while current.pathComponents.count > rootComponents.count,
              current.pathComponents.starts(with: rootComponents),
              rmdir(current.path) == 0 {
            current = current.deletingLastPathComponent()
        }
    }

    private func publishUnwrapped(relativePath: String, bytes: Data, title: String?, note: String?,
                                  sessionId: String?, at date: Date) throws -> ArtifactPublication {
        var index = try files.loadIndex()
        let hash = WorktreeFileVersion.contentHash(of: bytes)
        let position = index.artifacts.firstIndex { $0.path == relativePath }
        let clampedTitle = title.map(ArtifactTitle.clamp)

        if let position, index.artifacts[position].latest.sha256 == hash {
            var artifact = index.artifacts[position]
            if let clampedTitle, clampedTitle != artifact.title || !artifact.titleIsExplicit {
                artifact.title = clampedTitle
                artifact.titleIsExplicit = true
                index.artifacts[position] = artifact
                try files.saveIndex(index)
            }
            return ArtifactPublication(artifact: artifact, version: artifact.latest, unchanged: true)
        }

        let blob = files.blobsURL.appendingPathComponent(hash)
        if !FileManager.default.fileExists(atPath: blob.path) {
            try FileManager.default.createDirectory(at: files.blobsURL, withIntermediateDirectories: true)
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
            path: relativePath, title: resolvedTitle, titleIsExplicit: explicit, kind: kind, versions: versions,
            isKept: existing?.isKept ?? false)
        if let position {
            index.artifacts[position] = artifact
        } else {
            index.artifacts.append(artifact)
            // The artifact carries the numbering again.
            index.retiredNumbers?[relativePath] = nil
        }
        // Save before deleting: a crash leaves an extra blob, never a missing one.
        try files.saveIndex(index)
        files.removeUnreferencedBlobs(index)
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
}

/// The files of one store directory, shared by the actor and the static owner
/// removal, which works on two stores at once.
struct ArtifactStoreFiles: Sendable {
    struct Index: Codable {
        var schema = 1
        var artifacts: [Artifact] = []
        /// The last Version number of each deleted path. A path published again
        /// continues after it, so a card for a deleted Version never opens
        /// another file's bytes. Optional so older indexes decode.
        var retiredNumbers: [String: Int]?
    }

    let directory: URL
    private let persistence = PersistenceStore()

    var indexURL: URL { directory.appendingPathComponent("index.json") }
    var blobsURL: URL { directory.appendingPathComponent("blobs", isDirectory: true) }

    init(directory: URL) {
        self.directory = directory
    }

    /// Runs `body` holding an exclusive `flock` on `index.lock`, so a load,
    /// change, save and garbage collection never interleave with another
    /// process using this store: Alas Dev and the release app share the data
    /// directory. Reads pass `creating: false` and skip the lock while the
    /// store does not exist, so looking never creates one.
    func withLock<T>(creating: Bool = true, _ body: () throws -> T) throws -> T {
        guard let lock = try lockDescriptor(creating: creating) else { return try body() }
        defer {
            _ = flock(lock, LOCK_UN)
            close(lock)
        }
        return try body()
    }

    /// The locked descriptor of `index.lock`, or nil for a read of a store that
    /// does not exist. An owner removal unlinks the file while holding it, so a
    /// process that waited on that inode retries on the current file: a lock on
    /// an unlinked inode excludes nobody who opens the new one.
    private func lockDescriptor(creating: Bool) throws -> Int32? {
        let fileManager = FileManager.default
        let path = ArtifactStore.lockURL(in: directory).path
        while true {
            guard creating || fileManager.fileExists(atPath: directory.path) else { return nil }
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            // `open` with O_CREAT and no O_TRUNC: every process locks the same
            // inode. `FileManager.createFile` replaces the file, so two racers
            // could each lock a different one. Read-only, because `flock` needs no
            // write access and closing a writable descriptor raises inotify's
            // IN_CLOSE_WRITE, which would wake the library watching this directory.
            let lock = open(path, O_RDONLY | O_CREAT | O_CLOEXEC, 0o600)
            guard lock >= 0 else {
                throw ArtifactPublishError.storeFailed("cannot open the lock of the artifact store at \(directory.path)")
            }
            guard flock(lock, LOCK_EX) == 0 else {
                close(lock)
                throw ArtifactPublishError.storeFailed("cannot lock the artifact store at \(directory.path)")
            }
            var held = stat()
            var current = stat()
            guard fstat(lock, &held) == 0 else {
                _ = flock(lock, LOCK_UN)
                close(lock)
                throw ArtifactPublishError.storeFailed("cannot inspect the lock of the artifact store at \(directory.path)")
            }
            if stat(path, &current) == 0, current.st_dev == held.st_dev, current.st_ino == held.st_ino {
                return lock
            }
            _ = flock(lock, LOCK_UN)
            close(lock)
        }
    }

    func loadIndex() throws -> Index {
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

    func saveIndex(_ index: Index) throws {
        try persistence.write(index, to: indexURL)
    }

    func removeUnreferencedBlobs(_ index: Index) {
        let named = Set(index.artifacts.flatMap { $0.versions.map(\.sha256) })
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: blobsURL.path) else { return }
        for name in names where !named.contains(name) {
            try? fileManager.removeItem(at: blobsURL.appendingPathComponent(name))
        }
    }

    /// Removes the artifact at `path` and every blob no other Version names,
    /// and returns the saved index. Call under the lock. Throws
    /// `ArtifactPublishError.notFound` for an unknown path.
    func deleteArtifact(path: String) throws -> Index {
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
        return index
    }

    /// The index goes first, so a crash midway leaves unnamed blobs, never an
    /// index naming missing ones. The lock goes last.
    func removeStoreFiles() throws {
        let fileManager = FileManager.default
        for url in [indexURL, blobsURL, ArtifactStore.originURL(in: directory), ArtifactStore.lockURL(in: directory)]
            where fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
    }
}

private extension [ArtifactVersion] {
    /// Renumbered from `base + 1` unless they already come after it, so a
    /// history appended to another never repeats a number.
    func numbered(after base: Int) -> [ArtifactVersion] {
        guard let first, first.number <= base else { return self }
        return enumerated().map { offset, version in
            ArtifactVersion(
                number: base + 1 + offset, sha256: version.sha256, byteSize: version.byteSize,
                publishedAt: version.publishedAt, sessionId: version.sessionId, note: version.note)
        }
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
