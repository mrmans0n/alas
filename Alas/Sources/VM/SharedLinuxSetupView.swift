import SwiftUI

/// The Ubuntu image installer is the same whether a worktree VM or a project draft needs it.
struct SharedLinuxSetupView: View {
    @ObservedObject var installer: LinuxGoldenInstaller

    var body: some View {
        if let position = VMSetupSteps.position(of: installer.phase) {
            VMEmptyStateCard(
                icon: "desktopcomputer", title: "Setting up the Ubuntu image",
                subtitle: "This happens once. Every Linux VM starts from it."
            ) {
                VMSetupSteps(titles: titles, current: position.current, fraction: position.fraction)
            }
        } else {
            if case .failed(let message) = installer.phase {
                VMCallout(title: "Ubuntu setup couldn't finish", message: message)
            }
            VMEmptyStateCard(
                icon: "desktopcomputer", title: "Set up a Linux VM",
                subtitle: "Alas downloads Ubuntu once and prepares a base image. Every Linux VM starts from it."
            ) {
                EmptyView()
            } actions: {
                AlasButton(title: "Set up", style: .primary) {
                    Task { await installer.start() }
                }
            }
        }
    }

    /// A cached or just downloaded image is checksummed before converting;
    /// the first step says so rather than sitting at its download progress.
    private var titles: [String] {
        var titles = VMSetupSteps.linuxTitles
        if installer.phase == .checking { titles[0] = "Checking download…" }
        return titles
    }
}
