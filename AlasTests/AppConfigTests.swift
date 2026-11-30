import Testing
import Foundation
@testable import Alas

struct AppConfigTests {
    @Test(arguments: [(nil, false), (nil, true), ("team/{name}-{date}", false)] as [(String?, Bool)])
    func worktreeBranchTemplateCodingPreservesLegacyFallbackAndOverrides(template: String?, malformed: Bool) throws {
        var object = try #require(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(AppConfig.defaults.worktrees)
        ) as? [String: Any])
        object["branchTemplate"] = template
        if malformed { object["branchTemplate"] = 42 }
        let decoded = try JSONDecoder().decode(
            AppConfig.Worktrees.self, from: JSONSerialization.data(withJSONObject: object)
        )
        #expect(decoded.branchTemplate == template)
        #expect(decoded.branchPrefix == AppConfig.defaults.worktrees.branchPrefix)
        #expect(try JSONDecoder().decode(AppConfig.Worktrees.self, from: JSONEncoder().encode(decoded)) == decoded)
    }

    @Test(arguments: [
        (false, false, false, Optional<Bool>.none, false, false),
        (true, false, false, nil, true, true),
        (false, true, false, nil, true, true),
        (false, false, true, nil, false, true),
        (true, true, true, false, false, false)
    ])
    func localAIConsentMigrationPreservesExplicitChoices(
        suggestions: Bool, summaries: Bool, titles: Bool,
        explicit: Bool?, expectedModel: Bool, expectedNames: Bool
    ) throws {
        var source = AppConfig.defaults
        source.sidebarWidth = 301
        source.harness.acpLocalTitlesEnabled = titles
        source.nextPromptSuggestionsEnabled = suggestions
        source.sessionSummariesEnabled = summaries
        var object = try #require(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(source)
        ) as? [String: Any])
        object.removeValue(forKey: "localTextModelEnabled")
        object.removeValue(forKey: "issueWorktreeNameSuggestionsEnabled")
        if let explicit {
            object["localTextModelEnabled"] = explicit
            object["issueWorktreeNameSuggestionsEnabled"] = explicit
        }
        let config = try JSONDecoder().decode(
            AppConfig.self, from: JSONSerialization.data(withJSONObject: object)
        )
        #expect(config.localTextModelEnabled == expectedModel)
        #expect(config.issueWorktreeNameSuggestionsEnabled == expectedNames)
        #expect(config.sidebarWidth == 301)
        #expect(config.nextPromptSuggestionsEnabled == suggestions)
        #expect(config.sessionSummariesEnabled == summaries)
        let restored = try JSONDecoder().decode(
            AppConfig.self, from: JSONEncoder().encode(config)
        )
        #expect(restored == config)
    }

    @Test func defaultConfigEncodesAndDecodes() throws {
        let cfg = AppConfig.defaults
        let store = PersistenceStore()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-cfg-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try store.write(cfg, to: url)
        let read: AppConfig = try store.read(AppConfig.self, from: url)
        #expect(read == cfg)
    }

    /// SwiftUI materials blend with the opaque center pane, so a saved one
    /// loads as None instead of a setting that changes nothing.
    @Test(arguments: [
        (SidebarMaterialChoice.appKitSidebar, SidebarMaterialChoice.appKitSidebar),
        (.swiftUIRegular, .none),
    ])
    func chatAndTerminalMaterialsSurviveReload(
        saved: SidebarMaterialChoice, loaded: SidebarMaterialChoice
    ) throws {
        var cfg = AppConfig.defaults
        cfg.agents.chatBackgroundMaterial = saved
        cfg.terminal.backgroundMaterial = saved
        cfg.contentMaterialOverrides["light"] = ContentMaterialOverride(
            chatBackgroundOpacity: 0.35, terminalBackgroundOpacity: 0.65
        )
        let store = PersistenceStore()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-cfg-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try store.write(cfg, to: url)
        let read: AppConfig = try store.read(AppConfig.self, from: url)
        #expect(read.agents.chatBackgroundMaterial == loaded)
        #expect(read.terminal.backgroundMaterial == loaded)
        #expect(read.contentMaterialOverride(forThemeId: "light").terminalBackgroundOpacity == 0.65)
    }

    @Test func defaultsMatchSpec() {
        let cfg = AppConfig.defaults
        #expect(cfg.themeId == "cool-slate")
        #expect(cfg.accent == "teal")
        #expect(cfg.sidebarMaterial == .appKitSidebar)
        #expect(cfg.sidebarWidth == 244)
        #expect(cfg.rightPaneWidth == 320)
        #expect(cfg.rightPaneVisible == true)
        #expect(cfg.sidebarVisible == true)
        #expect(cfg.collapsedProjectIds == [])
        #expect(cfg.terminal.shell == "/bin/zsh")
        #expect(cfg.harness.notifyOnFinish == true)
        #expect(cfg.harness.notifyOnAwaiting == true)
        #expect(cfg.worktrees.rootPath == "~/.alas/worktrees")
        #expect(cfg.worktrees.branchPrefix == "feature/")
    }

    @Test(arguments: [
        ("schedulesEnabled", false), ("workspacesEnabled", true),
        ("needsAttentionEnabled", false), ("needsAttentionEnabled", true)
    ])
    func decodeConfigIgnoresRetiredFeatureFlag(key: String, value: Bool) throws {
        let data = try JSONEncoder().encode(AppConfig.defaults)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object[key] = value

        let oldConfig = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: oldConfig)

        #expect(decoded == AppConfig.defaults)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any]
        #expect(encoded?[key] == nil)
    }

    @Test func decodeConfigIgnoresRetiredRailKeys() throws {
        let data = try JSONEncoder().encode(AppConfig.defaults)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["rightPaneRailEnabled"] = false
        object["rightPaneRailDefaultApplied"] = true

        let oldConfig = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: oldConfig)

        #expect(decoded == AppConfig.defaults)
    }

    @Test func decodeOldHarnessConfigDefaultsAwaitingPingOn() throws {
        let json = """
        {
          "themeId": "cool-slate",
          "accent": "teal",
          "matchSystemTheme": false,
          "sidebarWidth": 244,
          "rightPaneWidth": 320,
          "rightPaneVisible": true,
          "general": {
            "launchAtLogin": false, "closeToTray": true, "confirmQuit": true,
            "autoUpdate": true, "updateChannel": "Stable",
            "crashReports": false, "usageAnalytics": false
          },
          "worktrees": {
            "rootPath": "~/code/.worktrees",
            "pathTemplate": "{worktreeRoot}/{repo}/{branch}",
            "branchPrefix": "feature/", "baseBranch": "main",
            "trackUpstream": true, "deleteBranchOnRemove": true,
            "autoFetch": true, "fetchIntervalMinutes": 5, "pruneStale": false
          },
          "terminal": {
            "shell": "/bin/zsh", "workingDirectory": "worktreeRoot",
            "startupScript": "", "worktreeCreateScript": "",
            "inheritParentEnv": true, "fontFamily": "JetBrains Mono",
            "fontSize": 13, "cursorStyle": "beam", "cursorBlink": true,
            "scrollbackLines": 10000, "bell": "visual"
          },
          "harness": {"notifyOnFinish": false}
        }
        """
        let cfg = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        #expect(cfg.harness.notifyOnFinish == false)
        #expect(cfg.harness.notifyOnAwaiting == true)
        #expect(cfg.collapsedProjectIds == [])
    }

    @MainActor @Test func pythonEnvironmentsRoundTripIndependentlyForLocalAndRemoteWorkspaces() throws {
        var config = AppConfig.defaults
        let local = LSPServerStatus(language: "python", command: "pyright-langserver", root: "/src/app", remoteHost: nil)
        let remote = LSPServerStatus(language: "python", command: "pyright-langserver", root: "/src/app", remoteHost: "build")
        config.code.pythonEnvironmentsByWorkspace[local.workspacePath] = ".venv"
        config.code.pythonEnvironmentsByWorkspace[remote.workspacePath] = "/opt/venvs/app"

        let saved = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
        let environments = saved.code.pythonEnvironmentsByWorkspace
        #expect(environments[local.workspacePath] == ".venv")
        let remoteFolder = try #require(environments[remote.workspacePath])
        #expect(remote.pythonInterpreter(in: remoteFolder).path == "/opt/venvs/app/bin/python")
    }

    @Test func collapsedProjectIdsRoundTripIndependently() throws {
        var cfg = AppConfig.defaults
        cfg.collapsedProjectIds = ["project-b", "project-a"]

        let data = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)

        #expect(decoded.collapsedProjectIds == ["project-b", "project-a"])
    }

    @Test func installedRegistryAgentsRoundTrip() throws {
        var cfg = AppConfig.defaults
        cfg.agents.registry = [ACPRegistryInstalledAgent(
            registryID: "goose", displayName: "goose", version: "1.53.0",
            command: "/apps/acp-agents/goose/goose", arguments: ["acp"],
            environment: ["GOOSE_MODE": "acp"], isEnabled: false
        )]

        let decoded = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(cfg))

        #expect(decoded.agents.registry == cfg.agents.registry)
    }

    @Test func decodeOldConfigPreservesPreviousSidebarMaterial() throws {
        let json = """
        {
          "themeId": "cool-slate",
          "accent": "teal",
          "matchSystemTheme": false,
          "sidebarWidth": 244,
          "rightPaneWidth": 320,
          "rightPaneVisible": true,
          "general": {
            "launchAtLogin": false, "closeToTray": true, "confirmQuit": true,
            "autoUpdate": true, "updateChannel": "Stable",
            "crashReports": false, "usageAnalytics": false
          },
          "worktrees": {
            "rootPath": "~/code/.worktrees",
            "pathTemplate": "{worktreeRoot}/{repo}/{branch}",
            "branchPrefix": "feature/", "baseBranch": "main",
            "trackUpstream": true, "deleteBranchOnRemove": true,
            "autoFetch": true, "fetchIntervalMinutes": 5, "pruneStale": false
          },
          "terminal": {
            "shell": "/bin/zsh", "workingDirectory": "worktreeRoot",
            "startupScript": "", "worktreeCreateScript": "",
            "inheritParentEnv": true, "fontFamily": "JetBrains Mono",
            "fontSize": 13, "cursorStyle": "beam", "cursorBlink": true,
            "scrollbackLines": 10000, "bell": "visual"
          },
          "harness": {"notifyOnFinish": true}
        }
        """
        let cfg = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        #expect(cfg.sidebarMaterial == .appKitFullScreenUI)
    }

    @Test func decodePreservesConfiguredWorktreeRoot() throws {
        var cfg = AppConfig.defaults
        cfg.worktrees.rootPath = "~/code/worktrees"

        let data = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)

        #expect(decoded.worktrees.rootPath == "~/code/worktrees")
    }

    @Test func warmAmberMigratesToCoolSlate() throws {
        let json = """
        {
          "themeId": "warm-amber",
          "accent": "teal",
          "matchSystemTheme": false,
          "sidebarWidth": 244,
          "rightPaneWidth": 320,
          "rightPaneVisible": true,
          "general": {
            "launchAtLogin": false, "closeToTray": true, "confirmQuit": true,
            "autoUpdate": true, "updateChannel": "Stable",
            "crashReports": false, "usageAnalytics": false
          },
          "worktrees": {
            "rootPath": "~/code/.worktrees",
            "pathTemplate": "{worktreeRoot}/{repo}/{branch}",
            "branchPrefix": "feature/", "baseBranch": "main",
            "trackUpstream": true, "deleteBranchOnRemove": true,
            "autoFetch": true, "fetchIntervalMinutes": 5, "pruneStale": false
          },
          "terminal": {
            "shell": "/bin/zsh", "workingDirectory": "worktreeRoot",
            "startupScript": "", "worktreeCreateScript": "",
            "inheritParentEnv": true, "fontFamily": "JetBrains Mono",
            "fontSize": 13, "cursorStyle": "beam", "cursorBlink": true,
            "scrollbackLines": 10000, "bell": "visual"
          },
          "harness": {"notifyOnFinish": true}
        }
        """
        let cfg = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        #expect(cfg.themeId == "cool-slate")
    }

    @Test func neutralMigratesToCoolSlate() throws {
        let json = """
        {
          "themeId": "neutral",
          "accent": "teal",
          "matchSystemTheme": false,
          "sidebarWidth": 244,
          "rightPaneWidth": 320,
          "rightPaneVisible": true,
          "general": {
            "launchAtLogin": false, "closeToTray": true, "confirmQuit": true,
            "autoUpdate": true, "updateChannel": "Stable",
            "crashReports": false, "usageAnalytics": false
          },
          "worktrees": {
            "rootPath": "~/code/.worktrees",
            "pathTemplate": "{worktreeRoot}/{repo}/{branch}",
            "branchPrefix": "feature/", "baseBranch": "main",
            "trackUpstream": true, "deleteBranchOnRemove": true,
            "autoFetch": true, "fetchIntervalMinutes": 5, "pruneStale": false
          },
          "terminal": {
            "shell": "/bin/zsh", "workingDirectory": "worktreeRoot",
            "startupScript": "", "worktreeCreateScript": "",
            "inheritParentEnv": true, "fontFamily": "JetBrains Mono",
            "fontSize": 13, "cursorStyle": "beam", "cursorBlink": true,
            "scrollbackLines": 10000, "bell": "visual"
          },
          "harness": {"notifyOnFinish": true}
        }
        """
        let cfg = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        #expect(cfg.themeId == "cool-slate")
    }

    @Test func coolSlateAndLightDecodeUnchanged() throws {
        var cfg = AppConfig.defaults
        cfg.themeId = "light"
        let data = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
        #expect(decoded.themeId == "light")

        cfg.themeId = "cool-slate"
        let data2 = try JSONEncoder().encode(cfg)
        let decoded2 = try JSONDecoder().decode(AppConfig.self, from: data2)
        #expect(decoded2.themeId == "cool-slate")
    }

    @Test func decodeOldConfigDefaultsRepoSelectorRecentsEmpty() throws {
        // A config blob that predates the repo-selector recents fields must
        // still decode, with both recents collections defaulting to empty.
        let json = """
        {
          "themeId": "cool-slate",
          "accent": "teal",
          "matchSystemTheme": false,
          "sidebarWidth": 244,
          "rightPaneWidth": 320,
          "rightPaneVisible": true,
          "general": {
            "launchAtLogin": false, "closeToTray": true, "confirmQuit": true,
            "autoUpdate": true, "updateChannel": "Stable",
            "crashReports": false, "usageAnalytics": false
          },
          "worktrees": {
            "rootPath": "~/code/.worktrees",
            "pathTemplate": "{worktreeRoot}/{repo}/{branch}",
            "branchPrefix": "feature/", "baseBranch": "main",
            "trackUpstream": true, "deleteBranchOnRemove": true,
            "autoFetch": true, "fetchIntervalMinutes": 5, "pruneStale": false
          },
          "terminal": {
            "shell": "/bin/zsh", "workingDirectory": "worktreeRoot",
            "startupScript": "", "worktreeCreateScript": "",
            "inheritParentEnv": true, "fontFamily": "JetBrains Mono",
            "fontSize": 13, "cursorStyle": "beam", "cursorBlink": true,
            "scrollbackLines": 10000, "bell": "visual"
          },
          "harness": {"notifyOnFinish": true}
        }
        """
        let cfg = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        #expect(cfg.recentProjectIds == [])
        #expect(cfg.recentWorktreeIdsByProject == [:])
    }

    @Test func decodeOldConfigDefaultsSidebarVisibleTrue() throws {
        let json = """
        {
          "themeId": "cool-slate",
          "accent": "teal",
          "matchSystemTheme": false,
          "sidebarWidth": 244,
          "rightPaneWidth": 320,
          "rightPaneVisible": true,
          "general": {
            "launchAtLogin": false, "closeToTray": true, "confirmQuit": true,
            "autoUpdate": true, "updateChannel": "Stable",
            "crashReports": false, "usageAnalytics": false
          },
          "worktrees": {
            "rootPath": "~/code/.worktrees",
            "pathTemplate": "{worktreeRoot}/{repo}/{branch}",
            "branchPrefix": "feature/", "baseBranch": "main",
            "trackUpstream": true, "deleteBranchOnRemove": true,
            "autoFetch": true, "fetchIntervalMinutes": 5, "pruneStale": false
          },
          "terminal": {
            "shell": "/bin/zsh", "workingDirectory": "worktreeRoot",
            "startupScript": "", "worktreeCreateScript": "",
            "inheritParentEnv": true, "fontFamily": "JetBrains Mono",
            "fontSize": 13, "cursorStyle": "beam", "cursorBlink": true,
            "scrollbackLines": 10000, "bell": "visual"
          },
          "harness": {"notifyOnFinish": true, "notifyOnAwaiting": true}
        }
        """
        let cfg = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        #expect(cfg.sidebarVisible == true)
        #expect(cfg.sessionRecapThreshold == .twoHours)
    }

    @Test func repoSelectorRecentsRoundTrip() throws {
        var cfg = AppConfig.defaults
        cfg.recentProjectIds = ["proj-a", "proj-b"]
        cfg.recentWorktreeIdsByProject = ["proj-a": ["wt-1", "wt-2"]]
        let data = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
        #expect(decoded.recentProjectIds == ["proj-a", "proj-b"])
        #expect(decoded.recentWorktreeIdsByProject == ["proj-a": ["wt-1", "wt-2"]])
    }
}
