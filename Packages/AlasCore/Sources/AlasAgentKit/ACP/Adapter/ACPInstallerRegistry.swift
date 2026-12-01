import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasCode
import AlasACP

public enum ACPInstallerRegistry: Sendable {
    public static func installer(for agentID: String) -> ACPAdapterInstaller? {
        switch agentID {
        case "claude": return ClaudeCodeACPInstaller()
        case "codex":  return CodexACPInstaller()
        case "pi":     return PiACPInstaller()
        default: return nil
        }
    }

    public static func install(agentID: String, mode: ACPAdapterInstallMode) async throws {
        guard let installer = installer(for: agentID) else {
            throw ACPInstallError.unsupportedAgent(agentID)
        }
        switch mode {
        case .update: try await installer.install()
        case .reinstall: try await installer.reinstall()
        }
    }
}

/// A global `npm install`, as the installers run it. With a distro or system
/// Node, npm's global prefix (`/usr/local`) belongs to root and the install
/// fails with EACCES. Then this points the user's npm at `~/.local`, as npm's
/// docs advise, and installs again: later global installs and the lookups
/// that find the adapter (`npm root -g`, `npm prefix -g`) follow it.
public enum NpmGlobalInstall {
    public static func run(
        _ args: [String],
        runner: (String, [String]) async throws -> (status: Int32, stderr: String),
        userPrefix: String = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local").path
    ) async throws -> (status: Int32, stderr: String) {
        let result = try await runner("npm", args)
        guard result.status != 0, deniedGlobalDirectory(result.stderr) else { return result }
        guard try await runner("npm", ["config", "set", "prefix", userPrefix]).status == 0 else { return result }
        return try await runner("npm", args)
    }

    /// Whether npm was refused the global install folders (`<prefix>/lib/node_modules`
    /// or `<prefix>/bin`). Another refusal, such as root-owned files in npm's
    /// cache, isn't one a new prefix fixes, so it is reported as it is.
    static func deniedGlobalDirectory(_ stderr: String) -> Bool {
        guard stderr.contains("EACCES") else { return false }
        // npm 9 prints "npm ERR! path <path>", npm 10 and later "npm error path <path>".
        return stderr.split(separator: "\n").contains { line in
            guard let range = line.range(of: #"npm (ERR!|error) path "#, options: .regularExpression) else { return false }
            let path = line[range.upperBound...]
            return path.contains("/lib/node_modules") || path.hasSuffix("/bin") || path.contains("/bin/")
        }
    }
}
