import Testing
import Foundation
@testable import AlasCore
@testable import AlasFeatures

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

    /// A name the scan listed acts on that file, never on the one its trimmed spelling names.
    @Test func exactResolutionKeepsTheListedName() throws {
        let folder = try ArtifactScratchFolder()
        defer { folder.remove() }
        try folder.write(" report.md", "spaced")
        try folder.write("report.md", "plain")
        #expect(try ArtifactPathPolicy.resolveExact(" report.md", folder: folder.url).get().relativePath == " report.md")
        try FileManager.default.removeItem(at: folder.url.appendingPathComponent(" report.md"))
        #expect(throws: ArtifactPublishError.self) {
            try ArtifactPathPolicy.resolveExact(" report.md", folder: folder.url).get()
        }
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

@Suite struct ArtifactExportNameTests {
    @Test(arguments: [
        ("status.html", nil, "status.html"),
        ("status.html", 3, "status-v3.html"),
        ("reports/q3.md", 1, "q3-v1.md"),
        ("Makefile", 2, "Makefile-v2"),
    ] as [(String, Int?, String)])
    func fileNames(path: String, version: Int?, fileName: String) {
        #expect(ArtifactExportName.fileName(path: path, version: version) == fileName)
    }
}

/// A fresh temporary folder with helpers to write files at chosen times.
private struct ArtifactScratchFolder {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("alas-artifact-folder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    @discardableResult
    func write(_ path: String, _ text: String, at seconds: TimeInterval = 0) throws -> URL {
        let file = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_000_000 + seconds)], ofItemAtPath: file.path)
        return file
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}

@Suite struct ArtifactFolderScanTests {
    @Test func listsVisibleFilesNewestFirst() throws {
        let folder = try ArtifactScratchFolder()
        defer { folder.remove() }
        try folder.write("a.html", "a", at: 1)
        try folder.write("reports/q3.md", "# Q3", at: 3)
        try folder.write("img.png", "png!", at: 2)
        let listing = ArtifactFolderScan.scan(folder: folder.url)
        #expect(listing.entries.map(\.path) == ["reports/q3.md", "img.png", "a.html"])
        #expect(listing.entries.map(\.kind) == [.markdown, .image, .html])
        #expect(listing.entries.map(\.byteSize) == [4, 4, 1])
        #expect(!listing.isTruncated)
    }

    @Test(arguments: [".hidden.html", ".cache/a.html", "link.html", "dir-link", "empty/"])
    func skipsWhatCannotBePublished(name: String) throws {
        let folder = try ArtifactScratchFolder()
        let outside = try ArtifactScratchFolder()
        defer {
            folder.remove()
            outside.remove()
        }
        try folder.write("a.html", "a")
        let fileManager = FileManager.default
        switch name {
        case "link.html":
            try fileManager.createSymbolicLink(
                at: folder.url.appendingPathComponent(name), withDestinationURL: folder.url.appendingPathComponent("a.html"))
        case "dir-link":
            try outside.write("x.html", "x")
            try fileManager.createSymbolicLink(at: folder.url.appendingPathComponent(name), withDestinationURL: outside.url)
        case "empty/":
            try fileManager.createDirectory(at: folder.url.appendingPathComponent(name), withIntermediateDirectories: true)
        default:
            try folder.write(name, "hidden")
        }
        #expect(ArtifactFolderScan.scan(folder: folder.url).entries.map(\.path) == ["a.html"])
    }

    @Test func cutsAtTheLimitAndSaysSo() throws {
        let folder = try ArtifactScratchFolder()
        defer { folder.remove() }
        try folder.write("a.html", "a", at: 1)
        try folder.write("b.html", "b", at: 2)
        try folder.write("c.html", "c", at: 3)
        let listing = ArtifactFolderScan.scan(folder: folder.url, limit: 2)
        #expect(listing.entries.map(\.path) == ["c.html", "b.html"])
        #expect(listing.isTruncated)
        #expect(listing.contains(path: "a.html"))
    }

    @Test func aMissingFolderScansEmpty() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("alas-missing-\(UUID().uuidString)")
        #expect(ArtifactFolderScan.scan(folder: missing) == .empty)
    }

    /// The Machine's listing script, run by a local `/bin/sh`, lists what the local scan lists.
    @Test func aMachineFolderListsWhatTheLocalScanLists() async throws {
        let folder = try ArtifactScratchFolder()
        let outside = try ArtifactScratchFolder()
        defer {
            folder.remove()
            outside.remove()
        }
        try folder.write("a.html", "a", at: 1)
        try folder.write("new\nline.md", "new", at: 2)
        try folder.write("reports/q 3.md", "# Q3", at: 3)
        try folder.write(".hidden.html", "hidden", at: 4)
        try folder.write(".cache/c.html", "cached", at: 4)
        try folder.write("reports/.drafts/d.md", "draft", at: 4)
        try outside.write("x.html", "x", at: 5)
        let fileManager = FileManager.default
        try fileManager.createSymbolicLink(
            at: folder.url.appendingPathComponent("link.html"), withDestinationURL: folder.url.appendingPathComponent("a.html"))
        try fileManager.createSymbolicLink(at: folder.url.appendingPathComponent("dir-link"), withDestinationURL: outside.url)
        try fileManager.createDirectory(at: folder.url.appendingPathComponent("empty"), withIntermediateDirectories: true)
        #expect(mkfifo(folder.url.appendingPathComponent("pipe").path, 0o600) == 0)
        let remote = try await ArtifactFolderScan.scan(machineFolder(folder.url))
        let local = ArtifactFolderScan.scan(folder: folder.url)
        #expect(remote.entries.map(\.path) == ["reports/q 3.md", "a.html"])
        // Except names with a line break, which a Machine leaves out.
        #expect(remote.entries == local.entries.filter { !$0.path.contains("\n") })
    }

    @Test func aMachineFolderCutsAtTheLimit() async throws {
        let folder = try ArtifactScratchFolder()
        defer { folder.remove() }
        try folder.write("a.html", "a", at: 1)
        try folder.write("b.html", "b", at: 2)
        try folder.write("c.html", "c", at: 3)
        let listing = try await ArtifactFolderScan.scan(machineFolder(folder.url), limit: 2)
        #expect(listing.entries.map(\.path) == ["c.html", "b.html"])
        #expect(listing.unlisted.keys.sorted() == ["a.html"])
    }

    @Test func aMissingMachineFolderScansEmpty() async throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("alas-missing-\(UUID().uuidString)")
        #expect(try await ArtifactFolderScan.scan(machineFolder(missing)) == .empty)
    }

    @Test func anUnreachableMachineFails() async {
        let folder = RemoteArtifactFolder(host: machineHost, folder: "/.alas-remote/\(machineHost)/w/.alas/artifacts") { _, _ in
            ProcessResultData(exitCode: 255, stdout: Data(), stderr: "Connection refused")
        }
        await #expect(throws: RemoteFileAccessError.connectionFailed("Connection refused")) {
            try await ArtifactFolderScan.scan(folder)
        }
    }

    @Test func theMachineListingKeepsOnlyWhatTheScanWouldList() {
        var output = Data()
        for record in ["3 1000001.5 a b.md", "4 1000002 new\nline.md", "1 1000003 .hidden.html", "1 1000003 dir/.x/y.md",
                       "1 1000003 ../up.md", "1 1000003 /abs.md", "1 1000003 a//b.md", "1 1000003 ", "x 1000003 bad.md",
                       "1 nan nan.md", "1 no-time.md", ""] {
            output.append(Data(record.utf8))
            output.append(0)
        }
        output.append(contentsOf: Array("1 1000003 ".utf8) + [0xFF, 0xFE, 0])
        #expect(RemoteArtifactFolder.parseListing(output) == [
            RemoteArtifactFolder.File(path: "a b.md", byteSize: 3, modifiedAt: Date(timeIntervalSince1970: 1_000_001.5)),
        ])
    }
}

@Suite struct RemoteArtifactFolderRemovalTests {
    @Test func removesARegularFileInsideTheFolder() async throws {
        let fixture = try ArtifactFolderFixture()
        defer { fixture.remove() }
        try await machineFolder(fixture.folder).remove("reports/q3.md")
        #expect(!FileManager.default.fileExists(atPath: fixture.folder.appendingPathComponent("reports/q3.md").path))
        #expect(FileManager.default.fileExists(atPath: fixture.folder.appendingPathComponent("status.html").path))
    }

