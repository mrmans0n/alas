import Testing
import Foundation
@testable import AlasCore

/// An owner root under the temporary directory with an Artifacts Folder that
/// holds every case the path policy tests need.
private struct ArtifactFolderFixture {
    let root: URL
    let folder: URL

    init() throws {
        let fileManager = FileManager.default
        root = fileManager.temporaryDirectory.appendingPathComponent("alas-artifacts-\(UUID().uuidString)")
        folder = ArtifactPathPolicy.folder(ownerRoot: root)
        try fileManager.createDirectory(at: folder.appendingPathComponent("reports"), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: folder.appendingPathComponent(".cache"), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: root.appendingPathComponent("outside"), withIntermediateDirectories: true)
        try Data("<title>Status</title>".utf8).write(to: folder.appendingPathComponent("status.html"))
        try Data("# Q3".utf8).write(to: folder.appendingPathComponent("reports/q3.md"))
        try Data("hidden".utf8).write(to: folder.appendingPathComponent(".hidden.html"))
        try Data("cached".utf8).write(to: folder.appendingPathComponent(".cache/a.html"))
        try Data("secret".utf8).write(to: root.appendingPathComponent(".alas/secret.txt"))
        try Data("key".utf8).write(to: root.appendingPathComponent("outside/id"))
        try fileManager.createSymbolicLink(
            at: folder.appendingPathComponent("keys"), withDestinationURL: root.appendingPathComponent("outside"))
        try fileManager.createSymbolicLink(
            at: folder.appendingPathComponent("link.html"), withDestinationURL: folder.appendingPathComponent("status.html"))
    }

    /// Replaces `$ROOT` with the owner root, so arguments can spell absolute paths.
    func spell(_ path: String) -> String {
        path.replacingOccurrences(of: "$ROOT", with: root.path)
    }

    func resolve(_ path: String) -> Result<ArtifactPathPolicy.Resolved, ArtifactPublishError> {
        ArtifactPathPolicy.resolve(spell(path), folder: folder)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

@Suite struct ArtifactPathPolicyTests {
    @Test(arguments: [
        ("status.html", "status.html"),
        ("$ROOT/.alas/artifacts/status.html", "status.html"),
        ("./status.html", "status.html"),
        ("reports/../status.html", "status.html"),
        ("reports/q3.md", "reports/q3.md"),
    ])
    func resolvesPathsInsideTheFolder(path: String, relativePath: String) throws {
        let fixture = try ArtifactFolderFixture()
        defer { fixture.remove() }
        let resolved = try fixture.resolve(path).get()
        #expect(resolved.relativePath == relativePath)
        #expect(FileManager.default.contentsEqual(
            atPath: resolved.file.path, andPath: fixture.folder.appendingPathComponent(relativePath).path))
    }

    @Test(arguments: [
        "../secret.txt",
        "$ROOT/.alas/secret.txt",
        "keys/id",
    ])
    func refusesPathsThatLeaveTheFolder(path: String) throws {
        let fixture = try ArtifactFolderFixture()
        defer { fixture.remove() }
        let result = fixture.resolve(path)
        guard case .failure(.outsideArtifactsFolder) = result else {
            Issue.record("expected outside_artifacts_folder, got \(result)")
            return
        }
    }

    /// The folder is named through a symlinked parent and the file through the
    /// real one, as `/tmp` and `/private/tmp` name one directory.
    @Test func acceptsAFolderSpelledThroughASymlinkedParent() throws {
        let fixture = try ArtifactFolderFixture()
        defer { fixture.remove() }
        let alias = fixture.root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.root)
        let folder = ArtifactPathPolicy.folder(ownerRoot: alias)
        let resolved = try ArtifactPathPolicy.resolve(fixture.spell("$ROOT/.alas/artifacts/status.html"), folder: folder).get()
        #expect(resolved.relativePath == "status.html")
    }

    @Test(arguments: [
        ("missing.html", "not_found"),
        ("link.html", "symlink"),
        ("reports", "unreadable"),
        (".hidden.html", "not_found"),
        (".cache/a.html", "not_found"),
        ("", "not_found"),
        ("  ", "not_found"),
    ])
    func refusesWhatIsNotAPlainVisibleFile(path: String, code: String) throws {
        let fixture = try ArtifactFolderFixture()
        defer { fixture.remove() }
        let result = fixture.resolve(path)
        guard case .failure(let error) = result else {
            Issue.record("expected \(code), got \(result)")
            return
        }
        #expect(error.code == code)
        #expect(error.reply == "\(code): \(error.message)")
    }

    private static var temporaryVolumeIgnoresCase: Bool {
        let values = try? FileManager.default.temporaryDirectory
            .resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        return values?.volumeSupportsCaseSensitiveNames == false
    }

    @Test(.enabled(if: temporaryVolumeIgnoresCase))
    func identityUsesTheSpellingOnDisk() throws {
        let fixture = try ArtifactFolderFixture()
        defer { fixture.remove() }
        #expect(try fixture.resolve("STATUS.html").get().relativePath == "status.html")
    }
}

