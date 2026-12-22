import Foundation
import Testing
@testable import AlasCode

@Suite("XcodeBuildServer")
struct XcodeBuildServerTests {
    /// `files` are created in a fresh root; `%ROOT%` in a file's content is the root path.
    @Test("setup reads what an Xcode root still needs", arguments: [
        (["App.xcodeproj/"], XcodeBuildServer.Setup.needsConfig),
        (["App.xcworkspace/"], .needsConfig),
        (["App.xcodeproj/", "Package.swift"], .notXcode),
        (["main.swift"], .notXcode),
        (["App.xcodeproj/", "buildServer.json={\"build_root\":\"%ROOT%/dd\"}"], .configured(indexed: false)),
        (["dd/Index.noindex/DataStore/", "buildServer.json={\"build_root\":\"%ROOT%/dd\"}"], .configured(indexed: true)),
        (["buildServer.json={\"name\":\"other\"}"], .configured(indexed: true)),
    ])
    func setup(files: [String], expected: XcodeBuildServer.Setup) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        for file in files {
            let parts = file.split(separator: "=", maxSplits: 1).map(String.init)
            let url = root.appendingPathComponent(parts[0])
            if parts[0].hasSuffix("/") {
                try fm.createDirectory(at: url, withIntermediateDirectories: true)
            } else {
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let content = parts.count > 1 ? parts[1].replacingOccurrences(of: "%ROOT%", with: root.path) : ""
                try Data(content.utf8).write(to: url)
            }
        }
        #expect(XcodeBuildServer.setup(atRoot: root) == expected)
    }

    @Test("config names the workspace before a project")
    func targetArguments() {
        #expect(XcodeBuildServer.targetArguments(entries: ["B.xcodeproj", "A.xcodeproj", "src"]) == ["-project", "A.xcodeproj"])
        #expect(XcodeBuildServer.targetArguments(entries: ["A.xcodeproj", "Z.xcworkspace"]) == ["-workspace", "Z.xcworkspace"])
        #expect(XcodeBuildServer.targetArguments(entries: ["src"]) == nil)
    }
}
