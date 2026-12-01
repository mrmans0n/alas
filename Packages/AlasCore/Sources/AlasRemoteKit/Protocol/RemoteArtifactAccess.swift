import Foundation

/// Limits on serving an artifact Version to a remote client.
public enum RemoteArtifactAccess {
    /// The largest Version a host sends; above it the host answers `tooLarge`
    /// with the size, and clients say to open the artifact on the Mac.
    public static let maxBytes = 4 * 1024 * 1024
}

/// Why a host did not send an artifact Version.
public enum RemoteArtifactUnavailableReason: String, Codable, Equatable, Sendable {
    /// No such session, owner, artifact or kept Version.
    case notFound
    /// Over `RemoteArtifactAccess.maxBytes`.
    case tooLarge
    /// The host has it but could not read it.
    case unreadable

    /// A reason this build does not know reads back as `.unreadable`.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = RemoteArtifactUnavailableReason(rawValue: raw) ?? .unreadable
    }
}