    /// Nothing but the listed regular file is ever deleted: not a symlink nor
    /// what it points at, not a directory, not a path leaving the folder.
    @Test(arguments: [
        ("link.html", RemoteArtifactFolder.RemovalError.symlink("link.html")),
        ("keys", .symlink("keys")),
        ("keys/id", .outsideFolder("keys/id")),
        ("../secret.txt", .outsideFolder("../secret.txt")),
        ("reports", .notAFile("reports")),
        ("pipe", .notAFile("pipe")),
        ("missing.html", .missing("missing.html")),
        ("reports\n/q3.md", .notAFile("reports\n/q3.md")),
    ])
    func refusesWhatIsNotAPlainFileInTheFolder(path: String, error: RemoteArtifactFolder.RemovalError) async throws {
        let fixture = try ArtifactFolderFixture()
        defer { fixture.remove() }
        #expect(mkfifo(fixture.folder.appendingPathComponent("pipe").path, 0o600) == 0)
        let survivors = ["status.html", "reports/q3.md", "link.html", "keys/id", "pipe", "../secret.txt"]

        await #expect(throws: error) {
            try await machineFolder(fixture.folder).remove(path)
        }

        for survivor in survivors {
            let url = fixture.folder.appendingPathComponent(survivor)
            #expect((try? FileManager.default.attributesOfItem(atPath: url.path)) != nil, "\(survivor) was removed")
        }
    }

    /// A listed folder replaced by a symlink to another folder since the
    /// listing leads neither the Working copy nor Delete to that folder's file.
    @Test func aFolderReplacedByASymlinkIsNeitherReadNorDeleted() async throws {
        let fixture = try ArtifactFolderFixture()
        defer { fixture.remove() }
        let fileManager = FileManager.default
        let other = fixture.folder.appendingPathComponent("other")
        try fileManager.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("# Other".utf8).write(to: other.appendingPathComponent("q3.md"))
        try fileManager.removeItem(at: fixture.folder.appendingPathComponent("reports"))
        try fileManager.createSymbolicLink(
            at: fixture.folder.appendingPathComponent("reports"), withDestinationURL: other)

        let outcome = try await machineFolder(fixture.folder).read("reports/q3.md", maxBytes: 1024)
        guard case .symlink = outcome else {
            Issue.record("expected symlink, got \(outcome)")
            return
        }
        await #expect(throws: RemoteArtifactFolder.RemovalError.symlink("reports/q3.md")) {
            try await machineFolder(fixture.folder).remove("reports/q3.md")
        }
        #expect(fileManager.fileExists(atPath: other.appendingPathComponent("q3.md").path))
    }

    /// A deleted folder took the file with it, so a published row can still lose its Versions.
    @Test func aFolderThatIsGoneHasNoFile() async throws {
        let fixture = try ArtifactFolderFixture()
        defer { fixture.remove() }
        try FileManager.default.removeItem(at: fixture.folder)
        await #expect(throws: RemoteArtifactFolder.RemovalError.missing("status.html")) {
            try await machineFolder(fixture.folder).remove("status.html")
        }
    }

    /// A folder that is there but cannot be entered is a failure, not a
    /// missing file. Root enters any folder.
    @Test(.enabled(if: getuid() != 0)) func aFolderThatCannotBeEnteredFails() async throws {
        let fixture = try ArtifactFolderFixture()
        let fileManager = FileManager.default
        try fileManager.setAttributes([.posixPermissions: 0], ofItemAtPath: fixture.folder.path)
        defer {
            try? fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.folder.path)
            fixture.remove()
        }
        let error = await #expect(throws: RemoteArtifactFolder.RemovalError.self) {
            try await machineFolder(fixture.folder).remove("status.html")
        }
        guard case .failed("status.html", _) = error else {
            Issue.record("expected a failure, got \(String(describing: error))")
            return
        }
    }

    @Test func anUnreachableMachineFails() async {
        let folder = RemoteArtifactFolder(host: machineHost, folder: "/.alas-remote/\(machineHost)/w/.alas/artifacts") { _, _ in
            ProcessResultData(exitCode: 255, stdout: Data(), stderr: "Connection refused")
        }
        await #expect(throws: RemoteFileAccessError.connectionFailed("Connection refused")) {
            try await folder.remove("a.html")
        }
    }
}

private let machineHost = "example.com"

/// Runs a Machine script in a local `/bin/sh`, with the host's virtual prefix
/// stripped as the SSH boundary strips it.
private let localShell: RemoteArtifactFolder.Runner = { host, command in
    try await Process.runData("/bin/sh", args: ["-c", RemotePath.stripping(host: host, in: command)])
}

/// `url` as Alas addresses it on `machineHost`.
private func machineURL(_ url: URL) -> URL {
    URL(fileURLWithPath: RemotePath.virtual(host: machineHost, realPath: url.path))
}

private func machineFolder(_ url: URL) -> RemoteArtifactFolder {
    RemoteArtifactFolder(host: machineHost, folder: machineURL(url).path, runner: localShell)
}

