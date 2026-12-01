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
        // The sidecar holds the SHA-256 of the binary extracted from the verified archive.
        let sidecar = home.appendingPathComponent("uv.sha256")
        if fm.isExecutableFile(atPath: binary.path),
           let recorded = try? String(contentsOf: sidecar, encoding: .utf8),
           (try? Self.sha256(of: binary)) == recorded {
            return binary
        }
        try? fm.removeItem(at: binary)
        try? fm.removeItem(at: sidecar)
        let url = URL(string: "https://github.com/astral-sh/uv/releases/download/\(version)/uv-\(target).tar.gz")!
        let data = try await fetch(url)
        guard Self.hex(SHA256.hash(data: data)) == sha256 else { throw Mismatch() }
        let scratch = directory.appendingPathComponent(".partial-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let tarball = scratch.appendingPathComponent("uv.tar.gz")
        try data.write(to: tarball)
        try Self.untar(tarball, into: scratch)
        let extracted = scratch.appendingPathComponent("uv-\(target)/uv")
        guard fm.isExecutableFile(atPath: extracted.path) else { throw CocoaError(.fileReadCorruptFile) }
        let digest = try Self.sha256(of: extracted)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        // Two VMs may download at once; keep the other's binary only if it is the same verified one.
        do {
            try fm.moveItem(at: extracted, to: binary)
        } catch where (try? Self.sha256(of: binary)) == digest {}
        try Data(digest.utf8).write(to: sidecar, options: .atomic)
        return binary
    }

    private static func sha256(of file: URL) throws -> String {
        hex(SHA256.hash(data: try Data(contentsOf: file)))
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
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
