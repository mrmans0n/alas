import AlasCore
import CryptoKit
import Foundation
import Testing
@testable import Alas

struct VMUVCacheTests {
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("vm-uv-cache-\(UUID().uuidString)", isDirectory: true)

    private actor Fetches {
        private(set) var count = 0
        func record() { count += 1 }
    }

    @Test func aDownloadThatDoesNotMatchItsPinIsNeverExtracted() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = VMUVCache(
            directory: directory, archive: { _ in ("test-target", String(repeating: "0", count: 64)) },
            fetch: { _ in Data("not an archive".utf8) })
        await #expect(throws: VMUVCache.Mismatch.self) { try await cache.binary(for: .linux) }
        let binary = directory.appendingPathComponent(
            "uv-\(VMPlaybookPins.uvVersion)/test-target-\(String(repeating: "0", count: 64))/uv")
        #expect(!FileManager.default.fileExists(atPath: binary.path))
    }

    /// A tarball shaped like a uv release asset for `test-target`, and its SHA-256.
    private func makeArchive() throws -> (data: Data, sha256: String, uv: Data) {
        let source = directory.appendingPathComponent("src/uv-test-target", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let uv = source.appendingPathComponent("uv")
        let contents = Data("#!/bin/sh\n".utf8)
        try contents.write(to: uv)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: uv.path)
        let archive = directory.appendingPathComponent("uv.tar.gz")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-czf", archive.path, "-C", source.deletingLastPathComponent().path, "uv-test-target"]
        try tar.run()
        tar.waitUntilExit()
        let data = try Data(contentsOf: archive)
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return (data, sha, contents)
    }

    @Test func aMatchingArchiveIsExtractedOnceAndReused() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = try makeArchive()
        let fetches = Fetches()
        let cache = VMUVCache(
            directory: directory.appendingPathComponent("cache"), archive: { _ in ("test-target", archive.sha256) },
            fetch: { _ in
                await fetches.record()
                return archive.data
            })

        let first = try await cache.binary(for: .macOS)
        let second = try await cache.binary(for: .macOS)

        #expect(first == second)
        #expect(FileManager.default.isExecutableFile(atPath: first.path))
        #expect(await fetches.count == 1)
    }

    @Test func aCachedBinaryThatNoLongerMatchesIsDownloadedAgain() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = try makeArchive()
        let fetches = Fetches()
        let cache = VMUVCache(
            directory: directory.appendingPathComponent("cache"), archive: { _ in ("test-target", archive.sha256) },
            fetch: { _ in
                await fetches.record()
                return archive.data
            })
        let cached = try await cache.binary(for: .macOS)
        try Data("#!/bin/sh\necho tampered\n".utf8).write(to: cached)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cached.path)

        let binary = try await cache.binary(for: .macOS)

        #expect(await fetches.count == 2)
        #expect(try Data(contentsOf: binary) == archive.uv)
    }
}
