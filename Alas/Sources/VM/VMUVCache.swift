import AlasCore
import CryptoKit
import Foundation

/// The `uv` binaries guests install Python and Ansible with. Each pinned archive is
/// downloaded once and checked against its SHA-256 before anything is extracted.
struct VMUVCache: Sendable {
    struct Mismatch: LocalizedError {
        var errorDescription: String? { "The downloaded uv didn't match its pinned SHA-256, so Alas didn't use it." }
    }

    let directory: URL
    var version = VMPlaybookPins.uvVersion
    var archive: @Sendable (VMGuestOS) -> (target: String, sha256: String) = VMPlaybookPins.uvArchive
    var fetch: @Sendable (URL) async throws -> Data = { url in
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    static let standard = VMUVCache(
        directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Alas/VMProvision", isDirectory: true))

    func binary(for guest: VMGuestOS) async throws -> URL {
        let (target, sha256) = archive(guest)
        let fm = FileManager.default
        let home = directory.appendingPathComponent("uv-\(version)/\(target)", isDirectory: true)
        let binary = home.appendingPathComponent("uv")
        if fm.isExecutableFile(atPath: binary.path) { return binary }
        let url = URL(string: "https://github.com/astral-sh/uv/releases/download/\(version)/uv-\(target).tar.gz")!
        let data = try await fetch(url)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == sha256 else { throw Mismatch() }
        let scratch = directory.appendingPathComponent(".partial-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let tarball = scratch.appendingPathComponent("uv.tar.gz")
        try data.write(to: tarball)
        try Self.untar(tarball, into: scratch)
        let extracted = scratch.appendingPathComponent("uv-\(target)/uv")
        guard fm.isExecutableFile(atPath: extracted.path) else { throw CocoaError(.fileReadCorruptFile) }
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        // Two VMs may download at once; both binaries are the same pinned one.
        do {
            try fm.moveItem(at: extracted, to: binary)
        } catch where fm.isExecutableFile(atPath: binary.path) {}
        return binary
    }

    private static func untar(_ archive: URL, into directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = ["-xzf", archive.path, "-C", directory.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
    }
}
