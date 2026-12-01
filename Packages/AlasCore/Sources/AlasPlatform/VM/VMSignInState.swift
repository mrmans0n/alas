import AlasModel

public enum VMSignInCheck: Equatable, Sendable { case passed, failed, timedOut }

public struct VMSignInPending: Equatable, Sendable {
    public var step: VMSignInStep
    public var checkTimedOut: Bool

    public init(step: VMSignInStep, checkTimedOut: Bool) {
        self.step = step
        self.checkTimedOut = checkTimedOut
    }
}

/// Whether a worktree VM's person-only steps are done. Evaluated from the steps the config
/// declares now, so removing a step releases the VM.
public enum VMSignInState: Equatable, Sendable {
    case ready
    /// A step's check hasn't answered yet.
    case checking
    /// Steps still to do, in declared order.
    case waiting([VMSignInPending])

    public static func evaluate(
        steps: [VMSignInStep], checks: [String: VMSignInCheck], confirmed: Set<String>
    ) -> VMSignInState {
        var pending: [VMSignInPending] = []
        for step in steps {
            guard step.check != nil else {
                if !confirmed.contains(step.id) { pending.append(VMSignInPending(step: step, checkTimedOut: false)) }
                continue
            }
            switch checks[step.id] {
            case nil: return .checking
            case .passed: continue
            case .failed: pending.append(VMSignInPending(step: step, checkTimedOut: false))
            case .timedOut: pending.append(VMSignInPending(step: step, checkTimedOut: true))
            }
        }
        return pending.isEmpty ? .ready : .waiting(pending)
    }
}

extension VMSignInSteps {
    public func steps(for guest: VMGuestOS) -> [VMSignInStep] {
        guest == .macOS ? macOS : linux
    }
}
