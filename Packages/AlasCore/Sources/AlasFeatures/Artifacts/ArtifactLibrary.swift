import Foundation
import Observation

/// The artifacts of one Session Owner, as the views read them.
@MainActor
@Observable
public final class ArtifactLibrary {
    public let ownerKey: String
    public private(set) var artifacts: [Artifact] = []
    public private(set) var isLoaded = false
    @ObservationIgnored private let store: ArtifactStore

    public init(ownerKey: String, store: ArtifactStore) {
        self.ownerKey = ownerKey
        self.store = store
    }

    /// Reads the index once; a failed read leaves the list empty.
    public func load() async {
        guard !isLoaded else { return }
        artifacts = (try? await store.artifacts()) ?? []
        isLoaded = true
    }

    public func publish(relativePath: String, file: URL, title: String?, note: String?,
                        sessionId: String?) async throws -> ArtifactPublication {
        let publication = try await store.publish(
            relativePath: relativePath, file: file, title: title, note: note, sessionId: sessionId, at: Date())
        artifacts = (try? await store.artifacts()) ?? artifacts
        return publication
    }

    public func data(path: String, version: Int) async throws -> Data {
        try await store.data(path: path, version: version)
    }

    public func artifact(path: String) -> Artifact? {
        artifacts.first { $0.path == path }
    }
}