/// A local-shell Machine that can go offline, counting the file reads it ran.
private final class LocalShellRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var offlineValue = false
    private var readCount = 0
    var isOffline: Bool {
        get { lock.withLock { offlineValue } }
        set { lock.withLock { offlineValue = newValue } }
    }

    var reads: Int { lock.withLock { readCount } }

    var runner: RemoteArtifactFolder.Runner {
        { [self] host, command in
            if isOffline { return ProcessResultData(exitCode: 255, stdout: Data(), stderr: "Connection refused") }
            if command.contains("head -c") { lock.withLock { readCount += 1 } }
            return try await localShell(host, command)
        }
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

    /// A Version whose blob is gone is not found; one whose blob is there but
    /// cannot be read is unreadable, not missing.
    @Test(.enabled(if: getuid() != 0, "root reads a file without permissions"))
    func aMissingBlobIsNotFoundAndAnUnreadableOneIsUnreadable() async throws {
        let fixture = try ArtifactStoreFixture()
        defer { fixture.remove() }
        let blobs = fixture.directory.appendingPathComponent("blobs")
        let missing = try await fixture.publish("missing.html", "gone")
        try FileManager.default.removeItem(at: blobs.appendingPathComponent(missing.version.sha256))
        await #expect(throws: ArtifactPublishError.notFound("the bytes of missing.html version 1 are missing")) {
            try await fixture.store.data(path: "missing.html", version: 1)
        }

        let locked = try await fixture.publish("locked.html", "locked")
        let blob = blobs.appendingPathComponent(locked.version.sha256)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: blob.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: blob.path) }
        do {
            _ = try await fixture.store.data(path: "locked.html", version: 1)
            Issue.record("expected an unreadable blob to throw")
        } catch ArtifactPublishError.unreadable {
        } catch {
            Issue.record("expected unreadable, got \(error)")
        }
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
        let folder = try ArtifactScratchFolder()
        defer {
            fixture.remove()
            folder.remove()
        }
        let file = try folder.write("status.html", "one")
        let library = ArtifactLibrary(ownerKey: "owner", store: fixture.store)
        await library.load()
        library.attachFolder(folder.url)
        await library.refreshFolder()
        library.followStore()
        let other = ArtifactStore(directory: fixture.directory)
        _ = try await other.publish(
            relativePath: "status.html", file: file, title: nil, note: nil, sessionId: nil, at: Date())
        let deadline = ContinuousClock.now + .seconds(60)
        while library.workingCopyStates["status.html"] == nil {
            try #require(ContinuousClock.now < deadline, "the library never compared the other instance's publish")
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(library.artifact(path: "status.html")?.latest.number == 1)
        #expect(library.workingCopyStates["status.html"] == .same)
    }

    @Test func aLongNoteIsCut() async throws {
        let fixture = try ArtifactStoreFixture()
        defer { fixture.remove() }
        let note = String(repeating: "e\u{301}", count: 300)
        let publication = try await fixture.publish("status.html", "one", note: note)
        #expect(publication.version.note?.unicodeScalars.count == 500)
        #expect(try await fixture.store.artifacts().first?.latest.note?.unicodeScalars.count == 500)
    }

    @Test func deleteRemovesVersionsAndUnusedBlobs() async throws {
        let fixture = try ArtifactStoreFixture()
        defer { fixture.remove() }
        _ = try await fixture.publish("a.html", "first")
        _ = try await fixture.publish("a.html", "shared")
        _ = try await fixture.publish("b.html", "shared")
        #expect(fixture.blobs.count == 2)
        try await fixture.store.delete(path: "a.html")
        #expect(try await fixture.store.artifacts().map(\.path) == ["b.html"])
        #expect(fixture.blobs == [WorktreeFileVersion.contentHash(of: Data("shared".utf8))])
        let missing = await #expect(throws: ArtifactPublishError.self) {
            try await fixture.store.delete(path: "a.html")
        }
        #expect(missing?.code == "not_found")
        // Published again, the path continues after its deleted Versions: an old
        // card asking for v2 must not open the new file's bytes.
        let republished = try await fixture.publish("a.html", "new")
        #expect(republished.version.number == 3)
    }

    @Test func anIndexWithoutKeepDecodesUnkept() async throws {
        let fixture = try ArtifactStoreFixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        let index = #"{"schema":1,"artifacts":[{"path":"status.html","title":"S","titleIsExplicit":false,"kind":"html","versions":["#
            + Self.versionJSON(1) + "]}]}"
        try Data(index.utf8).write(to: fixture.directory.appendingPathComponent("index.json"))
        let artifacts = try await fixture.store.artifacts()
        #expect(artifacts.map(\.path) == ["status.html"])
        #expect(artifacts.first?.isKept == false)
    }

    @Test func keepIsStoredAndUnknownPathsAreRefused() async throws {
        let fixture = try ArtifactStoreFixture()
        defer { fixture.remove() }
        _ = try await fixture.publish("a.html", "one")
        try await fixture.store.setKept(path: "a.html", kept: true)
        #expect(try await ArtifactStore(directory: fixture.directory).artifacts().first?.isKept == true)
        #expect(try await fixture.publish("a.html", "two").artifact.isKept)
        try await fixture.store.setKept(path: "a.html", kept: false)
        #expect(try await ArtifactStore(directory: fixture.directory).artifacts().first?.isKept == false)
        let missing = await #expect(throws: ArtifactPublishError.self) {
            try await fixture.store.setKept(path: "b.html", kept: true)
        }
        #expect(missing?.code == "not_found")
    }

    @Test func removingAnOwnerKeepsOnlyKeptArtifacts() async throws {
        let area = try ArtifactOwnersFixture()
        defer { area.remove() }
        try await area.publish("a.html", "one", owner: "/r")
        try await area.publish("a.html", "two", owner: "/r")
        try await area.publish("b.html", "other", owner: "/r")
        try await area.store("/r").setKept(path: "a.html", kept: true)
        try area.removeOwner("/r")

        let kept = ArtifactStore(directory: area.keptDirectory("/r"))
        let artifacts = try await kept.artifacts()
        #expect(artifacts.map(\.path) == ["a.html"])
        #expect(artifacts.first?.versions.map(\.number) == [1, 2])
        #expect(artifacts.first?.isKept == true)
        #expect(try await kept.data(path: "a.html", version: 1) == Data("one".utf8))
        #expect(try await kept.data(path: "a.html", version: 2) == Data("two".utf8))
        #expect(ArtifactStore.origin(in: area.keptDirectory("/r")) == area.origin("/r"))
        #expect(try area.names(in: area.keptDirectory("/r").appendingPathComponent("blobs")).count == 2)
        let owner = area.ownerDirectory("/r")
        #expect(try area.names(in: owner).sorted() == ["index.json", "index.lock"])
        #expect(try await area.store("/r").artifacts().isEmpty)
        #expect(ArtifactStore.origin(in: owner) == nil)
    }

    /// Session databases outlive a worktree: a card of the removed owner must
    /// never open the bytes of an owner recreated at the same path.
    @Test func aRecreatedOwnerContinuesTheNumbering() async throws {
        let area = try ArtifactOwnersFixture()
        defer { area.remove() }
        try await area.publish("a.html", "one", owner: "/r")
        try await area.publish("a.html", "two", owner: "/r")
        try area.removeOwner("/r")
        let tombstone = try Data(contentsOf: area.ownerDirectory("/r").appendingPathComponent("index.json"))
        try area.removeOwner("/r")
        #expect(try Data(contentsOf: area.ownerDirectory("/r").appendingPathComponent("index.json")) == tombstone)

        let recreated = ArtifactStore(directory: area.ownerDirectory("/r"))
        let file = try area.sources.write("again.html", "new")
        let publication = try await recreated.publish(
            relativePath: "a.html", file: file, title: nil, note: nil, sessionId: nil, at: Date())
        #expect(publication.version.number == 3)
        let missing = await #expect(throws: ArtifactPublishError.self) {
            try await recreated.data(path: "a.html", version: 1)
        }
        #expect(missing?.code == "not_found")
    }

    @Test func removingAnOwnerThatNeverPublishedPrunesItsDirectories() throws {
        let area = try ArtifactOwnersFixture()
        defer { area.remove() }
        try FileManager.default.createDirectory(at: area.ownerDirectory("/e/.worktrees/x"), withIntermediateDirectories: true)
        try area.removeOwner("/e/.worktrees/x")
        #expect(FileManager.default.fileExists(atPath: area.ownersRoot.path))
        #expect(try area.names(in: area.ownersRoot).isEmpty)
    }

    @Test func removingAnOwnerLeavesNestedOwnersAlone() async throws {
        let area = try ArtifactOwnersFixture()
        defer { area.remove() }
        let nested = "/r/.worktrees/a"
        try await area.publish("a.html", "parent", owner: "/r")
        try await area.publish("b.html", "nested", owner: nested)
        try area.removeOwner("/r")

        #expect(try await area.store(nested).artifacts().map(\.path) == ["b.html"])
        #expect(try await area.store(nested).data(path: "b.html", version: 1) == Data("nested".utf8))
        #expect(try area.names(in: area.ownerDirectory("/r")).sorted() == [".worktrees", "index.json", "index.lock"])

        try area.removeOwner(nested)
        #expect(try await area.store(nested).artifacts().isEmpty)
        #expect(try await area.store("/r").artifacts().isEmpty)
        #expect(try area.names(in: area.ownerDirectory(nested)).sorted() == ["index.json", "index.lock"])
    }

    @Test func removingTheSameOwnerAgainContinuesItsKeptHistory() async throws {
        let area = try ArtifactOwnersFixture()
        defer { area.remove() }
        try await area.publish("a.html", "one", owner: "/r")
        try await area.publish("a.html", "two", owner: "/r")
        try await area.store("/r").setKept(path: "a.html", kept: true)
        try area.removeOwner("/r")
        try await area.publish("a.html", "three", owner: "/r")
        try await area.store("/r").setKept(path: "a.html", kept: true)
        try area.removeOwner("/r")

        let kept = ArtifactStore(directory: area.keptDirectory("/r"))
        let artifacts = try await kept.artifacts()
        #expect(artifacts.map(\.path) == ["a.html"])
        #expect(artifacts.first?.versions.map(\.number) == [1, 2, 3])
        #expect(try await kept.data(path: "a.html", version: 1) == Data("one".utf8))
        #expect(try await kept.data(path: "a.html", version: 3) == Data("three".utf8))
    }

    @Test func removingWithoutAKeptAreaKeepsNothing() async throws {
        let area = try ArtifactOwnersFixture()
        defer { area.remove() }
        try await area.publish("a.html", "one", owner: "/r")
        try await area.store("/r").setKept(path: "a.html", kept: true)
        try area.removeOwner("/r", keeping: false)
        #expect(try area.names(in: area.ownerDirectory("/r")).sorted() == ["index.json", "index.lock"])
        #expect(!FileManager.default.fileExists(atPath: area.root.url.appendingPathComponent("kept").path))
    }

    /// A removal that saved the kept store but crashed before deleting the
    /// owner's files runs again on the next removal.
    @Test func removingAnOwnerAgainAfterACrashAddsNothing() async throws {
        let area = try ArtifactOwnersFixture()
        defer { area.remove() }
        try await area.publish("a.html", "one", owner: "/r")
        try await area.publish("a.html", "two", owner: "/r")
        try await area.store("/r").setKept(path: "a.html", kept: true)
        let backup = area.sources.url.appendingPathComponent("owner-backup")
        try FileManager.default.copyItem(at: area.ownerDirectory("/r"), to: backup)
        try area.removeOwner("/r")
        try FileManager.default.removeItem(at: area.ownerDirectory("/r"))
        try FileManager.default.copyItem(at: backup, to: area.ownerDirectory("/r"))
        try area.removeOwner("/r")

        let kept = ArtifactStore(directory: area.keptDirectory("/r"))
        #expect(try await kept.artifacts().first?.versions.map(\.number) == [1, 2])
        #expect(try await kept.data(path: "a.html", version: 2) == Data("two".utf8))
        #expect(try await area.store("/r").artifacts().isEmpty)
    }

    /// An owner removal unlinks `index.lock` while holding it. A locker that
    /// opened that file and waits on it must not enter when it is released while
    /// a newcomer holds the recreated file. Every step waits on an observed
    /// state, never on time.
    @Test func aLockerWaitingOnAnUnlinkedLockWaitsForItsReplacement() throws {
        let fixture = try ArtifactStoreFixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        let files = ArtifactStoreFiles(directory: fixture.directory)
        let path = ArtifactStore.lockURL(in: fixture.directory).path
        let stale = try Self.lockFile(path)
        let staleInode = try Self.inode(of: stale)
        let race = LockRace()
        let finished = DispatchSemaphore(value: 0)
        // Its own thread: the global queue's few threads can all be blocked
        // by other tests for longer than the wait below allows.
        Thread.detachNewThread {
            race.finish(sawNewcomer: try? files.withLock { race.newcomerHolds })
            finished.signal()
        }

        try Self.waitUntil { Self.isOpen(staleInode, except: stale) }
        #expect(unlink(path) == 0)
        let newcomer = try Self.lockFile(path)
        let newInode = try Self.inode(of: newcomer)
        race.newcomerHolds = true
        Self.release(stale)
        // The waiter either entered (the race) or reopened the new file to wait on it.
        try Self.waitUntil { race.isFinished || Self.isOpen(newInode, except: newcomer) }
        race.newcomerHolds = false
        Self.release(newcomer)
        finished.wait()
        #expect(race.result == .some(false))
    }

    private final class LockRace: @unchecked Sendable {
        private let lock = NSLock()
        private var holds = false
        private var outcome: Bool??

        var newcomerHolds: Bool {
            get { lock.withLock { holds } }
            set { lock.withLock { holds = newValue } }
        }

        var isFinished: Bool { lock.withLock { outcome != nil } }
        var result: Bool? { lock.withLock { outcome ?? nil } }

        func finish(sawNewcomer: Bool?) {
            lock.withLock { outcome = .some(sawNewcomer) }
        }
    }

    private struct Inode: Equatable {
        let device: dev_t
        let number: ino_t
    }

    private static func lockFile(_ path: String) throws -> Int32 {
        let descriptor = open(path, O_RDONLY | O_CREAT | O_CLOEXEC, 0o600)
        try #require(descriptor >= 0)
        try #require(flock(descriptor, LOCK_EX) == 0)
        return descriptor
    }

    private static func release(_ descriptor: Int32) {
        _ = flock(descriptor, LOCK_UN)
        close(descriptor)
    }

    private static func inode(of descriptor: Int32) throws -> Inode {
        var info = stat()
        try #require(fstat(descriptor, &info) == 0)
        return Inode(device: info.st_dev, number: info.st_ino)
    }

    /// Whether a descriptor of this process other than `except` names `inode`.
    private static func isOpen(_ inode: Inode, except: Int32) -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd")) ?? []
        return names.compactMap(Int32.init).contains { descriptor in
            guard descriptor != except else { return false }
            var info = stat()
            return fstat(descriptor, &info) == 0 && Inode(device: info.st_dev, number: info.st_ino) == inode
        }
    }

    private static func waitUntil(_ condition: () -> Bool) throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "the waiting locker never reached the expected state")
            sched_yield()
        }
    }
}