@Suite struct ArtifactPublishErrorTests {
    @Test func tooLargeNamesTheSizeAndTheLimit() {
        let error = ArtifactPublishError.tooLarge(limit: 16_777_216, actual: 18_874_368)
        #expect(error.reply == "too_large: the file is 18874368 bytes; the limit is 16777216")
    }
}

@Suite struct ArtifactKindTests {
    @Test(arguments: [
        ("a.html", ArtifactKind.html), ("a.HTM", .html),
        ("a.md", .markdown), ("a.markdown", .markdown), ("a.mdx", .markdown),
        ("a.png", .image), ("a.svg", .image), ("a.HEIC", .image),
        ("a.pdf", .other), ("a", .other), ("a.json", .other),
    ])
    func kindFromExtension(path: String, kind: ArtifactKind) {
        #expect(ArtifactKind.of(path: path) == kind)
    }

    @Test func anUnknownKindReadsBackAsOther() throws {
        #expect(try JSONDecoder().decode(ArtifactKind.self, from: Data(#""slides""#.utf8)) == .other)
        #expect(try JSONDecoder().decode(ArtifactKind.self, from: Data(#""markdown""#.utf8)) == .markdown)
    }
}

@Suite struct ArtifactTitleTests {
    private static let longTitle = String(repeating: "a", count: 300)

    @Test(arguments: [
        (Data("<html><head><TITLE>\n Migration &amp; status </TITLE>".utf8), ArtifactKind.html, "status.html",
         "Migration & status"),
        (Data("<html><body><h1>Status</h1></body></html>".utf8), .html, "status.html", "status.html"),
        (Data("```\n# not this\n```\n\n# Root cause\n".utf8), .markdown, "notes.md", "Root cause"),
        (Data("## Sub\nbody\n".utf8), .markdown, "notes.md", "notes.md"),
        (Data((String(repeating: " ", count: 65_536) + "<title>Late</title>").utf8), .html, "late.html", "late.html"),
        (Data("<title>\(longTitle)</title>".utf8), .html, "long.html", String(repeating: "a", count: 120)),
        (Data("<title>Picture</title>".utf8), .image, "a.png", "a.png"),
        (Data("# Heading".utf8), .other, "a.pdf", "a.pdf"),
    ])
    func derivesATitle(bytes: Data, kind: ArtifactKind, fileName: String, title: String) {
        #expect(ArtifactTitle.derive(from: bytes, kind: kind, fileName: fileName) == title)
    }
}

/// A store on a fresh temporary directory, and a way to write source files
/// into a second one.
private struct ArtifactStoreFixture {
    let directory: URL
    let sources: URL
    let store: ArtifactStore

    init(limits: ArtifactLimits = ArtifactLimits()) throws {
        let temporary = FileManager.default.temporaryDirectory
        directory = temporary.appendingPathComponent("alas-artifact-store-\(UUID().uuidString)")
        sources = temporary.appendingPathComponent("alas-artifact-sources-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        store = ArtifactStore(directory: directory, limits: limits)
    }

    func write(_ name: String, _ text: String) throws -> URL {
        let url = sources.appendingPathComponent(UUID().uuidString + "-" + name)
        try Data(text.utf8).write(to: url)
        return url
    }

    func publish(_ path: String, _ text: String, title: String? = nil, note: String? = nil) async throws
        -> ArtifactPublication
    {
        try await store.publish(
            relativePath: path, file: write((path as NSString).lastPathComponent, text),
            title: title, note: note, sessionId: "s1", at: Date())
    }

    var blobs: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("blobs").path)) ?? []
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: sources)
    }
}

