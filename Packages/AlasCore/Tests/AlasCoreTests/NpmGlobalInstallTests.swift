import Testing
import AlasAgentKit

@Suite("NpmGlobalInstall")
struct NpmGlobalInstallTests {
    @Test("a global prefix npm can't write moves the user's npm to their own prefix, then installs again", arguments: [
        "npm ERR! code EACCES\nnpm ERR! path /usr/local/lib/node_modules",   // npm 9
        "npm error code EACCES\nnpm error path /usr/local/bin/claude-agent-acp",   // npm 10 and later
    ])
    func retriesUnderUserPrefix(stderr: String) async throws {
        var calls: [[String]] = []
        var installs = 0
        let result = try await NpmGlobalInstall.run(["install", "-g", "pkg"], runner: { cmd, args in
            calls.append([cmd] + args)
            guard args.first == "install" else { return (0, "") }
            installs += 1
            return installs == 1 ? (243, stderr) : (0, "")
        }, userPrefix: "/home/u/.local")

        #expect(result.status == 0)
        #expect(calls == [
            ["npm", "install", "-g", "pkg"],
            ["npm", "config", "set", "prefix", "/home/u/.local"],
            ["npm", "install", "-g", "pkg"],
        ])
    }

    @Test("any other failure is returned as it is, without touching npm's config", arguments: [
        "npm ERR! code E404",
        // Root-owned files in npm's cache: a new prefix doesn't fix that.
        "npm error code EACCES\nnpm error path /home/u/.npm/_cacache/index-v5/1f",
    ])
    func otherFailuresPassThrough(stderr: String) async throws {
        var calls: [[String]] = []
        let result = try await NpmGlobalInstall.run(["install", "-g", "pkg"], runner: { cmd, args in
            calls.append([cmd] + args)
            return (1, stderr)
        }, userPrefix: "/home/u/.local")

        #expect(result.status == 1)
        #expect(calls == [["npm", "install", "-g", "pkg"]])
    }
}
