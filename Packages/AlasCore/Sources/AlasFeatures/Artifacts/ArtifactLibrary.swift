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
    @ObservationIgnored private let store: ArtifactStore
    @ObservationIgnored private var storeWatcher: WorktreeWatcher?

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

    public func publish(relativePath: String, file: URL, title: String?, note: String?,
                        sessionId: String?) async throws -> ArtifactPublication {
        let publication = try await store.publish(
            relativePath: relativePath, file: file, title: title, note: note, sessionId: sessionId, at: Date())
        await reload()
        return publication
    }

    public func data(path: String, version: Int) async throws -> Data {
        try await store.data(path: path, version: version)
    }

    public func artifact(path: String) -> Artifact? {
        artifacts.first { $0.path == path }
    }
}
