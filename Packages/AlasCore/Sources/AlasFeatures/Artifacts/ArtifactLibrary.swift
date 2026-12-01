import Foundation
import Observation
import AlasPlatform
import AlasRemoteKit

/// The artifacts of one Session Owner, as the views read them.
@MainActor
@Observable
public final class ArtifactLibrary {
    public let ownerKey: String
    public private(set) var artifacts: [Artifact] = []
    public private(set) var isLoaded = false
    /// `.empty` until the first refresh.
    public private(set) var folder: ArtifactFolderListing = .empty
    /// By published path.
    public private(set) var workingCopyStates: [String: ArtifactWorkingCopyState] = [:]
    /// Goes up when a refresh finds the listing or a working copy changed; an open Working copy reloads on it.
    public private(set) var folderRevision = 0
    /// The owner's Artifacts Folder; nil until the app attaches one.
    public private(set) var folderURL: URL?
    @ObservationIgnored private let store: ArtifactStore
    @ObservationIgnored private var storeWatcher: WorktreeWatcher?
    @ObservationIgnored private var workingCopies = ArtifactWorkingCopies()
    /// The pass running now, or the last one queued; a new call chains after it.
    @ObservationIgnored private var runningRefresh: Task<Void, Never>?
    /// A pass queued behind the running one that has not started; later calls share it.
    @ObservationIgnored private var pendingRefresh: Task<Void, Never>?
    @ObservationIgnored private let listingLimit: Int
    /// Set when the attached folder is on a Machine (a virtual `RemotePath`).
    @ObservationIgnored private var remoteFolder: RemoteArtifactFolder?
    @ObservationIgnored private let remoteRunner: RemoteArtifactFolder.Runner

    /// `remoteRunner` runs the listing and read scripts for a folder on a Machine.
    public init(ownerKey: String, store: ArtifactStore, listingLimit: Int = ArtifactFolderScan.limit,
                remoteRunner: @escaping RemoteArtifactFolder.Runner = RemoteArtifactFolder.ssh) {
        self.ownerKey = ownerKey
        self.store = store
        self.listingLimit = listingLimit
        self.remoteRunner = remoteRunner
    }

    /// The store's limit; on a Machine never more than the bounded SSH read takes.
    private var versionLimit: Int {
        let limit = store.limits.maxVersionBytes
        return remoteFolder == nil ? limit : min(limit, RemoteWorktreeFileAccess.maxFileBytes)
    }

    /// Reads the index once; a failed read leaves the list empty.
    public func load() async {
        guard !isLoaded else { return }
        await reload()
    }

    /// Reads the index again. Another process (Alas Dev beside the release
    /// app, or the instance a mirrored session is driven by) may have
    /// published since; a failed read keeps what is shown. When the list
    /// changed and a folder is attached, working copies are compared again:
    /// states computed before the index loaded would call every file missing.
    public func reload() async {
        let before = artifacts
        if let artifacts = try? await store.artifacts() { self.artifacts = artifacts }
        isLoaded = true
        if folderURL != nil, artifacts != before { await refreshFolder() }
    }

    /// Reloads whenever the store's directory changes on disk, so a publish
    /// from another process reaches cards and open tabs here.
    public func followStore() {
        guard storeWatcher == nil else { return }
        try? FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        // Taking the store's lock is not a change; only index and blob writes
        // are. Events carry the real path (`/private/var/…` on macOS), so both
        // spellings are ignored.
        let lock = ArtifactStore.lockURL(in: store.directory)
        var ignored = [lock.path]
        if let real = realpath(store.directory.path, nil) {
            ignored.append(ArtifactStore.lockURL(in: URL(fileURLWithPath: String(cString: real))).path)
            free(real)
        }
        let watcher = WorktreeWatcher(path: store.directory, watchesGitDir: false, ignoredPathPrefixes: ignored)
        // Another instance's publish may name a file already in the folder,
        // which raises no folder event; `reload` compares its working copy.
        watcher.onChange = { [weak self] in
            Task { await self?.reload() }
        }
        watcher.start()
        storeWatcher = watcher
    }

