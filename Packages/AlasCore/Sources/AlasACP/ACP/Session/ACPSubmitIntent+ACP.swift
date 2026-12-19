import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasCode

public enum ACPSubmitIntent: Equatable, Sendable { case auto, steer, schedule(Date) }

extension ACPSubmitIntent {
    /// When a `.schedule` prompt sends; nil for the others.
    public var scheduledAt: Date? {
        if case .schedule(let date) = self { date } else { nil }
    }
}
