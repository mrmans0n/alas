import Foundation
import os

private let noProjectEntryLogger = Logger(subsystem: "io.nlopez.alas", category: "NoProjectEntry")

extension AppState {
    /// Turns the "No project" debug flag on or off.
    func setNoProjectEntryEnabled(_ enabled: Bool) {
        guard config.noProjectEntryEnabled != enabled else { return }
        config.noProjectEntryEnabled = enabled
        saveConfig()
        Task { @MainActor in await syncNoProjectEntry() }
    }

    /// Creates the built-in folder project behind the "No project" entry the
    /// first time its flag is on. Turning the flag off only hides the entry:
    /// the project and its sessions stay, so turning it back on restores them.
    func syncNoProjectEntry() async {
        guard config.noProjectEntryEnabled else {
            if let selected = selectedWorktreeId, isNoProjectWorktreeID(selected) {
                selectWorktree(id: resolvedSelectionForActiveSpaceForStartup())
            }
            return
        }
        guard !projects.contains(where: \.isNoProject) else { return }
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        do {
            _ = try await projectsManager.addProject(
                path: home,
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

    /// Whether `id` names the "No project" entry's row, enabled or not.
    func isNoProjectWorktreeID(_ id: String) -> Bool {
        projectsManager.worktrees(projectId: ProjectConfig.noProjectID).contains { $0.id == id }
    }
}
