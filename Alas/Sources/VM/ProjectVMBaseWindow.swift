import AlasCore
import AppKit
import SwiftUI
import Virtualization

struct ProjectVMBaseWindow: View {
    static let sceneID = "project-vm-base"

    /// The scene's value: whose base of which guest the window customizes.
    struct Target: Codable, Hashable {
        let projectID: String
        let guest: VMGuestOS
    }

    let state: AppState
    let projectID: String
    let guest: VMGuestOS
    @ObservedObject private var installer: GoldenImageInstaller
    @ObservedObject private var linuxInstaller: LinuxGoldenInstaller
    @Environment(\.designScale) private var scale
    @Environment(\.theme) private var theme
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var displays = Displays()
    @State private var selection: ProjectVMBaseStore.State?
    @State private var sharedIntent: WorktreeVMManager.ProjectDraftMode?
    @State private var confirm: Confirmation?
    @State private var slots: SlotChoice?
    @State private var busy = false
    @State private var startingElsewhere: String?
    @State private var errorMessage: String?
    /// The project's playbook for this guest, resolved on refresh: the resolver reads the tree.
    @State private var playbook: VMPlaybookSource = .none

    @MainActor private final class Displays: ObservableObject {
        lazy var draft = VZVirtualMachineView()
        lazy var shared = VZVirtualMachineView()
    }

    private enum Confirmation {
        case discard(UUID), rebuild(UUID), remove(UUID)

        var title: String {
            switch self {
            case .discard: "Discard this draft?"
            case .rebuild: "Replace this draft from the shared base?"
            case .remove: "Remove the project base?"
            }
        }

        func message(guest: VMGuestOS) -> String {
            let image = guest == .linux ? "Ubuntu image" : "shared macOS image"
            let kind = guest == .linux ? "Linux" : "macOS"
            return switch self {
            case .discard: "The draft's changes are deleted. The saved project base stays in use."
            case .rebuild: "Use the current \(image) and this project's \(kind) playbook. The saved base stays in use until you save the new draft."
            case .remove: "New \(kind) VMs and Reset from scratch will use the default again. Existing VMs are unchanged."
            }
        }
    }

    private enum BootTarget {
        case draft(UUID, retrySetup: Bool = false)
        case shared(String)
    }
    private struct SlotChoice {
        let target: BootTarget
        let candidates: [String]
    }

    init(state: AppState, target: Target) {
        self.state = state
        projectID = target.projectID
        guest = target.guest
        _installer = ObservedObject(wrappedValue: state.goldenImageInstaller)
        _linuxInstaller = ObservedObject(wrappedValue: state.linuxGoldenInstaller)
    }

    private var vms: WorktreeVMManager { state.vmManager }
    private var project: ProjectConfig? {
        guard WorktreeVMManager.isSupported else { return nil }
        return state.projects.first { $0.id == projectID && $0.host == nil && !$0.isFolder }
    }

    private var isLinux: Bool { guest == .linux }
    private var kind: String { isLinux ? "Linux" : "macOS" }
    private var sharedImage: String { isLinux ? "Ubuntu image" : "shared macOS base" }

    var body: some View {
        VStack(spacing: 0) {
            if let project {
                header(project)
                if let message = errorMessage ?? selection?.draft.flatMap({ vms.projectDraftSetupErrors[$0.id] }) {
                    VMCallout(message: message, onDismiss: { errorMessage = nil })
                }
                if let slots {
                    slotCard(slots)
                } else if sharedIntent != nil {
                    sharedSetup
                } else if let draft = selection?.draft {
                    draftContent(draft)
                } else {
                    emptyContent
                }
            } else {
                VMEmptyStateCard(icon: "desktopcomputer", title: "Project unavailable",
                                 subtitle: "A project base needs a local Git project and a Mac with Apple silicon.")
            }
        }
        .frame(minWidth: 640, minHeight: 440)
        .background(theme.color("bg-1"))
        .navigationTitle(project.map { "\($0.name) · \(kind) Base" } ?? "Project \(kind) Base")
        .task(id: Target(projectID: projectID, guest: guest)) {
            refresh()
            if project != nil { prepare(.customize) }
        }
        .onChange(of: vms.projectBaseRevision) { refresh() }
        .onChange(of: scenePhase) {
            if scenePhase == .active {
                refresh()
                reloadSharedImage()
                continueIfSharedBaseReady()
            }
        }
        .onChange(of: installer.phase) { continueIfSharedBaseReady() }
        .onChange(of: linuxInstaller.phase) { continueIfSharedBaseReady() }
        .alert(confirm?.title ?? "", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
               presenting: confirm) { action in
            Button(actionLabel(action), role: .destructive) { execute(action) }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            Text(action.message(guest: guest))
        }
    }

