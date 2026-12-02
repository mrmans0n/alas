import Foundation
import Testing
@testable import Alas

@Suite("Workspace definition dialog model")
struct WorkspaceDefinitionDialogModelTests {
    @Test func trimsNameFiltersToExactHostAndGitProjectsAndPreventsDuplicateMembers() {
        let local = project(id: "local", name: "Local", path: "/repos/local")
        let remote = project(id: "remote", name: "Remote", path: "/repos/remote", host: "builder")
        var folder = project(id: "folder", name: "Notes", path: "/notes")
        folder.kind = .folder
        var model = WorkspaceDefinitionDialogModel(
            name: "  Release train  ", executionLocation: .local, projects: [local, remote, folder])

        #expect(model.trimmedName == "Release train")
        #expect(model.eligibleProjects.map(\.id) == ["local"])
        let added = model.add(project: local)
        let duplicated = model.add(project: local)
        #expect(added)
        #expect(!duplicated)
        let addedFolder = model.add(project: folder)
        #expect(!addedFolder)
        #expect(model.members.map(\.projectID) == ["local"])
    }

    @Test func preservesMemberIdentityAndOnlyChangesFutureDefinition() {
        let project = project(id: "one", name: "One", path: "/repos/one")
        let member = WorkspaceMember(projectID: project.id, fallbackProjectName: project.name, fallbackRepositoryRoot: project.path)
        let workspace = Workspace(name: "Release", executionLocation: .local, members: [member])
        var model = WorkspaceDefinitionDialogModel(editing: workspace, projects: [project])
        model.name = "  Next release "

        let definition = model.definition()

        #expect(definition.name == "Next release")
        #expect(definition.members.map(\.id) == [member.id])
        #expect(definition.id == workspace.id)
        #expect(model.saveTitle == "Save for Future Checkouts")
    }

    @Test(arguments: [
        ("three", "one", ["three", "one", "two"]),
        ("one", "three", ["two", "three", "one"]),
        ("one", "missing", ["one", "two", "three"]),
    ])
    func movesMemberToTheTargetsPlace(moving: String, target: String, expected: [String]) {
        let projects = ["one", "two", "three"].map { project(id: $0, name: $0, path: "/repos/\($0)") }
        var model = WorkspaceDefinitionDialogModel(name: "Release", executionLocation: .local, projects: projects)
        projects.forEach { model.add(project: $0) }

        model.moveMember(projectID: moving, to: target)

        #expect(model.members.map(\.projectID) == expected)
    }

    @Test @MainActor func typedPlacementRetainsLegacyProjectProjection() {
        let space = SpaceConfig(id: "main", name: "Main", emoji: "🏠", projectIds: ["one", "two"], members: nil, lastSelectedWorktreeId: nil, createdAt: .distantPast)
        let manager = SpacesManager(file: .init(activeSpaceId: "main", spaces: [space]))
        let workspaceID = UUID()

        let legacyMembers = manager.activeSpace?.members ?? manager.activeSpace?.projectIds.map(SpaceMemberReference.project) ?? []
        manager.setTypedMembers(legacyMembers + [.workspace(workspaceID)], forSpace: "main")

        #expect(manager.activeSpace?.members == [.project("one"), .project("two"), .workspace(workspaceID)])
        #expect(manager.activeSpace?.projectIds == ["one", "two"])
    }
}

private func project(id: String, name: String, path: String, host: String? = nil) -> ProjectConfig {
    ProjectConfig(id: id, name: name, path: path, color: "#fff", addedAt: .distantPast, host: host)
}
