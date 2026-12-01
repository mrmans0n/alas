import AlasCore
import CryptoKit
import Foundation

/// The runner every playbook run uses. Change these only on purpose, in their own commit:
/// `runnerTag` is part of every playbook's fingerprint, so a change re-provisions each
/// project's next VM and marks saved bases as out of date.
enum VMPlaybookPins {
    static let uvVersion = "0.13.10"
    static let python = "3.13"

    /// The `uv-<target>.tar.gz` asset of `uvVersion` a guest runs, with its published SHA-256.
    static func uvArchive(_ guest: VMGuestOS) -> (target: String, sha256: String) {
        switch guest {
        case .macOS: ("aarch64-apple-darwin", "e419bf07533bdbf48795fc793601c834dd79db57a8c49ce8e25cfe3a8639958d")
        case .linux: ("aarch64-unknown-linux-musl", "68174084fe40b6300361c5b2038066120dc62c92920c22a0f31f6fc74b066b57")
        }
    }

    /// `provision.sh` and the hash-locked `requirements.txt`.
    static let resources = Bundle.main.resourceURL?.appendingPathComponent("VMProvision", isDirectory: true)

    static let runnerTag: String = {
        let requirements = resources.flatMap { try? Data(contentsOf: $0.appendingPathComponent("requirements.txt")) }
        let digest = SHA256.hash(data: requirements ?? Data()).map { String(format: "%02x", $0) }.joined()
        return "uv=\(uvVersion);python=\(python);requirements=\(digest)"
    }()

    /// The guest directory under `~/.local/share/alas-provision/` this runner's Python lives in.
    static let runnerID = String(
        SHA256.hash(data: Data(runnerTag.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16))
}
