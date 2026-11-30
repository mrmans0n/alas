import Foundation
import Observation
import AlasPlatform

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
    @ObservationIgnored private var runningRefresh: Task<Void, Never>?
    @ObservationIgnored private var needsAnotherRefresh = false

    public init(ownerKey: String, store: ArtifactStore) {
        self.ownerKey = ownerKey
        self.store = store
    }

    /// Reads the index once; a failed read leaves the list empty.
    public func load() async {
        guard !isLoaded else { return }
        await reload()
    }

    /// Reads the index again. Another process (Alas Dev beside the release
    /// app, or the instance a mirrored session is driven by) may have
    /// published since; a failed read keeps what is shown.
    public func reload() async {
        if let artifacts = try? await store.artifacts() { self.artifacts = artifacts }
        isLoaded = true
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
    /// publishes the result. A call during a refresh asks for one more pass
    /// and waits for it, so a burst of events never stacks scans.
    public func refreshFolder() async {
        if let runningRefresh {
            needsAnotherRefresh = true
            await runningRefresh.value
            return
        }
        let refresh = Task {
            repeat {
                needsAnotherRefresh = false
                await refreshFolderOnce()
            } while needsAnotherRefresh
            // Cleared in the same main-actor step as the last check, so a later call starts a new pass.
            runningRefresh = nil
        }
        runningRefresh = refresh
        await refresh.value
    }

    private func refreshFolderOnce() async {
        guard let folderURL else { return }
        let artifacts = artifacts
        let limit = store.limits.maxVersionBytes
        let cached = workingCopies
        let (listing, states, updated) = await Task.detached {
            var copies = cached
            let listing = ArtifactFolderScan.scan(folder: folderURL)
            let entries = Dictionary(listing.entries.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
            var states: [String: ArtifactWorkingCopyState] = [:]
            for artifact in artifacts {
                states[artifact.path] = copies.state(
                    of: artifact, entry: entries[artifact.path], folder: folderURL, limit: limit)
            }
            return (listing, states, copies)
        }.value
        // The folder may have been swapped while the scan ran.
        guard self.folderURL == folderURL else { return }
        workingCopies = updated
        guard listing != folder || states != workingCopyStates else { return }
        folder = listing
        workingCopyStates = states
        folderRevision += 1
    }

    public func publish(relativePath: String, file: URL, title: String?, note: String?,
                        sessionId: String?) async throws -> ArtifactPublication {
        let publication = try await store.publish(
            relativePath: relativePath, file: file, title: title, note: note, sessionId: sessionId, at: Date())
        await reload()
        await refreshFolder()
        return publication
    }

    /// Removes the Artifact's Versions from the store; the file stays.
    public func delete(path: String) async throws {
        try await store.delete(path: path)
        await reload()
        await refreshFolder()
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
            let resolved = try ArtifactPathPolicy.resolve(path, folder: folderURL).get()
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
