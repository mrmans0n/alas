import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasCode
import AlasAgents
import AlasACP
import AlasAgentKit

@MainActor
public struct AlasCLICommandRouter {
    /// Resolves who sent each command and serves the worktrees it acts on.
    var host: AlasHost
    var openRelativeFile: (String, String) -> Void
    var openExternalFile: (URL, String) -> Void
    var openRelativeFileAtLines: (String, String, ClosedRange<Int>) -> Void = { _, _, _ in }
    var openExternalFileAtLines: (URL, String, ClosedRange<Int>) -> Void = { _, _, _ in }
    var focusWorktree: (Worktree) -> Void = { _ in }
    var createWorktree: (Worktree, String, String?, HostCaller) async -> AlasCLIResponse = { _, _, _, _ in
        .error("Creating worktrees from the terminal is not available yet.")
    }
    var deleteWorktree: (Worktree, Bool, Bool, HostCaller) async -> AlasCLIResponse = { _, _, _, _ in
        .error("Deleting worktrees from the terminal is not available yet.")
    }
    var openReviewChanges: (Worktree) -> Void = { _ in }
    var openReview: (Worktree, String, HostCaller) async -> AlasCLIResponse = { _, _, _ in
        .error("Opening provider reviews from the terminal is not available yet.")
    }
    var workspaceCommand: (AlasCLIRequest.WorkspaceCommand, HostCaller) async -> AlasCLIResponse = { _, _ in
        .error("Workspace automation is not available yet.")
    }
    var previewCommand: (WebPreviewCommand, SessionOwnerID, String?) async -> AlasCLIResponse = { _, _, _ in
        .error("Preview automation is not available.")
    }
    var computerCommand: (ComputerUseCommand, String) async -> AlasCLIResponse = { _, _ in
        .error("Computer use is not available.")
    }
    /// `vm_run`: the command, its timeout in seconds, the VM it names, and the calling session.
    var vmRun: (String, Int, VMGuestOS?, String) async -> AlasCLIResponse = { _, _, _, _ in
        .error("Worktree VMs are not available.")
    }
    /// `vm_status` for the VM it names and the calling session.
    var vmStatus: (VMGuestOS?, String) async -> AlasCLIResponse = { _, _ in
        .error("Worktree VMs are not available.")
    }
    /// A `device_*` command and the calling session.
    var deviceCommand: (DeviceCommand, String) async -> AlasCLIResponse = { _, _ in
        .error("device_unavailable: Device control is not available.")
    }
    var activateApp: () -> Void
    /// On a headless host, screen-bound commands are refused.
    var isHeadless = false

    public init(
        host: AlasHost,
        openRelativeFile: @escaping (String, String) -> Void,
        openExternalFile: @escaping (URL, String) -> Void,
        openRelativeFileAtLines: @escaping (String, String, ClosedRange<Int>) -> Void = { _, _, _ in },
        openExternalFileAtLines: @escaping (URL, String, ClosedRange<Int>) -> Void = { _, _, _ in },
        focusWorktree: @escaping (Worktree) -> Void = { _ in },
        createWorktree: @escaping (Worktree, String, String?, HostCaller) async -> AlasCLIResponse = { _, _, _, _ in
            .error("Creating worktrees from the terminal is not available yet.")
        },
        deleteWorktree: @escaping (Worktree, Bool, Bool, HostCaller) async -> AlasCLIResponse = { _, _, _, _ in
            .error("Deleting worktrees from the terminal is not available yet.")
        },
        openReviewChanges: @escaping (Worktree) -> Void = { _ in },
        openReview: @escaping (Worktree, String, HostCaller) async -> AlasCLIResponse = { _, _, _ in
            .error("Opening provider reviews from the terminal is not available yet.")
        },
        workspaceCommand: @escaping (AlasCLIRequest.WorkspaceCommand, HostCaller) async -> AlasCLIResponse = { _, _ in
            .error("Workspace automation is not available yet.")
        },
        previewCommand: @escaping (WebPreviewCommand, SessionOwnerID, String?) async -> AlasCLIResponse = { _, _, _ in
            .error("Preview automation is not available.")
        },
        computerCommand: @escaping (ComputerUseCommand, String) async -> AlasCLIResponse = { _, _ in
            .error("Computer use is not available.")
        },
        vmRun: @escaping (String, Int, VMGuestOS?, String) async -> AlasCLIResponse = { _, _, _, _ in
            .error("Worktree VMs are not available.")
        },
        vmStatus: @escaping (VMGuestOS?, String) async -> AlasCLIResponse = { _, _ in
            .error("Worktree VMs are not available.")
        },
        deviceCommand: @escaping (DeviceCommand, String) async -> AlasCLIResponse = { _, _ in
            .error("device_unavailable: Device control is not available.")
        },
        activateApp: @escaping () -> Void,
        isHeadless: Bool = false
    ) {
        self.host = host
        self.openRelativeFile = openRelativeFile
        self.openExternalFile = openExternalFile
        self.openRelativeFileAtLines = openRelativeFileAtLines
        self.openExternalFileAtLines = openExternalFileAtLines
        self.focusWorktree = focusWorktree
        self.createWorktree = createWorktree
        self.deleteWorktree = deleteWorktree
        self.openReviewChanges = openReviewChanges
        self.openReview = openReview
        self.workspaceCommand = workspaceCommand
        self.previewCommand = previewCommand
        self.computerCommand = computerCommand
        self.vmRun = vmRun
        self.vmStatus = vmStatus
        self.deviceCommand = deviceCommand
        self.activateApp = activateApp
        self.isHeadless = isHeadless
    }

