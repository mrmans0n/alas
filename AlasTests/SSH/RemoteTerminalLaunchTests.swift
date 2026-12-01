import Foundation
import Testing
@testable import Alas

struct RemoteTerminalLaunchTests {
    @Test func remoteLaunchBuildsInteractiveSSHSurface() {
        let launch = TerminalService.remoteLaunch(
            host: "devbox",
            worktreePath: "/srv/repo",
            zmxSessionName: "alas-aaaa-bbbb",
            keepAlive: true,
            startupSuffix: nil
        )
        #expect(launch.executable == "/usr/bin/ssh")
        #expect(launch.args.first == "-tt")
        #expect((launch.args.last ?? "").contains("alas-aaaa-bbbb"))
    }

    @Test func keepAliveOffSkipsZmx() {
        let launch = TerminalService.remoteLaunch(
            host: "devbox",
            worktreePath: "/srv/repo",
            zmxSessionName: "alas-aaaa-bbbb",
            keepAlive: false,
            startupSuffix: nil
        )
        #expect(!(launch.args.last ?? "").contains("zmx"))
    }

    @Test func agentSuffixRidesInsideScript() {
        let launch = TerminalService.remoteLaunch(
            host: "devbox",
            worktreePath: "/srv/repo",
            zmxSessionName: "alas-aaaa-bbbb",
            keepAlive: true,
            startupSuffix: "claude"
        )
        #expect((launch.args.last ?? "").contains("claude"))
    }

    @Test func launchScriptUsesProvidedRemoteCwd() {
        let launch = TerminalService.remoteLaunch(
            host: "devbox",
            worktreePath: "/srv/repo/subdir",
            zmxSessionName: "alas-aaaa-bbbb",
            keepAlive: true,
            startupSuffix: nil
        )

        #expect((launch.args.last ?? "").contains("cd '\\''/srv/repo/subdir'\\'' || exit"))
    }

    @Test func remoteLaunchPreservesConfiguredStartupScript() {
        var terminal = AppConfig.defaults.terminal
        terminal.startupScript = "echo global"
        let project = ProjectConfig(
            id: "p1",
            name: "Remote",
            path: "/srv/repo",
            color: "#5fb7c4",
            addedAt: Date(timeIntervalSince1970: 0),
            startupScripts: ProjectStartupScripts(
                sessionOpenMode: .appendToGlobal,
                sessionOpenScript: "echo project",
                worktreeCreateMode: .useGlobal,
                worktreeCreateScript: ""
            ),
            host: "devbox"
        )
        let startupScript = TerminalService.effectiveStartupScript(
            global: terminal,
            project: project,
            includeUserStartupScript: true,
            startupScriptSuffix: "claude --continue"
        )
        let launch = TerminalService.remoteLaunch(
            host: "devbox",
            worktreePath: "/srv/repo",
            zmxSessionName: "alas-aaaa-bbbb",
            keepAlive: true,
            startupSuffix: startupScript
        )
        let remoteScript = launch.args.last ?? ""

        #expect(remoteScript.contains("echo global"))
        #expect(remoteScript.contains("echo project"))
        #expect(remoteScript.contains("claude --continue"))
    }

    @Test func checkoutLaunchExportsOnlyTheApprovedWorkspaceContext() {
        let launch = TerminalService.remoteLaunch(
            host: "devbox",
            worktreePath: "/srv/checkout/member",
            zmxSessionName: "alas-checkout",
            keepAlive: true,
            startupSuffix: nil,
            environment: [
                "ALAS_WORKSPACE_CHECKOUT_ID": "checkout-1",
                "ALAS_WORKSPACE_CHECKOUT_ROOT": "/srv/checkout",
                "ALAS_WORKSPACE_BRANCH": "feature/shared",
                "ALAS_WORKSPACE_MANIFEST": "/srv/checkout/.alas-workspace-checkout.json",
                "ALAS_ARTIFACTS_DIR": "/srv/checkout/.alas/artifacts",
                "ALAS_REPO": "must-not-cross-the-boundary",
            ]
        )
        let script = launch.args.last ?? ""

        #expect(script.contains("export ALAS_WORKSPACE_CHECKOUT_ID='\\''checkout-1'\\''"))
        #expect(script.contains("export ALAS_WORKSPACE_CHECKOUT_ROOT='\\''/srv/checkout'\\''"))
        #expect(script.contains("export ALAS_WORKSPACE_BRANCH='\\''feature/shared'\\''"))
        #expect(script.contains("export ALAS_WORKSPACE_MANIFEST='\\''/srv/checkout/.alas-workspace-checkout.json'\\''"))
        #expect(script.contains("export ALAS_ARTIFACTS_DIR='\\''/srv/checkout/.alas/artifacts'\\''"))
        #expect(!script.contains("ALAS_REPO"))
    }

    @Test func machineWorktreeExportsItsArtifactsFolderAtTheRealPath() {
        let worktreePath = RemotePath.virtual(host: "devbox", realPath: "/srv/repo")
        let environment = TerminalService.remoteWorktreeEnvironment(worktreePath: worktreePath)
        #expect(environment == ["ALAS_ARTIFACTS_DIR": "/srv/repo/.alas/artifacts"])

        let launch = TerminalService.remoteLaunch(
            host: "devbox",
            worktreePath: "/srv/repo/subdir",
            zmxSessionName: "alas-aaaa-bbbb",
            keepAlive: true,
            startupSuffix: nil,
            environment: environment
        )
        let script = launch.args.last ?? ""
        #expect(script.contains("export ALAS_ARTIFACTS_DIR='\\''/srv/repo/.alas/artifacts'\\''"))
        #expect(!script.contains(RemotePath.root))
    }
}