/// An artifacts root whose owner stores are keyed like worktree paths, and
/// the kept area of one scope.
private struct ArtifactOwnersFixture {
    let root: ArtifactScratchFolder
    let sources: ArtifactScratchFolder

    init() throws {
        root = try ArtifactScratchFolder()
        sources = try ArtifactScratchFolder()
    }

    var ownersRoot: URL { Paths.artifactsOwnersRoot(root: root.url) }

    func ownerDirectory(_ key: String) -> URL {
        Paths.artifactsDir(forOwnerKey: key, root: root.url)
    }

    func keptDirectory(_ key: String) -> URL {
        Paths.artifactsKeptDir(scope: "project-p", ownerKey: key, root: root.url)
    }

    func store(_ key: String) -> ArtifactStore {
        ArtifactStore(directory: ownerDirectory(key))
    }

    func origin(_ key: String) -> ArtifactOrigin {
        ArtifactOrigin(
            ownerKey: key, displayName: (key as NSString).lastPathComponent, removedAt: Date(timeIntervalSince1970: 1_000_000))
    }

    func publish(_ path: String, _ text: String, owner key: String) async throws {
        let file = try sources.write(UUID().uuidString, text)
        _ = try await store(key).publish(relativePath: path, file: file, title: nil, note: nil, sessionId: nil, at: Date())
    }

    func removeOwner(_ key: String, keeping: Bool = true) throws {
        try ArtifactStore.removeOwner(
            directory: ownerDirectory(key), ownersRoot: ownersRoot, keptDirectory: keeping ? keptDirectory(key) : nil,
            origin: origin(key))
    }

    func names(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
    }

    func remove() {
        root.remove()
        sources.remove()
    }
}

private func artifact(_ path: String, latest text: String) -> Artifact {
    let data = Data(text.utf8)
    let version = ArtifactVersion(
        number: 1, sha256: WorktreeFileVersion.contentHash(of: data), byteSize: data.count,
        publishedAt: Date(timeIntervalSince1970: 0), sessionId: nil, note: nil)
    return Artifact(path: path, title: path, titleIsExplicit: false, kind: ArtifactKind.of(path: path), versions: [version])
}

private func entry(_ folder: ArtifactScratchFolder, _ path: String) throws -> ArtifactFolderEntry {
    let attributes = try FileManager.default.attributesOfItem(atPath: folder.url.appendingPathComponent(path).path)
    return ArtifactFolderEntry(
        path: path, kind: ArtifactKind.of(path: path), byteSize: try #require(attributes[.size] as? Int),
        modifiedAt: try #require(attributes[.modificationDate] as? Date))
}

/// Counts calls to the default hash, from any thread.
private final class HashCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }

    func hash(_ file: URL, limit: Int) -> String? {
        lock.withLock { value += 1 }
        return ArtifactWorkingCopies.boundedHash(file, limit: limit)
    }
}

@Suite struct ArtifactWorkingCopiesTests {
    @Test(arguments: [
        ("one", 100, ArtifactWorkingCopyState.same),
        ("two", 100, .edited),
        (nil, 100, .missing),
        ("three", 2, .unreadable),
    ] as [(String?, Int, ArtifactWorkingCopyState)])
    func workingCopyState(contents: String?, limit: Int, expected: ArtifactWorkingCopyState) throws {
        let folder = try ArtifactScratchFolder()
        defer { folder.remove() }
        var copies = ArtifactWorkingCopies()
        let found = try contents.map { text -> ArtifactFolderEntry in
            try folder.write("a.html", text)
            return try entry(folder, "a.html")
        }
        let state = copies.state(of: artifact("a.html", latest: "one"), entry: found, folder: folder.url, limit: limit)
        #expect(state == expected)
    }

    @Test func unchangedStatsSkipTheHash() throws {
        let folder = try ArtifactScratchFolder()
        defer { folder.remove() }
        let counter = HashCounter()
        var copies = ArtifactWorkingCopies(hash: { counter.hash($0, limit: $1) })
        let published = artifact("a.html", latest: "one")
        try folder.write("a.html", "one", at: 1)
        let first = try entry(folder, "a.html")
        #expect(copies.state(of: published, entry: first, folder: folder.url, limit: 100) == .same)
        #expect(copies.state(of: published, entry: first, folder: folder.url, limit: 100) == .same)
        #expect(counter.count == 1)
        try folder.write("a.html", "two", at: 2)
        let second = try entry(folder, "a.html")
        #expect(copies.state(of: published, entry: second, folder: folder.url, limit: 100) == .edited)
        #expect(counter.count == 2)
    }
}

@MainActor
@Suite struct ArtifactLibraryTests {
    @Test func refreshListsTheFolderAndMarksEditedCopies() async throws {
        let fixture = try ArtifactStoreFixture()
        let folder = try ArtifactScratchFolder()
        defer {
            fixture.remove()
            folder.remove()
        }
        let library = ArtifactLibrary(ownerKey: "owner", store: fixture.store)
        let file = try folder.write("a.html", "one", at: 1)
        _ = try await library.publish(relativePath: "a.html", file: file, title: nil, note: nil, sessionId: nil)
        library.attachFolder(folder.url)
        try folder.write("a.html", "two", at: 2)
        await library.refreshFolder()
        #expect(library.folder.entries.map(\.path) == ["a.html"])
        #expect(library.workingCopyStates["a.html"] == .edited)
        let revision = library.folderRevision
        await library.refreshFolder()
        #expect(library.folderRevision == revision)
    }

    /// A surface shown at launch attaches the folder before the index has loaded.
    @Test func loadingTheIndexAfterAttachingComparesWorkingCopies() async throws {
        let fixture = try ArtifactStoreFixture()
        let folder = try ArtifactScratchFolder()
        defer {
            fixture.remove()
            folder.remove()
        }
        let file = try folder.write("a.html", "one")
        _ = try await fixture.store.publish(
            relativePath: "a.html", file: file, title: nil, note: nil, sessionId: nil, at: Date())
        let library = ArtifactLibrary(ownerKey: "owner", store: fixture.store)
        library.attachFolder(folder.url)
        await library.refreshFolder()
        await library.load()
        #expect(library.workingCopyStates["a.html"] == .same)
    }