@Suite struct ArtifactStoreTests {
    @Test func publishingNumbersVersionsAndKeepsTheirBytes() async throws {
        let fixture = try ArtifactStoreFixture()
        defer { fixture.remove() }
        let first = try await fixture.publish("status.html", "one")
        let second = try await fixture.publish("status.html", "two")
        #expect(first.version.number == 1)
        #expect(second.version.number == 2)
        #expect(!first.unchanged && !second.unchanged)
        #expect(try await fixture.store.data(path: "status.html", version: 1) == Data("one".utf8))
        #expect(try await fixture.store.data(path: "status.html", version: 2) == Data("two".utf8))
        let artifacts = try await fixture.store.artifacts()
        #expect(artifacts.count == 1)
        #expect(artifacts.first?.versions.map(\.number) == [1, 2])
        #expect(artifacts.first?.kind == .html)
    }

    @Test func unchangedContentAddsNoVersion() async throws {
        let fixture = try ArtifactStoreFixture()
        defer { fixture.remove() }
        _ = try await fixture.publish("status.html", "one")
        let again = try await fixture.publish("status.html", "one")
        #expect(again.unchanged)
        #expect(again.version.number == 1)
        #expect(try await fixture.store.artifacts().first?.versions.count == 1)
        let renamed = try await fixture.publish("status.html", "one", title: "Renamed")
        #expect(renamed.unchanged)
        let artifact = try #require(try await fixture.store.artifacts().first)
        #expect(artifact.versions.count == 1)
        #expect(artifact.title == "Renamed")
    }

    @Test func aDerivedTitleFollowsTheContentAndAnExplicitOneStays() async throws {
        let fixture = try ArtifactStoreFixture()
        defer { fixture.remove() }
        _ = try await fixture.publish("status.html", "<title>A</title>")
        #expect(try await fixture.publish("status.html", "<title>B</title>").artifact.title == "B")
        _ = try await fixture.publish("status.html", "<title>X</title>", title: "Mine")
        #expect(try await fixture.publish("status.html", "<title>C</title>").artifact.title == "Mine")
    }

