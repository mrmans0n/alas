import Foundation
import AlasModel

/// How a reviewer turn ended. `reason` reads after "Review didn't finish: ".
public enum CodeReviewTurnOutcome: Equatable, Sendable {
    case finished(sessionID: String, finalText: String)
    case failed(sessionID: String?, reason: String)

    public var sessionID: String? {
        switch self {
        case let .finished(sessionID, _): sessionID
        case let .failed(sessionID, _): sessionID
        }
    }
}

/// Whose throwaway checkout a reviewer runs in.
public enum ReviewCheckoutKey: Hashable, Sendable {
    case ship(ShipReviewID)
    case tab(ReviewSessionID)
}