    @Test func workingCopyDataRefusesWhatPublishingRefuses() async throws {
        let fixture = try ArtifactStoreFixture()
        let folder = try ArtifactScratchFolder()
        defer {
            fixture.remove()
            folder.remove()
        }
        let library = ArtifactLibrary(ownerKey: "owner", store: fixture.store)
        try folder.write("a.html", "one")
        try FileManager.default.createSymbolicLink(
            at: folder.url.appendingPathComponent("link.html"), withDestinationURL: folder.url.appendingPathComponent("a.html"))
        library.attachFolder(folder.url)
        #expect(try await library.workingCopyData(path: "a.html") == Data("one".utf8))
        for (path, code) in [("../x", "outside_artifacts_folder"), ("link.html", "symlink")] {
            let error = await #expect(throws: ArtifactPublishError.self) {
                try await library.workingCopyData(path: path)
            }
            #expect(error?.code == code)
        }
    }

    /// Requests keep arriving while scans run; a call still returns after at
    /// most the pass in flight and one more.
    @Test(.timeLimit(.minutes(5)))
    func aRefreshReturnsWhileOthersKeepAsking() async throws {
        @MainActor final class Storm { var isOver = false }
        let fixture = try ArtifactStoreFixture()
        let folder = try ArtifactScratchFolder()
        defer {
            fixture.remove()
            folder.remove()
        }
        try folder.write("a.html", "one")
        let library = ArtifactLibrary(ownerKey: "owner", store: fixture.store)
        library.attachFolder(folder.url)
        let storm = Storm()
        let producer = Task {
            // Fired without awaiting, so requests land during successive scans.
            while !storm.isOver {
                Task { await library.refreshFolder() }
                await Task.yield()
            }
        }
        await library.refreshFolder()
        storm.isOver = true
        await producer.value
        #expect(library.folder.entries.map(\.path) == ["a.html"])
    }

    @Test func aPublishedFileOutsideATruncatedListingIsCompared() async throws {
        let fixture = try ArtifactStoreFixture()
        let folder = try ArtifactScratchFolder()
        defer {
            fixture.remove()
            folder.remove()
        }
        let old = try folder.write("old.html", "one", at: 1)
        try folder.write("new.html", "two", at: 2)
        let library = ArtifactLibrary(ownerKey: "owner", store: fixture.store, listingLimit: 1)
        _ = try await library.publish(relativePath: "old.html", file: old, title: nil, note: nil, sessionId: nil)
        library.attachFolder(folder.url)
        await library.refreshFolder()
        #expect(library.folder.entries.map(\.path) == ["new.html"])
        #expect(library.folder.isTruncated)
        #expect(library.workingCopyStates["old.html"] == .same)
        // Edited twice while still outside the listing: the state stays `.edited`, but
        // the revision an open tab loads by must move with the second edit too.
        try folder.write("old.html", "edit", at: 1)
        await library.refreshFolder()
        #expect(library.workingCopyStates["old.html"] == .edited)
        let revision = library.folderRevision
        try folder.write("old.html", "edited again", at: 1)
        await library.refreshFolder()
        #expect(library.folderRevision > revision)
        // An unpublished file outside the listing, edited without becoming newer.
        try folder.write("draft.md", "one", at: 0)
        await library.refreshFolder()
        let draftRevision = library.folderRevision
        try folder.write("draft.md", "one more", at: 0)
        await library.refreshFolder()
        #expect(library.folderRevision > draftRevision)
    }

    @Test func aMachineFolderIsListedAndComparedOverSSH() async throws {
        let fixture = try ArtifactStoreFixture()
        let folder = try ArtifactScratchFolder()
        defer {
            fixture.remove()
            folder.remove()
        }
        let machine = LocalShellRunner()
        let library = ArtifactLibrary(ownerKey: "owner", store: fixture.store, remoteRunner: machine.runner)
        let file = try folder.write("a.html", "one", at: 1)
        _ = try await library.publish(relativePath: "a.html", file: file, title: nil, note: nil, sessionId: nil)
        library.attachFolder(machineURL(folder.url))
        await library.refreshFolder()
        #expect(library.folder.entries.map(\.path) == ["a.html"])
        #expect(library.workingCopyStates["a.html"] == .same)
        // Unchanged size and modification time: no read.
        let reads = machine.reads
        await library.refreshFolder()
        #expect(machine.reads == reads)
        try folder.write("a.html", "two", at: 2)
        await library.refreshFolder()
        #expect(library.workingCopyStates["a.html"] == .edited)
        #expect(machine.reads == reads + 1)
        // Unreadable once, then readable with the same size and modification
        // time: read again. Root reads a mode-0 file, so it can't be made unreadable.
        guard getuid() != 0 else { return }
        try folder.write("a.html", "one", at: 3)
        let path = folder.url.appendingPathComponent("a.html").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        await library.refreshFolder()
        #expect(library.workingCopyStates["a.html"] == .unreadable)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        await library.refreshFolder()
        #expect(library.workingCopyStates["a.html"] == .same)
    }

    /// A Machine folder has no watcher: even a publish that changes nothing scans it.
    @Test func anUnchangedPublishOnAMachineRescansTheFolder() async throws {
        let fixture = try ArtifactStoreFixture()
        let folder = try ArtifactScratchFolder()
        defer {
            fixture.remove()
            folder.remove()
        }
        let library = ArtifactLibrary(ownerKey: "owner", store: fixture.store, remoteRunner: localShell)
        try folder.write("a.html", "one", at: 1)
        _ = try await library.publish(relativePath: "a.html", bytes: Data("one".utf8), title: nil, note: nil, sessionId: nil)
        library.attachFolder(machineURL(folder.url))
        await library.refreshFolder()
        #expect(library.folder.entries.map(\.path) == ["a.html"])
        try folder.write("b.html", "b", at: 2)
        let publication = try await library.publish(
            relativePath: "a.html", bytes: Data("one".utf8), title: nil, note: nil, sessionId: nil)
        #expect(publication.unchanged)
        #expect(library.folder.entries.map(\.path) == ["b.html", "a.html"])
    }

    @Test func anUnreachableMachineKeepsWhatIsShown() async throws {
        let fixture = try ArtifactStoreFixture()
        let folder = try ArtifactScratchFolder()
        defer {
            fixture.remove()
            folder.remove()
        }
        let machine = LocalShellRunner()
        let library = ArtifactLibrary(ownerKey: "owner", store: fixture.store, remoteRunner: machine.runner)
        let file = try folder.write("a.html", "one", at: 1)
        _ = try await library.publish(relativePath: "a.html", file: file, title: nil, note: nil, sessionId: nil)
        library.attachFolder(machineURL(folder.url))
        await library.refreshFolder()
        let revision = library.folderRevision
        machine.isOffline = true
        try folder.write("a.html", "two", at: 2)
        try folder.write("b.html", "b", at: 3)
        await library.refreshFolder()
        #expect(library.folder.entries.map(\.path) == ["a.html"])
        #expect(library.workingCopyStates["a.html"] == .same)
        #expect(library.folderRevision == revision)
    }

    @Test func aMachineWorkingCopyIsReadWithinTheMachineLimit() async throws {
        let fixture = try ArtifactStoreFixture()
        let folder = try ArtifactScratchFolder()
        defer {
            fixture.remove()
            folder.remove()
        }
        let library = ArtifactLibrary(ownerKey: "owner", store: fixture.store, remoteRunner: localShell)
        try folder.write("a.html", "one")
        try folder.write(".hidden.html", "hidden")
        try folder.write("big.html", String(repeating: "x", count: RemoteWorktreeFileAccess.maxFileBytes + 1))
        try FileManager.default.createSymbolicLink(
            at: folder.url.appendingPathComponent("link.html"), withDestinationURL: folder.url.appendingPathComponent("a.html"))
        library.attachFolder(machineURL(folder.url))
        #expect(try await library.workingCopyData(path: "a.html") == Data("one".utf8))
        for (path, code) in [("../x", "outside_artifacts_folder"), ("link.html", "symlink"), (" a.html", "not_found"),
                             (".hidden.html", "not_found"), ("gone.html", "not_found"), ("big.html", "too_large")] {
            let error = await #expect(throws: ArtifactPublishError.self) {
                try await library.workingCopyData(path: path)
            }
            #expect(error?.code == code, "\(path)")
        }
        await #expect(throws: ArtifactPublishError.tooLarge(
            limit: RemoteWorktreeFileAccess.maxFileBytes, actual: RemoteWorktreeFileAccess.maxFileBytes + 1)) {
            try await library.workingCopyData(path: "big.html")
        }
    }
}