    @Test func retentionKeepsTheNewestAndNumberingGoesOn() async throws {
        let fixture = try ArtifactStoreFixture(limits: ArtifactLimits(keptVersions: 3))
        defer { fixture.remove() }
        for text in ["1", "2", "3", "4", "5"] {
            _ = try await fixture.publish("status.html", text)
        }
        #expect(try await fixture.store.artifacts().first?.versions.map(\.number) == [3, 4, 5])
        let missing = await #expect(throws: ArtifactPublishError.self) {
            try await fixture.store.data(path: "status.html", version: 1)
        }
        #expect(missing?.code == "not_found")
        #expect(fixture.blobs.count == 3)
        #expect(try await fixture.publish("status.html", "6").version.number == 6)
    }

    @Test func equalContentIsStoredOnce() async throws {
        let fixture = try ArtifactStoreFixture()
        defer { fixture.remove() }
        _ = try await fixture.publish("a.html", "same")
        _ = try await fixture.publish("b.html", "same")
        #expect(fixture.blobs.count == 1)
        #expect(try await fixture.store.artifacts().count == 2)
    }

    @Test func oversizedFilesAreRefusedWithoutReadingThem() async throws {
        let fixture = try ArtifactStoreFixture(limits: ArtifactLimits(maxVersionBytes: 8))
        defer { fixture.remove() }
        await #expect(throws: ArtifactPublishError.tooLarge(limit: 8, actual: 9)) {
            try await fixture.publish("big.html", "123456789")
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
        #expect(try await fixture.publish("big.html", "12345678").version.number == 1)
    }

    private static func versionJSON(_ number: Int) -> String {
        #"{"number":\#(number),"sha256":"x","byteSize":1,"publishedAt":"2026-11-30T00:00:00Z"}"#
    }

    @Test(arguments: [
        "{",
        #"{"schema":1,"artifacts":[{"path":"status.html","title":"S","titleIsExplicit":false,"kind":"html","versions":[]}]}"#,
        #"{"schema":1,"artifacts":[{"path":"status.html","title":"S","titleIsExplicit":false,"kind":"html","versions":["#
            + versionJSON(2) + "," + versionJSON(1) + "]}]}",
    ])
    func aDamagedIndexFailsThePublish(contents: String) async throws {
        let fixture = try ArtifactStoreFixture()
        defer { fixture.remove() }
        _ = try await fixture.publish("status.html", "one")
        let index = fixture.directory.appendingPathComponent("index.json")
        try Data(contents.utf8).write(to: index)
        do {
            _ = try await fixture.publish("status.html", "two")
            Issue.record("the publish succeeded over a damaged index")
        } catch let error as ArtifactPublishError {
            #expect(error.code == "store_failed")
        }
        #expect(try Data(contentsOf: index) == Data(contents.utf8))
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
        #expect(!names.contains { $0.hasPrefix("index.json.broken-") })
    }

    @Test func concurrentPublishesNumberInOrder() async throws {
        let fixture = try ArtifactStoreFixture()
        defer { fixture.remove() }
        let one = try fixture.write("status.html", "one")
        let two = try fixture.write("status.html", "two")
        let store = fixture.store
        async let first = store.publish(
            relativePath: "status.html", file: one, title: nil, note: nil, sessionId: "a", at: Date())
        async let second = store.publish(
            relativePath: "status.html", file: two, title: nil, note: nil, sessionId: "b", at: Date())
        let numbers = try await [first.version.number, second.version.number].sorted()
        #expect(numbers == [1, 2])
        #expect(try await store.artifacts().first?.versions.map(\.number) == [1, 2])
    }

    /// Two stores on one directory stand in for two app instances sharing the data directory.
    @Test func storesOfTwoInstancesNeverLoseAPublish() async throws {
        let fixture = try ArtifactStoreFixture(limits: ArtifactLimits(keptVersions: 100))
        defer { fixture.remove() }
        let other = ArtifactStore(directory: fixture.directory, limits: ArtifactLimits(keptVersions: 100))
        let files = try (0..<40).map { try fixture.write("status.html", "content \($0)") }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (offset, file) in files.enumerated() {
                let store = offset.isMultiple(of: 2) ? fixture.store : other
                group.addTask {
                    _ = try await store.publish(
                        relativePath: "status.html", file: file, title: nil, note: nil, sessionId: nil, at: Date())
                }
            }
            try await group.waitForAll()
        }
        let versions = try #require(try await fixture.store.artifacts().first?.versions)
        #expect(versions.map(\.number) == Array(1...40))
        for version in versions {
            _ = try await other.data(path: "status.html", version: version.number)
        }
    }

    @MainActor
    @Test func aLibraryFollowsPublishesFromAnotherInstance() async throws {
        let fixture = try ArtifactStoreFixture()
        defer { fixture.remove() }
        let library = ArtifactLibrary(ownerKey: "owner", store: fixture.store)
        await library.load()
        library.followStore()
        let other = ArtifactStore(directory: fixture.directory)
        _ = try await other.publish(
            relativePath: "status.html", file: fixture.write("status.html", "one"), title: nil, note: nil,
            sessionId: nil, at: Date())
        let deadline = ContinuousClock.now + .seconds(60)
        while library.artifact(path: "status.html") == nil {
            try #require(ContinuousClock.now < deadline, "the library never saw the other instance's publish")
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(library.artifact(path: "status.html")?.latest.number == 1)
    }

    @Test func aLongNoteIsCut() async throws {
        let fixture = try ArtifactStoreFixture()
        defer { fixture.remove() }
        let note = String(repeating: "e\u{301}", count: 300)
        let publication = try await fixture.publish("status.html", "one", note: note)
        #expect(publication.version.note?.unicodeScalars.count == 500)
        #expect(try await fixture.store.artifacts().first?.latest.note?.unicodeScalars.count == 500)
    }
}

@Suite struct ACPArtifactCardPlacementTests {
    private static let cardA = ACPArtifactReference(
        id: UUID(), path: "a.html", version: 1, title: "A", kind: .html,
        byteSize: 1, publishedAt: Date(timeIntervalSince1970: 0))
    private static let cardB = ACPArtifactReference(
        id: UUID(), path: "b.html", version: 1, title: "B", kind: .html,
        byteSize: 1, publishedAt: Date(timeIntervalSince1970: 0))
    private static let user = ACPMessage.user(id: UUID(), text: "Go", attachments: [])
    private static let notice = ACPMessage.systemNotice(id: UUID(), text: "Note")

    @Test(arguments: [
        ([], "a.html", .append),
        ([user, .artifact(cardA)], "a.html", .replace(index: 1, id: cardA.id)),
        ([user, .artifact(cardA)], "b.html", .append),
        ([user, .artifact(cardA), user], "a.html", .append),
        ([user, .artifact(cardA), notice, .artifact(cardB)], "a.html", .replace(index: 1, id: cardA.id)),
    ] as [([ACPMessage], String, ACPArtifactCardPlacement)])
    func placement(messages: [ACPMessage], path: String, expected: ACPArtifactCardPlacement) {
        #expect(ACPArtifactCardPlacement.of(path: path, in: messages) == expected)
    }
}
