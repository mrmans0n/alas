import Foundation
import AlasPlatform

/// sourcekit-lsp cannot read an Xcode project by itself: it needs a
/// `buildServer.json` pointing at xcode-build-server, which answers from the
/// build logs and index store of the project's DerivedData.
public enum XcodeBuildServer {
    public static let command = "xcode-build-server"
    static let configFile = "buildServer.json"
    /// Languages clangd serves by default but sourcekit-lsp serves better in an
    /// Xcode project, where only the build server knows the compile flags.
    static let cFamily: Set<String> = ["c", "cpp", "objective-c", "objective-cpp"]

    public enum Setup: Equatable, Sendable {
        case notXcode
        case needsConfig
        /// `indexed` is false until a build has written an index store.
        case configured(indexed: Bool)
    }

    public static func setup(atRoot root: URL) -> Setup {
        let fm = FileManager.default
        if let data = try? Data(contentsOf: root.appendingPathComponent(configFile)) {
            // Another build server's config has no build_root: nothing to say about its index.
            guard let buildRoot = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["build_root"] as? String else {
                return .configured(indexed: true)
            }
            let indexed = ["Index.noindex", "Index"].contains {
                fm.fileExists(atPath: "\(buildRoot)/\($0)/DataStore")
            }
            return .configured(indexed: indexed)
        }
        // SwiftPM wins when both are present, as it does in sourcekit-lsp.
        if fm.fileExists(atPath: root.appendingPathComponent("Package.swift").path) { return .notXcode }
        let names = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        return names.contains { $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") } ? .needsConfig : .notXcode
    }

    public static func note(for setup: Setup, toolInstalled: Bool) -> String? {
        switch setup {
        case .notXcode, .configured(indexed: true):
            return nil
        case .configured(indexed: false):
            return "Build this project once, in Xcode or with xcodebuild, to index it. Until then only the open file is understood."
        case .needsConfig:
            return toolInstalled
                ? "Setting up Xcode project support…"
                : "Xcode project: run “brew install xcode-build-server”, then restart this server, to get cross-file code intelligence."
        }
    }

    static let failureNote = "Could not set up Xcode project support. Run “xcode-build-server config” in the project folder to see why."

    /// Writes `buildServer.json` into `root` and keeps it out of git: it holds
    /// absolute paths, so every worktree needs its own. Without a scheme
    /// argument the tool follows whichever scheme was built last.
    static func configure(root: URL, executable: String, environment: [String: String]) async -> Bool {
        let script = """
        cd "$1" && "$2" config >/dev/null && [ -f buildServer.json ] || exit 1
        git check-ignore -q buildServer.json || { e=$(git rev-parse --git-path info/exclude) && mkdir -p "$(dirname "$e")" && echo buildServer.json >> "$e"; }
        exit 0
        """
        // `config` runs `xcodebuild -showBuildSettings`, which can resolve packages first.
        return await Task.detached {
            SubprocessRunner.system.run(
                URL(fileURLWithPath: "/bin/sh"), ["-c", script, "sh", root.path, executable], environment, 300
            ).exitCode == 0
        }.value
    }
}