@Suite struct ArtifactRailModelTests {
    private static let published = artifact("a.html", latest: "one")
    private static let keptPublished: Artifact = {
        var kept = artifact("a.html", latest: "one")
        kept.isKept = true
        return kept
    }()
    private static let keptElsewhere = ArtifactKeptItem(
        source: .removed(
            scope: "project-p",
            origin: ArtifactOrigin(
                ownerKey: "/repo/feature", displayName: "feature", removedAt: Date(timeIntervalSince1970: 1))),
        artifact: keptPublished)
    private static let fileEntry = ArtifactFolderEntry(
        path: "a.html", kind: .html, byteSize: 3, modifiedAt: Date(timeIntervalSince1970: 5))
    private static let notes = ArtifactFolderEntry(
        path: "reports/notes.md", kind: .markdown, byteSize: 7, modifiedAt: Date(timeIntervalSince1970: 9))

    private static func publishedRow(edited: Bool, fileMissing: Bool, isKept: Bool = false) -> ArtifactRailRow {
        ArtifactRailRow(
            path: "a.html", title: "a.html", kind: .html,
            status: .published(
                latest: 1, publishedAt: Date(timeIntervalSince1970: 0), edited: edited, fileMissing: fileMissing),
            isKept: isKept)
    }

    private static let notesRow = ArtifactRailRow(
        path: "reports/notes.md", title: "notes.md", kind: .markdown,
        status: .unpublished(byteSize: 7, modifiedAt: Date(timeIntervalSince1970: 9)))

