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
    /// without one, Resume while it is escalated or paused, Stop until it
    /// finished. Ship is offered as well while the pill's request is not the
    /// checked-out branch's, which the session can still ship.
    public static func offered(for shepherd: HostSessionShepherd?) -> [HostShepherdAction] {
        guard let shepherd else { return [.ship] }
        let ship: [HostShepherdAction] = shepherd.isCheckedOut == false ? [.ship] : []
        switch shepherd.badgeState {
        case .merged, .closed, nil: return ship
        default: return ship + (shepherd.resumable == true ? [.resume, .stop] : [.stop])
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
        let owner = core.sessionManagers.values.first { $0.liveSession(for: sessionID) != nil }?.owner
        // The request the session's pill describes, which the switches, Stop and Resume act on.
        let request = core.reviewShepherd
            .leadRecord(forSession: sessionID, checkedOut: owner.flatMap { core.checkedOutBranch(of: $0) })?.record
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
            // A session ships one request per branch, so Ship is about the
            // checked-out one, which the session can't ship twice. The
            // worktree list may not have caught up with a branch the agent
            // switched to, so git has the last word.
            let listed = core.projectAndWorktree(withWorktreeId: worktreeID)?.worktree
            let read = if let path = listed?.path { try? await GitService().currentBranch(worktreePath: path) } else { nil as String? }
            let checkedOut = read.flatMap { $0.isEmpty ? nil : $0 } ?? listed?.branch ?? ""
            let current = core.reviewShepherd.liveRecord(forWorktree: worktreeID, checkedOut: checkedOut)
            if let current, current.sessionID == sessionID {
                let number = "\(current.id.providerKind.reviewRequestNumberPrefix)\(current.id.requestNumber)"
                throw HostError.failed(message: "This session already shepherds \(number).")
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
            let other = current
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
                let branch = checkedOut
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
