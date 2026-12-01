import Foundation

/// A step a person completes in each worktree VM after its clean point: signing in to a CLI,
/// an Apple Account, an SSO provider. Declared per guest in `.alas/config.json` under `vmSignIn`.
public struct VMSignInStep: Equatable, Sendable {
    public var id: String
    public var title: String
    /// Run in the guest's shell; exit 0 means done. Nil: the person marks it done.
    public var check: String?
    public var instructions: String?

    public init(id: String, title: String, check: String? = nil, instructions: String? = nil) {
        self.id = id
        self.title = title
        self.check = check
        self.instructions = instructions
    }
}

public struct VMSignInSteps: Equatable, Sendable {
    public var macOS: [VMSignInStep]
    public var linux: [VMSignInStep]

    public init(macOS: [VMSignInStep] = [], linux: [VMSignInStep] = []) {
        self.macOS = macOS
        self.linux = linux
    }

    public var isEmpty: Bool { macOS.isEmpty && linux.isEmpty }
}