    @Test(arguments: [
        ([published], [fileEntry], ["a.html": .same], false, [],
         [publishedRow(edited: false, fileMissing: false)], []),
        ([published], [fileEntry], ["a.html": .edited], false, [],
         [publishedRow(edited: true, fileMissing: false)], []),
        ([published], [], ["a.html": .missing], false, [],
         [publishedRow(edited: false, fileMissing: true)], []),
        ([], [notes], [:], false, [], [], [notesRow]),
        ([published], [notes, fileEntry], ["a.html": .same], true, [],
         [publishedRow(edited: false, fileMissing: false)], [notesRow]),
        ([keptPublished], [fileEntry], ["a.html": .same], false, [],
         [publishedRow(edited: false, fileMissing: false, isKept: true)], []),
        ([], [], [:], false, [keptElsewhere], [], []),
    ] as [([Artifact], [ArtifactFolderEntry], [String: ArtifactWorkingCopyState], Bool, [ArtifactKeptItem],
           [ArtifactRailRow], [ArtifactRailRow])])
    func railRows(artifacts: [Artifact], entries: [ArtifactFolderEntry], states: [String: ArtifactWorkingCopyState],
                  truncated: Bool, kept: [ArtifactKeptItem], published: [ArtifactRailRow],
                  unpublished: [ArtifactRailRow]) {
        let model = ArtifactRailModel.make(
            artifacts: artifacts,
            folder: ArtifactFolderListing(entries: entries, unlisted: truncated ? ["old.html": Self.fileEntry] : [:]),
            workingCopies: states, kept: kept)
        #expect(model.published == published)
        #expect(model.unpublished == unpublished)
        #expect(model.kept == kept)
        #expect(model.isTruncated == truncated)
        #expect(model.isEmpty == (published.isEmpty && unpublished.isEmpty && kept.isEmpty))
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

@Suite struct ArtifactScopeTests {
    enum Owner: CaseIterable {
        case project, linkedProject, checkoutWithAWorkspace, checkoutOfAFormerWorkspace, checkoutWithoutOne
    }

    static let workspaceID = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
    static let checkoutID = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000002")!

    @Test(arguments: Owner.allCases)
    func scopes(_ owner: Owner) {
        func checkout(workspaceID: UUID?, formerWorkspaceID: UUID? = nil) -> WorkspaceCheckout {
            WorkspaceCheckout(
                id: Self.checkoutID, workspaceID: workspaceID, formerWorkspaceID: formerWorkspaceID,
                fallbackWorkspaceName: "w", executionLocation: .local,
                branch: "b", rootPath: "/srv/w", members: [])
        }
        var project = ProjectConfig(id: "p2", name: "p2", path: "/srv/p2", color: "blue", addedAt: .distantPast)
        let (scope, expected, name): (ArtifactScope, ArtifactScope, String) = switch owner {
        case .project:
            (.of(project: project), .project("p2"), "project-p2")
        case .linkedProject:
            {
                project.linkedProjectId = "p1"
                return (.of(project: project), .project("p1"), "project-p1")
            }()
        case .checkoutWithAWorkspace:
            (.of(checkout: checkout(workspaceID: Self.workspaceID)), .workspace(Self.workspaceID),
             "workspace-aaaaaaaa-0000-0000-0000-000000000001")
        case .checkoutOfAFormerWorkspace:
            (.of(checkout: checkout(workspaceID: nil, formerWorkspaceID: Self.workspaceID)), .workspace(Self.workspaceID),
             "workspace-aaaaaaaa-0000-0000-0000-000000000001")
        case .checkoutWithoutOne:
            (.of(checkout: checkout(workspaceID: nil)), .checkout(Self.checkoutID),
             "checkout-bbbbbbbb-0000-0000-0000-000000000002")
        }
        #expect(scope == expected)
        #expect(scope.directoryName == name)
    }
}

/// A host core whose artifacts live in a scratch directory, with one local
/// Project `p` and the worktrees a test adds to it.
@MainActor
private struct ArtifactsAPIFixture {
    let root: ArtifactScratchFolder
    let sources: ArtifactScratchFolder
    let core: AlasCoreContext
    var api: ArtifactsAPI { AlasHost(core: core).artifacts }

    init() throws {
        root = try ArtifactScratchFolder()
        sources = try ArtifactScratchFolder()
        let project = ProjectConfig(id: "p", name: "p", path: "/srv/repo", color: "blue", addedAt: .distantPast)
        core = AlasCoreContext(
            projects: ProjectsManager(persistedProjects: [project]), runHistoryStore: nil, attentionStore: .scratch())
        core.artifactsRoot = root.url
    }

    @discardableResult
    func addWorktree(_ name: String) -> Worktree {
        let path = URL(fileURLWithPath: "/srv/repo/.worktrees/\(name)")
        let worktree = Worktree(
            id: Worktree.makeId(path: path), projectId: "p", name: name, branch: name, path: path, status: .clean,
            lastActivity: .distantPast)
        core.projects.insertOptimisticWorktree(worktree)
        return worktree
    }

    func publish(_ path: String, _ text: String, owner key: String) async throws {
        let file = try sources.write(UUID().uuidString, text)
        _ = try await api.library(forOwnerKey: key).publish(
            relativePath: path, file: file, title: nil, note: nil, sessionId: nil)
    }

    func remove() {
        root.remove()
        sources.remove()
    }
}

@MainActor
@Suite struct ArtifactsAPIKeepTests {
    @Test func removedOwnersKeepWhatWasKept() async throws {
        let fixture = try ArtifactsAPIFixture()
        defer { fixture.remove() }
        let owner = SessionOwnerID.worktree(Worktree.makeId(path: URL(fileURLWithPath: "/srv/repo/.worktrees/feature")))
        try await fixture.publish("a.html", "one", owner: owner.storageKey)
        try await fixture.publish("b.html", "two", owner: owner.storageKey)
        try await fixture.api.setKept(ownerKey: owner.storageKey, path: "a.html", kept: true)

        await fixture.api.removeOwner(owner, scope: .project("p"), displayName: "feature")

        let items = await fixture.api.keptArtifacts(in: .project("p"), excludingOwnerKey: nil)
        #expect(items.map(\.artifact.path) == ["a.html"])
        guard case .removed(let scope, let origin) = items.first?.source else {
            Issue.record("expected a removed owner's item, got \(String(describing: items.first?.source))")
            return
        }
        #expect(scope == "project-p")
        #expect(origin.ownerKey == owner.storageKey)
        #expect(origin.displayName == "feature")
        #expect(fixture.api.library(forOwnerKey: owner.storageKey).artifacts.isEmpty)
    }

    @Test func liveOwnersOfTheScopeShareTheirKeptArtifacts() async throws {
        let fixture = try ArtifactsAPIFixture()
        defer { fixture.remove() }
        let keeping = fixture.addWorktree("keeping")
        let other = fixture.addWorktree("other")
        try await fixture.publish("a.html", "one", owner: keeping.id)
        try await fixture.publish("b.html", "two", owner: keeping.id)
        try await fixture.api.setKept(ownerKey: keeping.id, path: "a.html", kept: true)

        let seenByOther = await fixture.api.keptArtifacts(in: .project("p"), excludingOwnerKey: other.id)
        #expect(seenByOther.map(\.artifact.path) == ["a.html"])
        #expect(seenByOther.first?.source == .owner(key: keeping.id, displayName: "keeping"))
        #expect(await fixture.api.keptArtifacts(in: .project("p"), excludingOwnerKey: keeping.id).isEmpty)
    }

    @Test func deletingTheLastKeptArtifactRemovesItsKeptStore() async throws {
        let fixture = try ArtifactsAPIFixture()
        defer { fixture.remove() }
        let key = Worktree.makeId(path: URL(fileURLWithPath: "/srv/repo/.worktrees/feature"))
        try await fixture.publish("a.html", "one", owner: key)
        try await fixture.publish("b.html", "two", owner: key)
        try await fixture.api.setKept(ownerKey: key, path: "a.html", kept: true)
        try await fixture.api.setKept(ownerKey: key, path: "b.html", kept: true)
        await fixture.api.removeOwner(.worktree(key), scope: .project("p"), displayName: "feature")
        let scopeDirectory = Paths.artifactsKeptScopeDir(scope: "project-p", root: fixture.root.url)
        let keptDirectory = Paths.artifactsKeptDir(scope: "project-p", ownerKey: key, root: fixture.root.url)

        try await fixture.api.deleteKept(scope: "project-p", ownerKey: key, path: "a.html")
        let left = ArtifactStore(directory: keptDirectory)
        #expect(try await left.artifacts().map(\.path) == ["b.html"])
        #expect(try await left.data(path: "b.html", version: 1) == Data("two".utf8))

        try await fixture.api.deleteKept(scope: "project-p", ownerKey: key, path: "b.html")
        #expect(!FileManager.default.fileExists(atPath: keptDirectory.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: scopeDirectory.path).isEmpty)
    }

    @Test func aLiveAndAGoneOwnerWithTheSameKeyListDistinctItems() {
        let kept = artifact("a.html", latest: "one")
        let origin = ArtifactOrigin(ownerKey: "/srv/w", displayName: "w", removedAt: .distantPast)
        let live = ArtifactKeptItem(source: .owner(key: "/srv/w", displayName: "w"), artifact: kept)
        let gone = ArtifactKeptItem(source: .removed(scope: "project-p", origin: origin), artifact: kept)
        #expect(live.id != gone.id)
    }
}

// MARK: - Machines

@Suite struct RemoteArtifactPathPolicyTests {
    static let folder = "/.alas-remote/mini/home/me/repo/.alas/artifacts"

    @Test(arguments: [
        ("status.html", "status.html"),
        ("  reports/q3.md\n", "reports/q3.md"),
        ("./status.html", "status.html"),
        ("reports/../status.html", "status.html"),
        ("/home/me/repo/.alas/artifacts/status.html", "status.html"),
        ("/.alas-remote/mini/home/me/repo/.alas/artifacts/reports/q3.md", "reports/q3.md"),
    ])
    func resolvesPathsInsideTheFolder(path: String, relativePath: String) throws {
        let resolved = try RemoteArtifactPathPolicy.resolve(path, folder: Self.folder).get()
        #expect(resolved.relativePath == relativePath)
        #expect(resolved.path == Self.folder + "/" + relativePath)
    }

    @Test(arguments: [
        ("../secret.txt", "outside_artifacts_folder"),
        ("reports/../../secret.txt", "outside_artifacts_folder"),
        ("/home/me/repo/.alas/secret.txt", "outside_artifacts_folder"),
        ("/home/me/repo/.alas/artifacts", "outside_artifacts_folder"),
        ("/.alas-remote/other/home/me/repo/.alas/artifacts/status.html", "outside_artifacts_folder"),
        (".hidden.html", "not_found"),
        (".cache/a.html", "not_found"),
        ("", "not_found"),
        ("  ", "not_found"),
        ("reports\n/q3.md", "not_found"),
    ])
    func refusesBeforeAnythingRunsOnTheMachine(path: String, code: String) {
        let result = RemoteArtifactPathPolicy.resolve(path, folder: Self.folder)
        guard case .failure(let error) = result else {
            Issue.record("expected \(code), got \(result)")
            return
        }
        #expect(error.code == code)
    }

    @Test func anOutsidePathNamesTheFolderOnTheMachine() {
        let result = RemoteArtifactPathPolicy.resolve("../x", folder: Self.folder)
        #expect(result == .failure(.outsideArtifactsFolder("/home/me/repo/.alas/artifacts")))
    }

    @Test(arguments: [
        (" report.md", " report.md"),
        ("reports/q3.md ", "reports/q3.md "),
        ("reports/../q3.md", "error not_found"),
        ("/home/me/repo/.alas/artifacts/q3.md", "error not_found"),
    ])
    func aListedPathResolvesOnlyUnderItsOwnSpelling(path: String, outcome: String) {
        switch RemoteArtifactPathPolicy.resolveExact(path, folder: Self.folder) {
        case .success(let resolved): #expect(resolved.relativePath == outcome)
        case .failure(let error): #expect("error \(error.code)" == outcome)
        }
    }

    @Test(arguments: [
        (RemotePathContainment.ContainedReadOutcome.outsideWorktree, "outside_artifacts_folder"),
        (.symlink, "symlink"),
        (.directory, "unreadable"),
        (.missing, "not_found"),
        (.unreadable, "unreadable"),
        (.ok(byteSize: 2 * 1024 * 1024, prefix: Data(count: 8)), "too_large"),
    ])
    func readOutcomesMapToErrorCodes(outcome: RemotePathContainment.ContainedReadOutcome, code: String) throws {
        let resolved = try RemoteArtifactPathPolicy.resolve("a.html", folder: Self.folder).get()
        let result = RemoteArtifactPathPolicy.bytes(
            of: outcome, resolved: resolved, folder: Self.folder, host: "mini", maxBytes: 1024)
        guard case .failure(let error) = result else {
            Issue.record("expected \(code), got \(result)")
            return
        }
        #expect(error.code == code)
    }

    @Test func aFileWithinTheLimitIsItsBytes() throws {
        let resolved = try RemoteArtifactPathPolicy.resolve("a.html", folder: Self.folder).get()
        let result = RemoteArtifactPathPolicy.bytes(
            of: .ok(byteSize: 3, prefix: Data("abc".utf8)), resolved: resolved, folder: Self.folder, host: "mini",
            maxBytes: 3)
        #expect(result == .success(Data("abc".utf8)))
    }

    @Test func anUnreachableMachineIsUnreadable() async throws {
        let resolved = try RemoteArtifactPathPolicy.resolve("a.html", folder: Self.folder).get()
        await #expect(throws: ArtifactPublishError.unreadable("cannot reach mini: Connection refused")) {
            try await RemoteArtifactPathPolicy.read(resolved, folder: Self.folder, host: "mini", maxBytes: 1024) { _, _, _, _ in
                throw RemoteFileAccessError.connectionFailed("Connection refused\n")
            }
        }
    }

    @Test func storedBytesStillRespectTheStoreLimit() async throws {
        let fixture = try ArtifactStoreFixture(limits: ArtifactLimits(maxVersionBytes: 2))
        defer { fixture.remove() }
        await #expect(throws: ArtifactPublishError.tooLarge(limit: 2, actual: 3)) {
            try await fixture.store.publish(
                relativePath: "a.md", bytes: Data("abc".utf8), title: nil, note: nil, sessionId: nil, at: Date())
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
    }
}

/// `RemoteArtifactPathPolicy.sshRead` with a local shell in place of ssh: the
/// same lexical check, the same script with the host's virtual prefix
/// stripped as the SSH boundary strips it, and the same parse. Records how
/// many bytes each read sent back.
private actor LocalShellMachine {
    private(set) var transfers: [Int] = []

    private func record(_ count: Int) {
        transfers.append(count)
    }

    nonisolated var read: RemoteArtifactRead {
        { host, path, folder, maxBytes in
            let target = try RemotePathContainment.lexicallyResolveInsideWorktree(path: path, worktreeRoot: folder)
            let script = RemotePath.stripping(
                host: host,
                in: RemotePathContainment.containedReadScript(
                    path: target, worktreeRoot: folder, maxBytes: maxBytes, refusingSymlinks: true,
                    missingRootIsMissing: true))
            let result = try await Process.runData("/bin/sh", args: ["-c", script])
            await self.record(result.stdout.count)
            return RemotePathContainment.parseContainedReadResult(
                exitCode: result.exitCode, stdout: result.stdout, maxBytes: maxBytes)
        }
    }
}

@MainActor
private final class MachineOwnerEnvironment: AlasHostEnvironment {
    var owners: [String: SessionOwnerID] = [:]
    var checkouts: [UUID: WorkspaceCheckout] = [:]

    func terminalSessionOwner(_ sessionID: String) -> SessionOwnerID? { owners[sessionID] }
    func workspaceCheckout(id: UUID) -> WorkspaceCheckout? { checkouts[id] }
}

/// A host core with Machine `mini`, whose files are an `ArtifactFolderFixture`
/// read through `LocalShellMachine`. Session `machine-1` belongs to a worktree
/// of Machine Project `m`, `checkout-1` to a checkout on the Machine.
@MainActor
private struct MachineArtifactsFixture {
    static let workspaceID = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000003")!

