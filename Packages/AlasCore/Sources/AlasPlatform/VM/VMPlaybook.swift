import AlasModel
import Crypto
import Foundation

/// One guest's provisioning playbook as a run needs it: its entry file and every file it may
/// include, as paths relative to the playbook directory in UTF-8 byte order, and the
/// fingerprint clean points, templates and project bases record. See
/// docs/plans/2026-12-01-vm-playbook-provisioning-design.md.
public struct VMPlaybook: Codable, Equatable, Sendable {
    public var entry: String
    /// Every file a run stages, `entry` included.
    public var files: [String]
    public var fingerprint: String

    public init(entry: String, files: [String], fingerprint: String) {
        self.entry = entry
        self.files = files
        self.fingerprint = fingerprint
    }
}

/// What a project's `.alas/vm/` gives one guest.
public enum VMPlaybookSource: Equatable, Sendable {
    /// No entry for this guest: its VMs take their clean point without provisioning.
    case none
    /// The directory can't be used as it is. Provisioning is blocked with this reason.
    case invalid(String)
    case playbook(VMPlaybook)

    public var playbook: VMPlaybook? {
        if case .playbook(let playbook) = self { return playbook }
        return nil
    }
}

public enum VMPlaybookResolver {
    public static let relativeDirectory = ".alas/vm"

    public struct Limits: Sendable {
        public var files: Int
        public var bytes: Int

        public static let standard = Limits(files: 2_000, bytes: 16 * 1024 * 1024)

        public init(files: Int, bytes: Int) {
            self.files = files
            self.bytes = bytes
        }
    }

    /// `guest`'s per-user entry, which wins, and its committed one.
    public static func entryNames(_ guest: VMGuestOS) -> (local: String, shared: String) {
        ("\(guest.wireName).local.yml", "\(guest.wireName).yml")
    }

    /// Resolves `<checkout>/.alas/vm/` for `guest`. `runnerTag` names the runner pins, which
    /// are part of the fingerprint.
    public static func resolve(
        checkout: URL, guest: VMGuestOS, runnerTag: String, limits: Limits = .standard
    ) -> VMPlaybookSource {
        resolve(
            directory: checkout.appendingPathComponent(relativeDirectory, isDirectory: true),
            checkout: checkout, guest: guest, runnerTag: runnerTag, limits: limits)
    }

    /// Resolves a playbook directory: a checkout's `.alas/vm/`, or a project base draft's
    /// snapshot of one. With `checkout`, the directory must resolve inside it.
    public static func resolve(
        directory: URL, checkout: URL?, guest: VMGuestOS, runnerTag: String, limits: Limits = .standard
    ) -> VMPlaybookSource {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .none
        }
        if let checkout {
            let canonicalDirectory = directory.standardizedFileURL.resolvingSymlinksInPath()
            let canonicalCheckout = checkout.standardizedFileURL.resolvingSymlinksInPath()
            guard canonicalDirectory.path.hasPrefix(canonicalCheckout.path + "/") else {
                return .invalid("\(relativeDirectory)/ resolves outside the repository.")
            }
        }
        // Find the entry before walking: an oversized tree for the other guest mustn't block this one.
        // `attributesOfItem` doesn't follow symlinks, so a dangling entry link is found and rejected below.
        let names = entryNames(guest)
        let other = entryNames(guest == .macOS ? .linux : .macOS)
        func exists(_ name: String) -> Bool {
            (try? fm.attributesOfItem(atPath: directory.appendingPathComponent(name).path)) != nil
        }
        let entry: String
        if exists(names.local) {
            entry = names.local
        } else if exists(names.shared) {
            entry = names.shared
        } else {
            return .none
        }
        guard RepoConfigStore.confinedRegularFile(
            directory.appendingPathComponent(entry), under: directory, checkout: checkout) != nil
        else {
            return .invalid("\(relativeDirectory)/\(entry) isn't a regular file inside \(relativeDirectory)/.")
        }
        // Relative paths; symlinked directories are listed, not entered. Streamed so an
        // oversized tree is rejected without walking all of it.
        guard let enumerator = fm.enumerator(atPath: directory.path) else {
            return .invalid("\(relativeDirectory)/ couldn't be read.")
        }
        var listed: [String] = []
        while let path = enumerator.nextObject() as? String {
            guard listed.count < limits.files else {
                return .invalid("\(relativeDirectory)/ has more than \(limits.files) files and folders.")
            }
            listed.append(path)
        }
        var skipped: Set<String> = [other.local, other.shared]
        if entry == names.local { skipped.insert(names.shared) }

        var files: [(path: String, data: Data)] = []
        var total = 0
        for path in listed.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
            guard !skipped.contains(path), (path as NSString).lastPathComponent != ".DS_Store" else { continue }
            let url = directory.appendingPathComponent(path)
            guard let type = (try? fm.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType else {
                return .invalid("\(relativeDirectory)/\(path) couldn't be read.")
            }
            if type == .typeDirectory { continue }
            guard let resolved = RepoConfigStore.confinedRegularFile(url, under: directory, checkout: checkout) else {
                return .invalid("\(relativeDirectory)/\(path) isn't a regular file inside \(relativeDirectory)/.")
            }
            let size = ((try? fm.attributesOfItem(atPath: resolved.path))?[.size] as? Int) ?? 0
            total += size
            guard total <= limits.bytes else {
                return .invalid("\(relativeDirectory)/ is larger than \(limits.bytes / (1024 * 1024)) MiB.")
            }
            guard let data = try? Data(contentsOf: resolved) else {
                return .invalid("\(relativeDirectory)/\(path) couldn't be read.")
            }
            files.append((path, data))
        }
        return .playbook(VMPlaybook(
            entry: entry, files: files.map(\.path),
            fingerprint: fingerprint(guest: guest, runnerTag: runnerTag, entry: entry, files: files)))
    }

    static func fingerprint(
        guest: VMGuestOS, runnerTag: String, entry: String, files: [(path: String, data: Data)]
    ) -> String {
        var hasher = SHA256()
        func field(_ value: String) {
            hasher.update(data: Data(value.utf8))
            hasher.update(data: Data([0]))
        }
        field("alas-vm-playbook-v1")
        field(guest.wireName)
        field(runnerTag)
        field("entry")
        field(entry)
        for file in files {
            field(file.path)
            field(String(file.data.count))
            hasher.update(data: file.data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
