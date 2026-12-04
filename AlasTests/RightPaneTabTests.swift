import Testing
@testable import Alas

struct RightPaneTabTests {
    @Test(arguments: [
        (false, false, false, [RightPaneTab.changes, .files, .agent, .run, .schedules]),
        (true, false, false, [RightPaneTab.files, .agent, .run, .schedules]),
        (false, true, false, [RightPaneTab.changes, .files, .agent, .run, .schedules, .device]),
        (true, true, false, [RightPaneTab.files, .agent, .run, .schedules, .device]),
        (false, false, true, [RightPaneTab.changes, .files, .artifacts, .agent, .run, .schedules]),
        (true, false, true, [RightPaneTab.files, .artifacts, .agent, .run, .schedules]),
    ])
    func availableTabsFollowFolderAndDevices(
        isFolder: Bool, devices: Bool, artifacts: Bool, expected: [RightPaneTab]
    ) {
        #expect(RightPaneTab.available(isFolder: isFolder, devices: devices, artifacts: artifacts) == expected)
    }

    @Test(arguments: [
        (false, false, [RightPaneTab.changes, .files, .agent]),
        (true, false, [RightPaneTab.files, .agent]),
        (false, true, [RightPaneTab.changes, .files, .agent, .run]),
        (true, true, [RightPaneTab.files, .agent, .run]),
    ])
    func peerTabsOfferRunOnlyWhenTheHostServesScripts(isFolder: Bool, servesRuns: Bool, expected: [RightPaneTab]) {
        #expect(RightPaneTab.peerAvailable(isFolder: isFolder, servesRuns: servesRuns) == expected)
        // Artifacts, when the host serves them, sits after Files as locally.
        let withArtifacts = RightPaneTab.peerAvailable(isFolder: isFolder, servesRuns: servesRuns, servesArtifacts: true)
        #expect(withArtifacts == RightPaneTab.available(isFolder: isFolder, artifacts: true).filter { expected.contains($0) || $0 == .artifacts })
    }
}