    private func header(_ project: ProjectConfig) -> some View {
        VStack(alignment: .leading, spacing: scale.space[2]) {
            ProjectVMBaseStatusText(state: state, project: project, guest: guest, selection: selection, playbook: playbook)
            Text("Do not copy credentials to the guest disk. Future worktree VMs inherit its files.")
                .font(scale.metaFont).foregroundStyle(theme.color("warn"))
            HStack {
                if let draft = selection?.draft {
                    AlasButton(title: "Transfer Folder", compact: true) {
                        let url = vms.projectDraftTransferDirectory(draft.id)
                        do {
                            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        } catch { errorMessage = error.localizedDescription }
                    }
                    AlasButton(title: "Discard Draft…", style: .subtle, compact: true) { confirm = .discard(draft.id) }
                        .vmDisabled(busy)
                    AlasButton(title: "Rebuild from Shared Base…", style: .subtle, compact: true) { confirm = .rebuild(draft.id) }
                        .vmDisabled(busy || vms.isProjectDraftSettingUp(draft.id))
                    Spacer()
                    let elsewhere = vms.projectDraftRecordStatus(draftID: draft.id, guest: guest).runningElsewhere
                    AlasButton(title: busy ? "Working…" : "Save as Project Base", style: .primary, compact: true) {
                        perform { _ = try await vms.saveProjectBase(projectID: projectID, guest: guest, draftID: draft.id) }
                    }
                    .vmDisabled(busy || draft.setup != .ready || vms.isProjectDraftSettingUp(draft.id) || elsewhere != nil)
                } else {
                    AlasButton(title: "Rebuild from Shared Base", compact: true) { prepare(.rebuild(expectedDraft: nil)) }
                        .vmDisabled(busy || sharedIntent != nil)
                    Spacer()
                    if let base = selection?.base {
                        AlasButton(title: "Remove Project Base…", style: .subtle, compact: true) { confirm = .remove(base.id) }
                            .vmDisabled(busy)
                    }
                }
            }
        }
        .padding(scale.space[4])
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var emptyContent: some View {
        VMEmptyStateCard(icon: "desktopcomputer", title: busy ? "Preparing the draft" : "No open draft", busy: busy) {
            EmptyView()
        } actions: {
            AlasButton(title: "Customize", style: .primary) { prepare(.customize) }.vmDisabled(busy)
        }
    }

    @ViewBuilder
    private func draftContent(_ draft: ProjectVMBaseStore.Draft) -> some View {
        let recordID = VMIdentity.projectDraftRecordID(draft.id, guest: guest)
        let record = vms.projectDraftRecordStatus(draftID: draft.id, guest: guest)
        if vms.isProjectDraftSettingUp(draft.id) {
            VMCallout(
                tone: .info, title: "Running the playbook",
                message: vms.playbookRunner.progress[recordID]?.step ?? "Save is available after it succeeds."
            ) {} actions: {
                if let log = vms.playbookRunner.progress[recordID]?.log {
                    AlasButton(title: "Show log", compact: true) { NSWorkspace.shared.open(log) }
                }
            }
        } else if case .failed(let exitCode, let summary, let timedOut) = draft.setup {
            let failure = VMSetupFailure(exitCode: exitCode, timedOut: timedOut ?? false, summary: summary)
            VMCallout(
                title: "Guest setup failed",
                message: VMTabScreen.setupFailureMessage(failure)
                    + " Retry runs the same playbook on this disk without undoing its previous changes."
            ) {} actions: {
                AlasButton(title: "Retry", compact: true) {
                    perform { try await boot(.draft(draft.id, retrySetup: true)) }
                }.vmDisabled(busy || record.runningElsewhere != nil || vms.projectDraftMayStillRun.contains(draft.id))
            }
        } else if draft.setup == .obsolete {
            VMCallout(
                title: "Prepared with a guest setup script",
                message: "Alas no longer runs guest setup scripts. Discard this draft and prepare a new one.")
        } else if draft.setup == .pending, vms.projectDraftSetupErrors[draft.id] != nil {
            AlasButton(title: "Retry Setup", compact: true) {
                perform { try await vms.retryProjectDraftSetup(projectID: projectID, guest: guest, draftID: draft.id) }
            }.vmDisabled(busy || record.runningElsewhere != nil || vms.projectDraftMayStillRun.contains(draft.id))
        }
        if let vm = vms.runningVMs[recordID] {
            Text("Sign-in steps run in each worktree VM, not in the base, so no credentials reach a disk other VMs clone.")
                .font(scale.metaFont).foregroundStyle(theme.color("fg-muted"))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, scale.space[3]).padding(.vertical, scale.space[2])
            VMDisplaySurface(view: displays.draft, virtualMachine: vm.vm, onUserInput: { state.noteVMUserInput(recordID: recordID) })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let elsewhere = record.runningElsewhere ?? startingElsewhere
            VMEmptyStateCard(icon: "desktopcomputer", title: elsewhere.map { "Running in \($0)" } ?? "The project setup VM is off",
                             subtitle: "Its disk is kept until you save, discard, or rebuild the draft.",
                             busy: vms.isStarting(recordID)) {
                EmptyView()
            } actions: {
                AlasButton(title: "Start VM", icon: "play.fill", style: .primary) { perform { try await boot(.draft(draft.id)) } }
                    .vmDisabled(busy || record.runningElsewhere != nil)
            }
        }
    }

