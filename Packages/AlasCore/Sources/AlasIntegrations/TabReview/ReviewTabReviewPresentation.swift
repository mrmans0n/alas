import Foundation

/// What a review tab says about its agent review.
public enum ReviewTabReviewPresentation {
    /// The status line under the tab header: running, or stopped with Retry; nil otherwise.
    public static func line(_ record: ReviewTabReviewRecord?, reviewerName: String, fileCount: Int?) -> ShipReviewLine? {
        switch record?.phase {
        case .reviewing:
            let what = fileCount.map { " \($0) \($0 == 1 ? "file" : "files")" } ?? ""
            // "Open session" only once there is a session to open.
            let actions: [ShipReviewLineAction] = record?.reviewerSessionID == nil ? [.stop] : [.openSession, .stop]
            return ShipReviewLine(tone: .running, text: "\(reviewerName) is reviewing\(what)…", actions: actions)
        case let .stopped(stop):
            return ShipReviewLine(tone: .stopped, text: stopMessage(stop), actions: [.retry])
        case .idle, nil:
            return nil
        }
    }

    public static func stopMessage(_ stop: ReviewTabReviewStop) -> String {
        switch stop {
        case .interrupted: "Alas quit during the review"
        case let .failed(reason): "Review didn't finish: \(reason)"
        case let .instructionsUnreadable(reason): "Couldn't read \(reason)"
        }
    }

    /// The verdict banner's meta line before its time. A revision is
    /// "<head>@<base>" for a range, so the same short head with a different
    /// revision means the base moved.
    public static func metaPrefix(round: ReviewTabReviewRound, currentRevision: String?) -> String {
        let reviewed = "reviewed \(round.revision.prefix(7))"
        guard let currentRevision, currentRevision != round.revision else {
            return "\(reviewed) · round \(round.number)"
        }
        let now = currentRevision.prefix(7) == round.revision.prefix(7) ? "base moved" : "now \(currentRevision.prefix(7))"
        return "\(reviewed) · \(now) · round \(round.number)"
    }

    /// The latest round reviewed something other than what the tab shows now.
    public static func isStale(_ record: ReviewTabReviewRecord?, currentRevision: String?) -> Bool {
        guard let currentRevision, let round = record?.rounds.last else { return false }
        return round.revision != currentRevision
    }
}