    /// Also used by plugins (`review/comment`), so they take the CLI's paths rather than a copy of them.
    var service: AlasActionService {
        AlasActionService(
            visibleWorktrees: { [host] in host.worktrees.list().map(\.worktree) },
            openRelativeFile: openRelativeFile,
            openExternalFile: openExternalFile,
            openRelativeFileAtLines: openRelativeFileAtLines,
            openExternalFileAtLines: openExternalFileAtLines,
            focusWorktree: focusWorktree,
            openReviewChanges: openReviewChanges,
            openReview: openReview,
            activateApp: activateApp
        )
    }

    /// The one-line reply to `visual_show`; the MCP bridge reads `presentation` to word its result.
    public static func visualShowReply(id: UUID, presentation: ACPVisualAid.Presentation) -> String {
        #"{"visual_id":"\#(id.uuidString)","presentation":"\#(presentation.rawValue)"}"#
    }

    /// One JSON line: {"bytes":…,"kind":"…","path":"…","title":"…","unchanged":…,"version":…}
    public static func artifactPublishReply(_ publication: ArtifactPublication) -> String {
        struct Reply: Encodable {
            let path: String
            let version: Int
            let title: String
            let kind: String
            let bytes: Int
            let unchanged: Bool
        }
        let reply = Reply(
            path: publication.artifact.path, version: publication.version.number, title: publication.artifact.title,
            kind: publication.artifact.kind.rawValue, bytes: publication.version.byteSize, unchanged: publication.unchanged)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(reply)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    public func handle(_ request: AlasCLIRequest) async -> AlasCLIResponse {
        if isHeadless, Self.isScreenBound(request.command) { return Self.headlessRefusal }
        let service = self.service
        let callers = host.callers
        // Attributed to the session only once the host knows it.
        let caller: HostCaller = request.sessionId.flatMap { id in callers.owner(ofSession: id).map { _ in .session(id: id) } } ?? .cli
        if let sessionId = request.sessionId, let removed = Self.peerChildRemovedTool(request.command) {
            do {
                if try await callers.isPeerChild(sessionId) {
                    return .error("\(removed) is not available to a session delegated from another machine.")
                }
            } catch {
                return .error("\(removed) is not available: Alas could not check whether this session was delegated from another machine.")
            }
        }
        switch request.command {
        case .preview(let command):
            let owner: SessionOwnerID
            if let sessionID = request.sessionId {
                guard let resolved = callers.owner(ofSession: sessionID) else {
                    return .error("Unknown Alas session. Preview commands cannot fall back to another owner.")
                }
                owner = resolved
            } else if let cwd = request.cwd, let worktree = callers.worktree(owning: cwd) {
                owner = .worktree(worktree.id)
            } else {
                return .error("not inside an Alas worktree")
            }
            return await previewCommand(command, owner, request.sessionId)
        case .computer(let command):
            guard let sessionID = computerUseCaller(request.sessionId) else {
                return .error("computer_unsupported_caller: Computer use is only available to ACP agent sessions.")
            }
            return await computerCommand(command, sessionID)
        case .vmRun(let command, let timeoutSeconds, let vm):
            guard let sessionID = computerUseCaller(request.sessionId) else { return Self.vmUnsupportedCaller }
            return await vmRun(command, timeoutSeconds, vm, sessionID)
        case .vmStatus(let vm):
            guard let sessionID = computerUseCaller(request.sessionId) else { return Self.vmUnsupportedCaller }
            return await vmStatus(vm, sessionID)
        case .device(let command):
            guard let sessionID = computerUseCaller(request.sessionId) else {
                return .error("device_unsupported_caller: Device tools are only available to ACP agent sessions.")
            }
            return await deviceCommand(command, sessionID)
        case .workspace(let command):
            return await workspaceCommand(command, caller)
        case .visualShow(let title, let html, let question, let presentation, let toolCallId):
            guard let sessionId = request.sessionId, callers.acpOrigin(ofSession: sessionId) != nil else {
                return .error("visual_show is only available to ACP agent sessions")
            }
            let resolved = ACPVisualAid.resolvePresentation(requested: presentation, hasQuestion: question != nil)
            let visual = ACPVisualAid(
                id: UUID(), title: title, html: html, question: question,
                presentation: resolved, answer: nil, createdAt: Date(), toolCallId: toolCallId
            )
            do {
                try await host.sessions.showVisualAid(visual, in: sessionId, caller: caller)
                return .text([Self.visualShowReply(id: visual.id, presentation: resolved)])
            } catch {
                return .error("This session can't show visuals right now.")
            }
        case .artifactPublish(let path, let title, let note, let toolCallId):
            guard let sessionId = request.sessionId else { return .error("artifact_publish needs an Alas session") }
            do {
                let publication = try await host.artifacts.publish(
                    path: path, title: title, note: note, toolCallId: toolCallId, sessionID: sessionId, caller: caller)
                return .text([Self.artifactPublishReply(publication)])
            } catch let error as ArtifactPublishError {
                return .error(error.reply)
            } catch {
                return .error(ArtifactPublishError.storeFailed(error.localizedDescription).reply)
            }
        case .agentList, .sessionList, .sessionNew, .sessionSend, .sessionAction:
            guard let sessionId = request.sessionId,
                  callers.acpOrigin(ofSession: sessionId) != nil else {
                return .error("session commands require an originating ACP session")
            }
            // Anchor worktree selectors on the caller's host, like the origin path below.
            let request = await callers.worktree(ofSession: sessionId, cwd: nil)
                .map { request.virtualizingPaths(like: $0.path.path) } ?? request

            switch request.command {
            case .agentList(let worktree, let peer):
                return await host.delegation.agents(worktree: worktree, peer: peer, caller: caller)
            case .sessionList:
                return await host.delegation.list(caller: caller)
            case .sessionNew(let prompt, let agentID, let worktree, let model, let reasoning, let role, let peer, let project):
                let target: ACPDelegatedSessionWorktreeTarget
                switch worktree {
                case .current:
                    target = .current
                case .existing(let worktreeID):
                    target = .existing(worktreeId: worktreeID)
                case .new(let branch, let base):
                    target = .new(branch: branch, base: base)
                }
                return await host.delegation.create(
                    ACPDelegatedSessionNewRequest(
                        prompt: prompt,
                        agentId: agentID,
                        worktree: target,
                        modelSelection: ACPDelegatedModelSelection(model: model, reasoning: reasoning),
                        role: role,
                        peer: peer,
                        project: project
                    ),
                    caller: caller
                )
            case .sessionSend(let sessionID, let prompt):
                return await host.delegation.send(
                    ACPDelegatedSessionMessageRequest(targetSessionId: sessionID, prompt: prompt), caller: caller
                )
            case .sessionAction(let action):
                return await host.delegation.perform(action, caller: caller)
            default:
                preconditionFailure("Session command switch must be exhaustive")
            }
        default:
            break
        }

        // Resolve the origin worktree: exact legacy session first, else cwd.
        // Checkout-owned terminal sessions intentionally do not collapse to a
        // synthetic worktree ID; their repository target is the current cwd.
        let requestOwner = request.sessionId.flatMap(callers.owner(ofSession:))
        if case .notify(let body, let title, let level) = request.command,
           let sessionId = request.sessionId,
           let owner = requestOwner,
           case .workspaceCheckout = owner {
            return notify(body, title: title, level: level, from: .checkoutSession(sessionId, owner: owner), caller: caller)
        }
        switch request.command {
        case .prCreate, .prStatus, .stackShip:
            if case .workspaceCheckout = requestOwner {
                return .error("The PR shepherd does not support Workspace checkouts yet. Use a regular worktree.")
            }
        default:
            break
        }
        let origin: Worktree
        let originOwner: SessionOwnerID?
        if let sessionId = request.sessionId,
           let resolved = await callers.worktree(ofSession: sessionId, cwd: request.cwd) {
            origin = resolved
            originOwner = requestOwner ?? .worktree(resolved.id)
        } else if let owner = requestOwner,
                  case .workspaceCheckout = owner {
            return .error("Unknown Alas terminal session.")
        } else if let cwd = request.cwd, let resolved = callers.worktree(owning: cwd) {
            origin = resolved
            originOwner = .worktree(resolved.id)
        } else if request.sessionId != nil {
            return .error("Unknown Alas terminal session.")
        } else {
            return .error("not inside an Alas worktree")
        }

        let projectWorktrees = service.visibleWorktrees().filter { $0.projectId == origin.projectId }
        // `list` and `switch` see the whole sidebar group: a local Project and the Machines linked to it.
        let projects = host.core.projects
        let primaryId = projects.projects.first { $0.id == origin.projectId }?.linkedProjectId ?? origin.projectId
        let groupIds = Set([primaryId] + projects.linkedProjects(of: primaryId).map(\.id))
        let groupWorktrees = service.visibleWorktrees().filter { groupIds.contains($0.projectId) }
        let request = request.virtualizingPaths(like: origin.path.path)
        switch request.command {
        case .resolve:
            return .ok
        case .open(let paths):
            return service.open(paths: paths, fallbackWorktreeId: origin.id)
        case .openAt(let path, let line, let endLine):
            return service.openAt(
                path: path,
                line: line,
                endLine: endLine,
                fallbackWorktreeId: origin.id
            )
        case .notify(let body, let title, let level):
            return notify(
                body, title: title, level: level,
                from: .worktree(origin, sessionID: request.sessionId, owner: originOwner), caller: caller
            )
        case .worktree(.list):
            return .text(AlasCLIWorktreeResolver.rows(worktrees: groupWorktrees, currentWorktreeId: origin.id))
        case .worktree(.switch(let target)):
            // The caller's own machine wins, so `main` means this machine's main.
            if case .matched = AlasCLIWorktreeResolver.resolve(target: target, worktrees: projectWorktrees) {
                return service.switch(target: target, projectWorktrees: projectWorktrees)
            }
            return service.switch(target: target, projectWorktrees: groupWorktrees)
        case .worktree(.new(let branch, let base)):
            return await createWorktree(origin, branch, base, caller)
        case .worktree(.delete(let target, let force, let keepBranch)):
            switch AlasCLIWorktreeResolver.resolve(target: target, worktrees: projectWorktrees) {
            case .matched(let worktree):
                return await deleteWorktree(worktree, force, keepBranch, caller)
            case .missing(let target):
                return .error("unknown worktree \"\(target)\"")
            case .ambiguous(let labels):
                return .error("ambiguous worktree \"\(target)\"; matches: \(labels.joined(separator: ", "))")
            }
        case .workspace, .preview, .computer, .vmRun, .vmStatus, .device:
            preconditionFailure("Workspace commands are handled before generic origin resolution")
        case .review(.localChanges(let worktreeOverride)):
            switch service.reviewOrigin(origin: origin, override: worktreeOverride, projectWorktrees: projectWorktrees) {
            case .success(let reviewOrigin):
                return service.reviewLocal(origin: reviewOrigin)
            case .failure(let error):
                return .error(error.message)
            }
        case .review(.target(let target, let worktreeOverride)):
            switch service.reviewOrigin(origin: origin, override: worktreeOverride, projectWorktrees: projectWorktrees) {
            case .success(let reviewOrigin):
                return await service.reviewTarget(origin: reviewOrigin, target: target, caller: caller)
            case .failure(let error):
                return .error(error.message)
            }
        case .review(.comments(let sessionID, let state)):
            return host.reviews.comments(
                origin: origin, sessionID: sessionID, filter: state, projectWorktrees: projectWorktrees
            )
        case .review(.reply(let commentID, let body)):
            return host.reviews.reply(
                origin: origin, commentID: commentID, body: body, projectWorktrees: projectWorktrees
            )
        case .review(.resolve(let commentID, let reply, let reopen)):
            return host.reviews.resolve(
                origin: origin, commentID: commentID, reply: reply, reopen: reopen, projectWorktrees: projectWorktrees
            )
        case .review(.commentAdd(let path, let startLine, let endLine, let side, let body, let sessionID)):
            return await host.reviews.addComment(
                origin: origin, path: path, startLine: startLine, endLine: endLine,
                side: side, body: body, sessionID: sessionID, projectWorktrees: projectWorktrees
            )
        case .review(.finish(let sessionID, let verdict, let summary)):
            return host.reviews.finish(
                origin: origin, sessionID: sessionID, verdict: verdict, summary: summary,
                projectWorktrees: projectWorktrees
            )
        case .agentList, .sessionList, .sessionNew, .sessionSend, .sessionAction:
            preconditionFailure("Session commands are handled before generic origin resolution")
        case .visualShow:
            preconditionFailure("visual_show is handled before generic origin resolution")
        case .artifactPublish:
            preconditionFailure("artifact_publish is handled before generic origin resolution")
        case .prCreate(let params):
            guard let sessionId = request.sessionId, callers.acpOrigin(ofSession: sessionId) != nil else {
                return .error("pr_create is only available to ACP agent sessions.")
            }
            return await host.prs.create(
                sessionID: sessionId, worktreeID: origin.id, title: params.title, body: params.body, draft: params.draft, base: params.base
            )
        case .prStatus:
            guard let sessionId = request.sessionId, callers.acpOrigin(ofSession: sessionId) != nil else {
                return .error("pr_status is only available to ACP agent sessions.")
            }
            return await host.prs.status(sessionID: sessionId, worktreeID: origin.id)
        case .stackShip:
            guard let sessionId = request.sessionId, callers.acpOrigin(ofSession: sessionId) != nil else {
                return .error("stack_ship is only available to ACP agent sessions.")
            }
            return await host.prs.shipStack(sessionID: sessionId, worktreeID: origin.id)
        }
    }

    /// What a child delegated from another Mac never gets, by the name its MCP tool has. The machine
    /// and the workspace belong to the person at the delegating Mac. Both MCP tools and CLI commands
    /// reach the router as these commands, so this is the one table. The MCP server hides the same
    /// tools from discovery (`PEER_CHILD_REMOVED_TOOLS` in `AlasCLI/crates/alas/src/mcp.rs`).
    static func peerChildRemovedTool(_ command: AlasCLIRequest.Command) -> String? {
        switch command {
        case .sessionNew: "session_new"
        case .sessionAction(.report): "session_report"
        case .sessionAction(.wait): "session_wait"
        case .sessionAction(.interrupt): "session_interrupt"
        case .computer(let command): "computer_\(command.action.rawValue)"
        case .vmRun: "vm_run"
        case .vmStatus: "vm_status"
        case .device: "device_*"
        case .preview(let command): "preview_\(command.action.rawValue)"
        case .open, .openAt: "open"
        case .worktree(.new): "worktree_new"
        case .worktree(.delete): "worktree_delete"
        case .worktree(.switch): "worktree_switch"
        case .workspace(.list): "workspace_list"
        case .workspace(.show): "workspace_show"
        case .workspace(.switch): "workspace_switch"
        case .workspace(.focus): "workspace_focus"
        default: nil
        }
    }

    private static let vmUnsupportedCaller = AlasCLIResponse.error(
        "computer_unsupported_caller: VM tools are only available to ACP agent sessions."
    )

    /// The session that may use computer, VM and device tools: a worktree's ACP agent session.
    /// Side sessions never show the approval card, and checkout owners have no such tools in
    /// their MCP scope.
    private func computerUseCaller(_ sessionID: String?) -> String? {
        let callers = host.callers
        guard let sessionID, callers.acpOrigin(ofSession: sessionID) != nil,
              !callers.isReadOnlySideSession(sessionID),
              case .worktree? = callers.owner(ofSession: sessionID)
        else { return nil }
        return sessionID
    }

    private func notify(_ body: String, title: String?, level: AlasCLINotifyLevel, from source: NoticeSource, caller: HostCaller) -> AlasCLIResponse {
        do {
            try host.attention.notify(body, title: title, needsInput: level == .attention, from: source, caller: caller)
            return .ok
        } catch {
            return .error("Unknown worktree.")
        }
    }
}