    private var sharedSetup: some View {
        VStack(spacing: 0) {
            HStack {
                Text("The \(sharedImage) is needed to create this draft.").font(scale.metaFont)
                Spacer()
                if sharedSetupRunning {
                    AlasButton(title: "Cancel Setup", style: .subtle, compact: true) {
                        if isLinux { linuxInstaller.cancel() } else { installer.cancelSetup() }
                        sharedIntent = nil
                    }
                } else {
                    AlasButton(title: "Back", style: .subtle, compact: true) { sharedIntent = nil }
                }
            }
            .padding(scale.space[3])
            if isLinux {
                SharedLinuxSetupView(installer: linuxInstaller)
            } else {
                SharedMacOSSetupView(installer: installer, vms: vms, build: awaitingBuild, display: { displays.shared }, finishing: busy,
                    start: { build in perform { try await boot(.shared(build)) } },
                    finish: { build in perform {
                        try await SharedMacOSSetupView.finish(build: build, vms: vms, installer: installer)
                    } })
            }
        }
    }

    private var sharedSetupRunning: Bool {
        isLinux ? VMSetupSteps.position(of: linuxInstaller.phase) != nil : VMSetupSteps.position(of: installer.phase) != nil
    }

    private var awaitingBuild: String? {
        if case .awaitingSetup(let build) = installer.phase { return build }
        return nil
    }

    private func slotCard(_ choice: SlotChoice) -> some View {
        VMEmptyStateCard(icon: "desktopcomputer", title: "Both macOS VM slots are in use",
                         subtitle: choice.candidates.isEmpty ? "Free a slot in the Alas window that owns a VM, then try again." : "Free a slot to start this VM.") {
            EmptyView()
        } actions: {
            ForEach(choice.candidates, id: \.self) { candidate in
                AlasButton(title: VMSlotCard.releaseTitle(recordID: candidate, name: state.vmDisplayName(forRecordID: candidate))) {
                    perform { try await boot(choice.target, pausing: candidate) }
                }
            }
            AlasButton(title: "Cancel", style: .subtle) { slots = nil }
        }
    }

    private func boot(_ target: BootTarget, pausing candidate: String? = nil) async throws {
        slots = nil
        startingElsewhere = nil
        let result: VMStartOutcome
        switch target {
        case .draft(let draft, let retrySetup):
            result = try await vms.startProjectDraft(
                projectID: projectID, guest: guest, draftID: draft, retrySetup: retrySetup, pausing: candidate)
        case .shared(let build):
            if let candidate {
                result = .running(try await vms.startVM(worktreeID: WorktreeVMManager.goldenIDPrefix + build, pausing: candidate))
            } else {
                result = try await vms.startGolden(build: build)
            }
        }
        switch result {
        case .running: break
        case .runningElsewhere(let label): startingElsewhere = label
        case .needsUserChoice(let candidates): slots = SlotChoice(target: target, candidates: candidates)
        }
        if case .shared = target, let startingElsewhere {
            errorMessage = "The shared macOS setup VM is running in \(startingElsewhere)."
        }
    }

    private func prepare(_ mode: WorktreeVMManager.ProjectDraftMode) {
        perform { try await prepareDraft(mode) }
    }

