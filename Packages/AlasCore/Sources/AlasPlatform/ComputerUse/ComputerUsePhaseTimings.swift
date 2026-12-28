import Foundation

/// Accumulates how long each phase of a computer-use call took, so a call can report where
/// its time went. A phase entered more than once is summed.
public struct ComputerUsePhaseTimings: Sendable, Equatable {
    public enum Phase: String, CaseIterable, Sendable {
        case resolve, approvalWait = "approval_wait", beforeRead = "before_read", cursor,
             takeoverWait = "takeover_wait", refRecheck = "ref_recheck",
             credentialProbe = "credential_probe", deliver, settleWait = "settle_wait",
             afterRead = "after_read", retry, read, capture, encode
    }

    private var durations: [Phase: Duration] = [:]

    public init() {}

    public mutating func add(_ phase: Phase, _ duration: Duration) {
        durations[phase, default: .zero] += duration
    }

    /// Whole milliseconds per phase that was entered, plus "total".
    public func payload(total: Duration) -> [String: Int] {
        var result = ["total": Self.milliseconds(total)]
        for (phase, duration) in durations { result[phase.rawValue] = Self.milliseconds(duration) }
        return result
    }

    /// Rounds to the nearest whole millisecond.
    private static func milliseconds(_ duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        let attosecondsPerMillisecond: Int64 = 1_000_000_000_000_000
        let roundedFraction = (attoseconds + attosecondsPerMillisecond / 2).quotientAndRemainder(dividingBy: attosecondsPerMillisecond).quotient
        return Int(seconds * 1000 + roundedFraction)
    }
}
