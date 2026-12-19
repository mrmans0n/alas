import Foundation
import AlasCode
import AlasPlatform
import AlasIntegrations

/// What a paired Mac asks of a session's shepherd (`host.shepherds.v1`).
public enum HostShepherdAction: String, Codable, Sendable {
    /// Ship with agent: asks the session to open its pull request, or ship
    /// its gg stack, which the shepherd then watches.
    case ship
    /// Puts an escalated or paused shepherd back to watching.
    case resume
    /// Stops shepherding; the pull requests are left alone.
    case stop
    /// A pull request shepherd's switches (`host.shepherds.toggles.v1`).
    case enableAutoFix, disableAutoFix, enableAutoMerge, disableAutoMerge

    /// What a Mac offers for a session whose host pill is `shepherd`: Ship
    /// without one, Resume while it is escalated or paused, Stop until it finished.
    public static func offered(for shepherd: HostSessionShepherd?) -> [HostShepherdAction] {
        guard let shepherd else { return [.ship] }
        switch shepherd.badgeState {
        case .merged, .closed, nil: return []
        default: return shepherd.resumable == true ? [.resume, .stop] : [.stop]
        }
    }
}

extension SessionsAPI {
    /// `requestNumber` names one of the session's pull request ships, which
    /// the switches, Resume and Stop then act on; Ship ignores it.
    public func shepherd(
        _ sessionID: String, action: HostShepherdAction, requestNumber: Int? = nil, caller: HostCaller
    ) async throws {
        caller.log("sessions.shepherd", sessionID)
        if let requestNumber, action != .ship {
            guard let request = core.reviewShepherd.records(forSession: sessionID)
                .first(where: { $0.id.requestNumber == requestNumber && !$0.phase.isTerminal }) else {
                throw HostError.failed(message: "This session isn't shepherding that pull request.")
            }
            Self.apply(action, to: request, in: core.reviewShepherd)
            return
        }
        let stack = core.stackShepherd.record(forSession: sessionID).flatMap { $0.isFinished ? nil : $0 }
        let request = core.reviewShepherd.record(forSession: sessionID)
        switch action {
        case .enableAutoFix, .disableAutoFix, .enableAutoMerge, .disableAutoMerge:
            guard let request, !request.phase.isTerminal else {
                throw HostError.failed(message: "This session isn't shepherding a pull request.")
            }
            Self.apply(action, to: request, in: core.reviewShepherd)
        case .stop, .resume:
            guard stack != nil || request != nil else {
                throw HostError.failed(message: "This session isn't shepherding anything.")
            }
            if let stack { action == .stop ? core.stackShepherd.stopShepherding(stack.id) : core.stackShepherd.resume(stack.id) }
            if let request { Self.apply(action, to: request, in: core.reviewShepherd) }
        case .ship:
            guard stack == nil else {
                throw HostError.failed(message: "This session already shepherds a pull request.")
            }
            guard let manager = core.sessionManagers.values.first(where: { $0.liveSession(for: sessionID) != nil }),
                  let worktreeID = manager.liveSession(for: sessionID)?.worktreeId else {
                throw SessionRefusal.notFound
            }
            // As the Mac's Ship: a session may ship several branches, so only
            // a request of its own on the checked-out branch stops it.
            let branch = core.projectAndWorktree(withWorktreeId: worktreeID)?.worktree.branch ?? ""
            guard core.reviewShepherd.record(forSession: sessionID, worktreeID: worktreeID, branch: branch) == nil else {
                throw HostError.failed(message: "This session already shepherds a pull request.")
            }
            // Adopting rebinds the shepherd, which only the session's driver may do.
            guard manager.isWriter(for: sessionID) else { throw SessionRefusal.notWriter }
            guard let context = core.reviewShepherd.effects?.worktreeContext(worktreeID), context.isEligible else {
                throw HostError.failed(message: "The shepherd works on git worktrees only.")
            }
            if let stackName = core.stackShepherd.effects?.worktreeContext(worktreeID)?.stackName {
                let remotes = (try? await GitService().remotes(worktreePath: context.path)) ?? []
                guard let kind = CodeHostRemoteDetector.detect(from: remotes)?.kind else {
                    throw HostError.failed(message: "This worktree has no GitHub or GitLab remote.")
                }
                // As the app's Ship does, so an earlier partial choice never carries over.
                core.stackShepherd.setPendingShipPlan(
                    .wholeStack, sessionID: sessionID, id: StackShepherdRecordID(worktreeID: worktreeID, stackName: stackName)
                )
                // Answers once the session took the prompt, not when its turn ends.
                _ = try await submit(
                    sessionID, prompt: StackShepherdPromptBuilder.shipPrompt(kind: kind, plan: .wholeStack),
                    delegatedSource: .shipStack(stackName: stackName, kind: kind, messageID: UUID()), caller: caller
                )
                return
            }
            // As the app's Ship: the branch's open request is adopted, and
            // only a branch without one asks the agent to open it.
            let other = core.reviewShepherd.records.values
                .filter {
                    $0.id.worktreeID == worktreeID && $0.sessionID != sessionID && !$0.phase.isTerminal
                        && core.reviewShepherd.isRequest($0, onCheckedOut: branch)
                }
                .max { $0.updatedAt < $1.updatedAt }
            let snapshot = if let other {
                await core.reviewShepherd.statusSnapshot(for: other.id)
            } else {
                await core.reviewShepherd.fetchSnapshot(worktreePath: context.path, baseBranch: context.baseBranch)
            }
            let isBusy = await core.shepherdSessionState(sessionID: sessionID, in: manager) == .busy
            switch ShepherdShipAction.resolve(
                record: nil, otherRecord: other, request: snapshot?.reviewRequest, snapshot: snapshot, isBusy: isBusy
            ) {
            case .adopt(let request):
                let rules = try await core.headlessShepherdRules(worktreeID: worktreeID)
                _ = await core.bindPRShepherd(sessionID: sessionID, worktreeID: worktreeID, request: request, contextRules: rules)
            case .create(let kind):
                _ = try await submit(
                    sessionID, prompt: ShepherdPromptBuilder.createPrompt(kind: kind),
                    delegatedSource: .shipCreate(kind: kind, branch: branch, messageID: UUID()), caller: caller
                )
            case .shepherding(let number):
                throw HostError.failed(message: "This session already shepherds \(number).")
            case .unavailable(let reason):
                throw HostError.failed(message: reason)
            }
        }
    }

    /// A switch, Resume or Stop on one pull request shepherd.
    private static func apply(_ action: HostShepherdAction, to request: ShepherdRecord, in review: ReviewShepherd) {
        switch action {
        case .enableAutoFix, .disableAutoFix: review.setAutoFix(action == .enableAutoFix, for: request.id)
        case .enableAutoMerge, .disableAutoMerge: review.setAutoMerge(action == .enableAutoMerge, for: request.id)
        case .stop: review.stopShepherding(request.id)
        case .resume: review.resume(request.id)
        case .ship: break
        }
    }
}