    let files: ArtifactFolderFixture
    let stores: ArtifactScratchFolder
    let shell = LocalShellMachine()
    let core: AlasCoreContext
    let worktree: Worktree
    let checkout: WorkspaceCheckout
    var api: ArtifactsAPI { AlasHost(core: core).artifacts }

    init() throws {
        files = try ArtifactFolderFixture()
        stores = try ArtifactScratchFolder()
        var project = ProjectConfig(
            id: "m", name: "m", path: RemotePath.virtual(host: "mini", realPath: "/srv/repo"), color: "blue",
            addedAt: .distantPast)
        project.host = "mini"
        let environment = MachineOwnerEnvironment()
        core = AlasCoreContext(
            projects: ProjectsManager(persistedProjects: [project]), runHistoryStore: nil, attentionStore: .scratch(),
            environment: environment)
        core.artifactsRoot = stores.url
        core.artifactRemoteRead = shell.read
        let path = URL(fileURLWithPath: RemotePath.virtual(host: "mini", realPath: files.root.path))
        worktree = Worktree(
            id: Worktree.makeId(path: path), projectId: "m", name: "feature", branch: "feature", path: path,
            status: .clean, lastActivity: .distantPast)
        core.projects.insertOptimisticWorktree(worktree)
        checkout = WorkspaceCheckout(
            id: UUID(), workspaceID: Self.workspaceID, fallbackWorkspaceName: "w", executionLocation: .ssh("mini"),
            branch: "b", rootPath: files.root.path, members: [])
        environment.owners = [
            "machine-1": .worktree(worktree.id),
            "checkout-1": .workspaceCheckout(checkout.id, .ssh("mini")),
        ]
        environment.checkouts = [checkout.id: checkout]
        try FileManager.default.createSymbolicLink(
            at: files.folder.appendingPathComponent("reports-link"),
            withDestinationURL: files.folder.appendingPathComponent("reports"))
    }

    var checkoutOwner: SessionOwnerID { .workspaceCheckout(checkout.id, .ssh("mini")) }

    func publish(_ path: String, session: String = "machine-1") async throws -> ArtifactPublication {
        try await api.publish(
            path: files.spell(path), title: nil, note: nil, toolCallId: nil, sessionID: session,
            caller: .localUser(uid: 501))
    }

    func remove() {
        files.remove()
        stores.remove()
    }
}

@MainActor
@Suite struct ArtifactsAPIMachineTests {
    @Test func aMachineWorktreePublishesWhatTheMachineHas() async throws {
        let fixture = try MachineArtifactsFixture()
        defer { fixture.remove() }

        let status = try await fixture.publish("status.html")
        let report = try await fixture.publish("$ROOT/.alas/artifacts/reports/q3.md")

        #expect(status.artifact.path == "status.html")
        #expect(status.version.number == 1)
        #expect(status.artifact.kind == .html)
        #expect(report.artifact.path == "reports/q3.md")
        let library = fixture.api.library(forOwnerKey: fixture.worktree.id)
        #expect(try await library.data(path: "status.html", version: 1) == Data("<title>Status</title>".utf8))
        #expect(try await library.data(path: "reports/q3.md", version: 1) == Data("# Q3".utf8))
        #expect(await fixture.shell.transfers.count == 2)
    }

    @Test func aCheckoutOnAMachinePublishesWhatTheMachineHas() async throws {
        let fixture = try MachineArtifactsFixture()
        defer { fixture.remove() }

        let publication = try await fixture.publish("status.html", session: "checkout-1")

        #expect(publication.artifact.path == "status.html")
        let library = fixture.api.library(forOwnerKey: fixture.checkoutOwner.storageKey)
        #expect(try await library.data(path: "status.html", version: 1) == Data("<title>Status</title>".utf8))
    }

    /// A path the spelling already refuses never reaches the Machine; the rest
    /// are refused there by the read itself, before any bytes come back.
    @Test(arguments: [
        ("../secret.txt", "outside_artifacts_folder", false),
        ("$ROOT/.alas/secret.txt", "outside_artifacts_folder", false),
        (".hidden.html", "not_found", false),
        ("keys/id", "outside_artifacts_folder", true),
        ("keys", "symlink", true),
        ("reports-link", "symlink", true),
        ("reports-link/file.html", "symlink", true),
        ("reports-link/q3.md", "symlink", true),
        ("link.html", "symlink", true),
        ("missing.html", "not_found", true),
        ("reports", "unreadable", true),
    ])
    func refusesWhatIsNotAPlainVisibleFileInTheFolder(path: String, code: String, reachesTheMachine: Bool) async throws {
        let fixture = try MachineArtifactsFixture()
        defer { fixture.remove() }

        let error = await #expect(throws: ArtifactPublishError.self) {
            try await fixture.publish(path)
        }
        #expect(error?.code == code)

        #expect(await fixture.shell.transfers == (reachesTheMachine ? [0] : []))
        #expect(fixture.api.library(forOwnerKey: fixture.worktree.id).artifacts.isEmpty)
    }

    @Test func aMissingArtifactsFolderMeansNoFile() async throws {
        let fixture = try MachineArtifactsFixture()
        defer { fixture.remove() }
        try FileManager.default.removeItem(at: fixture.files.folder)

        let error = await #expect(throws: ArtifactPublishError.self) {
            try await fixture.publish("status.html")
        }

        #expect(error?.code == "not_found")
        #expect(await fixture.shell.transfers == [0])
    }

    @Test func aLargeFileIsTooLargeWithoutCrossingTheLimit() async throws {
        let fixture = try MachineArtifactsFixture()
        defer { fixture.remove() }
        let size = 2 * 1024 * 1024
        try Data(repeating: 0x61, count: size).write(to: fixture.files.folder.appendingPathComponent("big.html"))
        let limit = RemoteWorktreeFileAccess.maxFileBytes

        await #expect(throws: ArtifactPublishError.tooLarge(limit: limit, actual: size)) {
            try await fixture.publish("big.html")
        }

        let header = "\(size)\n".utf8.count
        #expect(await fixture.shell.transfers == [header + limit + 1])
    }

    @Test func machineOwnersHaveAScopeAndKeepWhatWasKept() async throws {
        let fixture = try MachineArtifactsFixture()
        defer { fixture.remove() }
        let checkoutScope = ArtifactScope.workspace(MachineArtifactsFixture.workspaceID)
        #expect(fixture.api.scope(of: .worktree(fixture.worktree.id)) == .project("m"))
        #expect(fixture.api.scope(of: fixture.checkoutOwner) == checkoutScope)
        _ = try await fixture.publish("status.html")
        _ = try await fixture.publish("status.html", session: "checkout-1")
        try await fixture.api.setKept(ownerKey: fixture.worktree.id, path: "status.html", kept: true)
        try await fixture.api.setKept(ownerKey: fixture.checkoutOwner.storageKey, path: "status.html", kept: true)

        let live = await fixture.api.keptArtifacts(in: .project("m"), excludingOwnerKey: nil)
        #expect(live.map(\.source) == [.owner(key: fixture.worktree.id, displayName: "feature")])

        await fixture.api.removeOwner(of: fixture.worktree)
        await fixture.api.removeOwner(fixture.checkoutOwner, scope: checkoutScope, displayName: "b")

        let keptByWorktree = await fixture.api.keptArtifacts(in: .project("m"), excludingOwnerKey: nil)
        let keptByCheckout = await fixture.api.keptArtifacts(in: checkoutScope, excludingOwnerKey: nil)
        #expect(keptByWorktree.map(\.ownerKey) == [fixture.worktree.id])
        #expect(keptByCheckout.map(\.ownerKey) == [fixture.checkoutOwner.storageKey])
        #expect(keptByWorktree.allSatisfy { if case .removed = $0.source { true } else { false } })
        #expect(keptByCheckout.allSatisfy { if case .removed = $0.source { true } else { false } })
    }

    /// The rail's Publish takes the listed spelling only, read on the Machine.
    @Test func theRailPublishesAListedFileFromTheMachine() async throws {
        let fixture = try MachineArtifactsFixture()
        defer { fixture.remove() }

        let publication = try await fixture.api.publishListed(path: "reports/q3.md", owner: fixture.checkoutOwner)

        #expect(publication.artifact.path == "reports/q3.md")
        #expect(publication.version.sessionId == nil)
        let library = fixture.api.library(forOwnerKey: fixture.checkoutOwner.storageKey)
        #expect(try await library.data(path: "reports/q3.md", version: 1) == Data("# Q3".utf8))
        for path in ["./status.html", "link.html"] {
            await #expect(throws: ArtifactPublishError.self) {
                try await fixture.api.publishListed(path: path, owner: .worktree(fixture.worktree.id))
            }
        }
        #expect(await fixture.shell.transfers.count == 2)
    }
}
