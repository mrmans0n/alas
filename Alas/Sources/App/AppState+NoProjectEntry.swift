import Foundation
import os

private let noProjectEntryLogger = Logger(subsystem: "io.nlopez.alas", category: "NoProjectEntry")

extension AppState {
    /// Turns the "No project" sidebar entry on or off.
    func setNoProjectEntryEnabled(_ enabled: Bool) {
        guard config.noProjectEntryEnabled != enabled else { return }
        config.noProjectEntryEnabled = enabled
        saveConfig()
        if enabled {
            Task { @MainActor in await syncNoProjectEntry() }
        } else {
            removeNoProjectEntry()
        }
    }

    /// Keeps the built-in folder project behind the "No project" entry in step
    /// with its setting. It exists only while the setting is on, so it never holds
    /// the home folder against a project the user adds there, and it is not
    /// created while one of the user's projects already owns the home folder.
    func syncNoProjectEntry() async {
        guard config.noProjectEntryEnabled else {
            removeNoProjectEntry()
            return
        }
        guard !projects.contains(where: \.isNoProject) else { return }
        if let owner = noProjectEntryHomeOwner {
            noProjectEntryLogger.info("No project entry unavailable: \(owner.name, privacy: .public) owns the home folder")
            return
        }
        do {
            _ = try await projectsManager.addProject(
                path: Self.noProjectEntryHome,
                displayName: "No project",
                icon: ProjectIcon(mode: .symbol, color: ProjectIcon.defaultColor, symbolName: "square.dashed"),
                kind: .folder,
                id: ProjectConfig.noProjectID
            )
        } catch {
            noProjectEntryLogger.error("Could not create the No project entry: \(error.localizedDescription, privacy: .public)")
            return
        }
        guard saveProjects() else {
            _ = projectsManager.removeProject(id: ProjectConfig.noProjectID)
            return
        }
        _ = await refreshAllProjectTopologies()
    }

    /// Removes the built-in project after its setting was turned off. Cancelling
    /// the prompt for its unsaved tabs keeps it, so the setting goes back on
    /// rather than leaving a project the sidebar no longer explains. While
    /// those tabs save before removal, the entry stays visible.
    private func removeNoProjectEntry() {
        guard projects.contains(where: \.isNoProject),
              removeProjectResult(id: ProjectConfig.noProjectID) == .cancelled
        else { return }
        config.noProjectEntryEnabled = true
        saveConfig()
    }

    /// The user's local project that already owns the home folder, as its
    /// root or one of its worktrees. The entry stays off while there is one.
    var noProjectEntryHomeOwner: ProjectConfig? {
        let home = Self.canonicalLocalPath(Self.noProjectEntryHome.path)
        return userProjects.first { project in
            project.host == nil
                && (Self.canonicalLocalPath(project.path) == home
                    || projectsManager.worktrees(projectId: project.id).contains {
                        Self.canonicalLocalPath($0.path.path) == home
                    })
        }
    }

    /// Releases the home folder from the built-in project before the user adds
    /// a local project there. Returns false when the user kept it, for example
    /// by cancelling the prompt for unsaved editor tabs.
    func releaseHomeFolderFromNoProjectEntry(forAddingProjectAt path: URL, host: String?) -> Bool {
        guard host == nil,
              let builtIn = projects.first(where: \.isNoProject),
              Self.canonicalLocalPath(path.path) == Self.canonicalLocalPath(builtIn.path)
        else { return true }
        return removeProject(id: builtIn.id)
    }

    /// Whether `id` names the "No project" entry's row, enabled or not.
    func isNoProjectWorktreeID(_ id: String) -> Bool {
        projectsManager.worktrees(projectId: ProjectConfig.noProjectID).contains { $0.id == id }
    }

    private static var noProjectEntryHome: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }

    private static func canonicalLocalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }
}