    private func prepareDraft(_ mode: WorktreeVMManager.ProjectDraftMode) async throws {
        guard let project else { return }
        let playbook: VMPlaybookSnapshot?
        switch state.vmPlaybookSource(for: project, guest: guest) {
        case .none: playbook = nil
        case .invalid(let reason):
            errorMessage = reason
            return
        case .playbook(let resolved):
            playbook = VMPlaybookSnapshot(
                source: URL(fileURLWithPath: project.path, isDirectory: true)
                    .appendingPathComponent(VMPlaybookResolver.relativeDirectory, isDirectory: true),
                playbook: resolved)
        }
        switch try await vms.prepareProjectDraft(projectID: projectID, guest: guest, playbook: playbook, mode: mode) {
        case .draft(let draft):
            sharedIntent = nil
            try await boot(.draft(draft.id))
        case .needsSharedBase:
            sharedIntent = mode
            reloadSharedImage()
        }
    }

    private func reloadSharedImage() {
        if isLinux { linuxInstaller.reloadFromDisk() } else { installer.reloadFromDisk() }
    }

    private func continueIfSharedBaseReady() {
        guard !busy, let intent = sharedIntent, vms.isProjectDraftSharedBaseReady(guest: guest) else { return }
        sharedIntent = nil
        prepare(intent)
    }

    private func refresh() {
        playbook = project.map { state.vmPlaybookSource(for: $0, guest: guest) } ?? .none
        do { selection = try vms.projectBaseStatus(projectID: projectID, guest: guest) }
        catch {
            selection = nil
            errorMessage = error.localizedDescription
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        errorMessage = nil
        Task {
            do { try await action() }
            catch { errorMessage = error.localizedDescription }
            refresh()
            busy = false
            // The installer may have notified us while the action was still busy.
            continueIfSharedBaseReady()
        }
    }

    private func actionLabel(_ action: Confirmation) -> String {
        switch action {
        case .discard: "Discard Draft"
        case .rebuild: "Rebuild"
        case .remove: "Remove Base"
        }
    }

    private func execute(_ action: Confirmation) {
        switch action {
        case .discard(let draft):
            perform { try await vms.discardProjectDraft(projectID: projectID, guest: guest, draftID: draft) }
        case .rebuild(let draft):
            prepare(.rebuild(expectedDraft: draft))
        case .remove(let base):
            perform { try vms.removeProjectBase(projectID: projectID, guest: guest, baseID: base) }
        }
    }
}

struct ProjectVMBaseStatusText: View {
    let state: AppState
    let project: ProjectConfig
    let guest: VMGuestOS
    let selection: ProjectVMBaseStore.State?
    /// The project's playbook for `guest`, resolved by the caller outside `body`.
    let playbook: VMPlaybookSource
    @Environment(\.designScale) private var scale
    @Environment(\.theme) private var theme

    private var kind: String { guest == .linux ? "Linux" : "macOS" }
    private var sharedImage: String { guest == .linux ? "Ubuntu image" : "shared macOS image" }

    var body: some View {
        VStack(alignment: .leading, spacing: scale.space[1]) {
            if let selection {
                if let base = selection.base {
                    Text("Saved \(kind) project base · \(base.savedAt.formatted(date: .abbreviated, time: .shortened))")
                    Text("New \(kind) VMs and Reset from scratch use this base without running the playbook.")
                    if let shared = WorktreeVMManager.currentGolden(guest, root: state.vmManager.root) {
                        if shared.build != base.provenance.sharedBuild || shared.sealedAt != base.provenance.sharedSealedAt {
                            Text("The \(sharedImage) has changed since this base was prepared.")
                        }
                    } else {
                        Text("The \(sharedImage) is unavailable. The saved project base still works.")
                    }
                    if let fingerprint = playbook.playbook?.fingerprint, fingerprint != base.provenance.playbookFingerprint {
                        Text(base.provenance.playbookFingerprint == nil
                             ? "This base was prepared before the \(kind) playbook."
                             : "The \(kind) playbook has changed since this base was prepared.")
                    }
                } else {
                    switch playbook {
                    case .playbook:
                        Text("New \(kind) VMs use the default base and run the \(kind) playbook.")
                    case .none:
                        Text("New \(kind) VMs use the default base. There is no \(kind) playbook.")
                    case .invalid(let reason):
                        Text("New \(kind) VMs can't be provisioned: \(reason)")
                    }
                }
                if selection.draft != nil { Text("\(kind) project base draft saved on this Mac.") }
            } else {
                Text("\(kind) project base status is unavailable.")
            }
        }
        .font(scale.metaFont)
        .foregroundStyle(theme.color("fg-muted"))
    }
}
