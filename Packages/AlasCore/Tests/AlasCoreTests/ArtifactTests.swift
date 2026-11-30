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
    @Test func theFolderSitsUnderTheOwnerRoot() {
        let root = URL(fileURLWithPath: "/tmp/owner")
        #expect(ArtifactPathPolicy.folder(ownerRoot: root).path == "/tmp/owner/.alas/artifacts")
    }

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
