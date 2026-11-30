import Foundation

/// Where a published Version's card goes: a path keeps one card per turn, so
/// a republish before the next user message updates that card in place.
public enum ACPArtifactCardPlacement: Equatable, Sendable {
    case append
    case replace(index: Int, id: UUID)

    /// Replace the card this path already has after the latest user message, else append.
    public static func of(path: String, in messages: [ACPMessage]) -> ACPArtifactCardPlacement {
        for index in messages.indices.reversed() {
            switch messages[index] {
            case .user:
                return .append
            case .artifact(let existing) where existing.path == path:
                return .replace(index: index, id: existing.id)
            default:
                continue
            }
        }
        return .append
    }
}