    /// Sets `folderURL`, then refreshes. Attaching the same folder again does nothing.
    /// A virtual `RemotePath` folder is on a Machine: listed and read over SSH.
    public func attachFolder(_ folder: URL) {
        guard folderURL != folder else { return }
        folderURL = folder
        remoteFolder = RemoteArtifactFolder(virtualFolder: folder.standardizedFileURL.path, runner: remoteRunner)
        workingCopies = ArtifactWorkingCopies()
        Task { await refreshFolder() }
    }

    /// Scans the folder and compares working copies off the main actor, then
    /// publishes the result. A call waits for at most the running pass and
    /// one pass that starts after it; calls arriving before that pass starts
    /// share it, so a burst of events never stacks scans.
    public func refreshFolder() async {
        if let pendingRefresh {
            await pendingRefresh.value
            return
        }
        let previous = runningRefresh
        let refresh = Task {
            await previous?.value
            // Started: a later call queues a new pass behind this one.
            if previous != nil { pendingRefresh = nil }
            await refreshFolderOnce()
        }
        if previous != nil { pendingRefresh = refresh }
        runningRefresh = refresh
        await refresh.value
        if runningRefresh == refresh { runningRefresh = nil }
    }

    private func refreshFolderOnce() async {
        guard let folderURL else { return }
        let artifacts = artifacts
        let limit = versionLimit
        let cached = workingCopies
        let listingLimit = listingLimit
        let scanned: (ArtifactFolderListing, [String: ArtifactWorkingCopyState], ArtifactWorkingCopies)?
        if let remoteFolder {
            // An unreachable Machine keeps what is shown.
            scanned = try? await Task.detached {
                try await Self.scan(
                    remoteFolder, artifacts: artifacts, copies: cached, limit: limit, listingLimit: listingLimit)
            }.value
        } else {
            scanned = await Task.detached {
                var copies = cached
                let listing = ArtifactFolderScan.scan(folder: folderURL, limit: listingLimit)
                let entries = Dictionary(listing.entries.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
                var states: [String: ArtifactWorkingCopyState] = [:]
                for artifact in artifacts {
                    // A truncated listing may leave a published file out; it is missing only if it is not on disk.
                    let entry = entries[artifact.path] ?? Self.entry(path: artifact.path, folder: folderURL)
                    states[artifact.path] = copies.state(of: artifact, entry: entry, folder: folderURL, limit: limit)
                }
                return (listing, states, copies)
            }.value
        }
        // The folder may have been swapped while the scan ran.
        guard case let (listing, states, updated)? = scanned, self.folderURL == folderURL else { return }
        // A published file outside a truncated listing can change while its state
        // stays `.edited`; its record still moves, and an open tab must reload.
        let comparedChanged = !updated.recordsMatch(workingCopies)
        workingCopies = updated
        guard listing != folder || states != workingCopyStates || comparedChanged else { return }
        folder = listing
        workingCopyStates = states
        folderRevision += 1
    }

    /// The published file as the scan would list it, by the same rules as publishing:
    /// a visible regular file inside the folder, not a symlink, under the
    /// published spelling. After a case-only rename it is missing, and the
    /// renamed file is listed as its own entry.
    private nonisolated static func entry(path: String, folder: URL) -> ArtifactFolderEntry? {
        guard case .success(let resolved) = ArtifactPathPolicy.resolveExact(path, folder: folder),
              let values = try? resolved.file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        else { return nil }
        return ArtifactFolderEntry(
            path: path, kind: ArtifactKind.of(path: path), byteSize: values.fileSize ?? 0,
            modifiedAt: values.contentModificationDate ?? .distantPast)
    }

    /// A folder on a Machine: one listing command, then a contained read of each
    /// published file whose size or modification time changed. Throws when ssh fails.
    private nonisolated static func scan(
        _ remote: RemoteArtifactFolder, artifacts: [Artifact], copies: ArtifactWorkingCopies, limit: Int,
        listingLimit: Int
    ) async throws -> (ArtifactFolderListing, [String: ArtifactWorkingCopyState], ArtifactWorkingCopies) {
        var copies = copies
        let listing = try await ArtifactFolderScan.scan(remote, limit: listingLimit)
        let entries = Dictionary(listing.entries.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        var states: [String: ArtifactWorkingCopyState] = [:]
        for artifact in artifacts {
            // The listing names every file: past the limit, it is in `unlisted`.
            let entry = entries[artifact.path] ?? listing.unlisted[artifact.path]
            states[artifact.path] = try await copies.state(of: artifact, entry: entry, limit: limit) { path in
                guard case .ok(let byteSize, let bytes) = try await remote.read(path, maxBytes: limit),
                      byteSize <= limit
                else { return nil }
                return bytes
            }
        }
        return (listing, states, copies)
    }

    public func publish(relativePath: String, file: URL, title: String?, note: String?,
                        sessionId: String?) async throws -> ArtifactPublication {
        let publication = try await store.publish(
            relativePath: relativePath, file: file, title: title, note: note, sessionId: sessionId, at: Date())
        await reloadAfterPublish()
        return publication
    }

    /// `bytes` already read, as from a Machine.
    public func publish(relativePath: String, bytes: Data, title: String?, note: String?,
                        sessionId: String?) async throws -> ArtifactPublication {
        let publication = try await store.publish(
            relativePath: relativePath, bytes: bytes, title: title, note: note, sessionId: sessionId, at: Date())
        await reloadAfterPublish()
        return publication
    }

    /// `reload`, and a folder on a Machine is scanned even when the index did not
    /// change: it has no watcher, so a publish is when it catches up.
    private func reloadAfterPublish() async {
        let before = artifacts
        await reload()
        if remoteFolder != nil, artifacts == before { await refreshFolder() }
    }

    /// Throws `ArtifactPublishError.notFound` for an unknown path.
    public func setKept(path: String, kept: Bool) async throws {
        try await store.setKept(path: path, kept: kept)
        await reload()
    }

    /// Removes the Artifact's Versions from the store; the file stays.
    public func delete(path: String) async throws {
        try await store.delete(path: path)
        await reload()
    }

    public func data(path: String, version: Int) async throws -> Data {
        try await store.data(path: path, version: version)
    }

    /// The file as it is on disk, through `ArtifactPathPolicy` and bounded by
    /// the version limit. Throws `ArtifactPublishError`.
    public func workingCopyData(path: String) async throws -> Data {
        guard let folderURL else { throw ArtifactPublishError.notFound("no artifacts folder is attached") }
        let limit = versionLimit
        if let remoteFolder { return try await Self.workingCopyData(path: path, remote: remoteFolder, limit: limit) }
        return try await Task.detached {
            let resolved = try ArtifactPathPolicy.resolveExact(path, folder: folderURL).get()
            let handle: FileHandle
            do {
                handle = try FileHandle(forReadingFrom: resolved.file)
            } catch {
                throw ArtifactPublishError.unreadable("cannot open \(resolved.file.path): \(error.localizedDescription)")
            }
            defer { try? handle.close() }
            let bytes: Data
            do {
                bytes = try handle.read(upToCount: limit + 1) ?? Data()
            } catch {
                throw ArtifactPublishError.unreadable("cannot read \(resolved.file.path): \(error.localizedDescription)")
            }
            if bytes.count > limit {
                let size = (try? FileManager.default.attributesOfItem(atPath: resolved.file.path)[.size] as? Int) ?? nil
                throw ArtifactPublishError.tooLarge(limit: limit, actual: size ?? bytes.count)
            }
            return bytes
        }.value
    }

    /// As `resolveExact`, on a Machine: the listed spelling only, read through
    /// the bounded contained read.
    private nonisolated static func workingCopyData(path: String, remote: RemoteArtifactFolder,
                                                    limit: Int) async throws -> Data {
        let resolved = try RemoteArtifactPathPolicy.resolve(path, folder: remote.folder).get()
        guard resolved.relativePath == path else {
            throw ArtifactPublishError.notFound("\(path) is no longer in the folder under that name")
        }
        return try await RemoteArtifactPathPolicy.read(
            resolved, folder: remote.folder, host: remote.host, maxBytes: limit
        ) { _, path, _, maxBytes in
            try await remote.read(path, maxBytes: maxBytes)
        }
    }

    public func artifact(path: String) -> Artifact? {
        artifacts.first { $0.path == path }
    }
}
