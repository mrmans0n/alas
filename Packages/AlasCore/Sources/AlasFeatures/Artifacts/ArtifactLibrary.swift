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

    public init(ownerKey: String, store: ArtifactStore, listingLimit: Int = ArtifactFolderScan.limit) {
        self.ownerKey = ownerKey
        self.store = store
        self.listingLimit = listingLimit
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
    public func attachFolder(_ folder: URL) {
        guard folderURL != folder else { return }
        folderURL = folder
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
        let limit = store.limits.maxVersionBytes
        let cached = workingCopies
        let listingLimit = listingLimit
        let (listing, states, updated) = await Task.detached {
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
        // The folder may have been swapped while the scan ran.
        guard self.folderURL == folderURL else { return }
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

    public func publish(relativePath: String, file: URL, title: String?, note: String?,
                        sessionId: String?) async throws -> ArtifactPublication {
        let publication = try await store.publish(
            relativePath: relativePath, file: file, title: title, note: note, sessionId: sessionId, at: Date())
        await reload()
        return publication
    }

    /// `bytes` already read, as from a Machine.
    public func publish(relativePath: String, bytes: Data, title: String?, note: String?,
                        sessionId: String?) async throws -> ArtifactPublication {
        let publication = try await store.publish(
            relativePath: relativePath, bytes: bytes, title: title, note: note, sessionId: sessionId, at: Date())
        await reload()
        return publication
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
        let limit = store.limits.maxVersionBytes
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

    public func artifact(path: String) -> Artifact? {
        artifacts.first { $0.path == path }
    }
}
