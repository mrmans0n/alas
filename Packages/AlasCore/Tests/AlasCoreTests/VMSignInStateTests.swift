import AlasModel
import Testing
@testable import AlasPlatform

@Suite struct VMSignInStateTests {
    static let gh = VMSignInStep(id: "gh", title: "GitHub CLI", check: "gh auth status")
    static let xcode = VMSignInStep(id: "xcode", title: "Apple Account in Xcode")

    @Test(arguments: [
        ([:], Set<String>(), VMSignInState.checking),
        (["gh": .passed], [], .waiting([VMSignInPending(step: xcode, checkTimedOut: false)])),
        (["gh": .timedOut], ["xcode"], .waiting([VMSignInPending(step: gh, checkTimedOut: true)])),
        (["gh": .failed], [], .waiting([VMSignInPending(step: gh, checkTimedOut: false),
                                        VMSignInPending(step: xcode, checkTimedOut: false)])),
        (["gh": .passed], ["xcode"], .ready),
    ] as [([String: VMSignInCheck], Set<String>, VMSignInState)])
    func aVMIsReadyOnceEveryStepIsDone(
        _ checks: [String: VMSignInCheck], _ confirmed: Set<String>, _ expected: VMSignInState
    ) {
        #expect(VMSignInState.evaluate(steps: [Self.gh, Self.xcode], checks: checks, confirmed: confirmed) == expected)
    }

    /// A step removed from the config no longer holds the VM back, even if it was never done.
    @Test func onlyDeclaredStepsCount() {
        #expect(VMSignInState.evaluate(steps: [], checks: ["gh": .failed], confirmed: []) == .ready)
    }
}
