import Foundation
import AlasModel

/// Why a tab review stopped. Every stop offers Retry. An `Error` so a
/// round's preparation can return it as its failure.
public enum ReviewTabReviewStop: Codable, Equatable, Sendable, Error {
    /// Alas quit while the reviewer ran.
    case interrupted
    /// Reads after "Review didn't finish: ".
    case failed(String)
    /// Reads after "Couldn't read ".
    case instructionsUnreadable(String)
}

public enum ReviewTabReviewPhase: Codable, Equatable, Sendable {
    case idle
    case reviewing(startedAt: Date)
    case stopped(ReviewTabReviewStop)

    public var isReviewing: Bool {
        if case .reviewing = self { return true }
        return false
    }
}

/// One finished reviewer pass.
public struct ReviewTabReviewRound: Codable, Equatable, Sendable {
    public var number: Int
    /// The `CodeReviewSubject.revision` the reviewer read.
    public var revision: String
    public var verdict: ReviewVerdict
    /// "Codex · gpt-5.2"
    public var reviewerLabel: String
    public var reviewedAt: Date

    public init(number: Int, revision: String, verdict: ReviewVerdict, reviewerLabel: String, reviewedAt: Date) {
        self.number = number
        self.revision = revision
        self.verdict = verdict
        self.reviewerLabel = reviewerLabel
        self.reviewedAt = reviewedAt
    }
}

/// The agent review of one review session.
public struct ReviewTabReviewRecord: Codable, Equatable, Sendable {
    public static let roundHistoryLimit = 30

    public let sessionID: ReviewSessionID
    public let worktreeID: String
    /// The tab's override; nil resolves through the project and Settings.
    public var reviewer: ReviewerChoice?
    /// What `.sameAsSession` resolves to here, from the latest run's start.
    public var fallbackAgentID: String
    public var phase: ReviewTabReviewPhase
    /// Newest last, capped at `roundHistoryLimit`.
    public var rounds: [ReviewTabReviewRound]
    /// The running round's reviewer session, for "Open session"; ended with the round.
    public var reviewerSessionID: String?
    public let createdAt: Date
    public var updatedAt: Date

    public init(sessionID: ReviewSessionID, worktreeID: String, now: Date) {
        self.sessionID = sessionID
        self.worktreeID = worktreeID
        self.reviewer = nil
        self.fallbackAgentID = ""
        self.phase = .idle
        self.rounds = []
        self.reviewerSessionID = nil
        self.createdAt = now
        self.updatedAt = now
    }
}

/// The tab reviews on disk, at `Paths.tabReviewsFile`. Decoded per record,
/// like `ShipReviewsFile`: one record a newer build wrote must not read as
/// "no records" and then be persisted over the ones that still decode.
public struct ReviewTabReviewsFile: Codable, Equatable, Sendable {
    public var version: Int = 1
    public var records: [ReviewTabReviewRecord] = []

    public enum CodingKeys: String, CodingKey, Sendable {
        case version, records
    }

    public init(records: [ReviewTabReviewRecord] = []) {
        self.records = records
    }

    private struct LenientRecord: Decodable {
        let record: ReviewTabReviewRecord?

        init(from decoder: Decoder) throws {
            record = try? ReviewTabReviewRecord(from: decoder)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? c.decode(Int.self, forKey: .version)) ?? 1
        records = ((try? c.decode([LenientRecord].self, forKey: .records)) ?? []).compactMap(\.record)
    }
}
