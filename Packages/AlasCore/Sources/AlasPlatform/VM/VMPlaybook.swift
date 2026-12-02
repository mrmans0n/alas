import AlasModel
import Crypto
import Foundation

/// A privacy permission `macos.grants` can give an app: the ones the guest keeps in its system
/// TCC database, which Alas edits while the guest is shut down. The raw value is the name the
/// file uses.
public enum VMAppPermission: String, Codable, CaseIterable, Sendable {
    case accessibility
    case screenRecording = "screen-recording"
    case fullDiskAccess = "full-disk-access"
    case inputMonitoring = "input-monitoring"

    /// What a line with only a bundle id grants: enough for computer use.
    public static let standard: [VMAppPermission] = [.accessibility, .screenRecording]

    var tccService: String {
        switch self {
        case .accessibility: "kTCCServiceAccessibility"
        case .screenRecording: "kTCCServiceScreenCapture"
        case .fullDiskAccess: "kTCCServiceSystemPolicyAllFiles"
        case .inputMonitoring: "kTCCServiceListenEvent"
        }
    }
}

/// One app's line in `macos.grants`.
public struct VMAppGrant: Codable, Equatable, Sendable {
    public var bundleID: String
    public var permissions: [VMAppPermission]

    public init(bundleID: String, permissions: [VMAppPermission] = VMAppPermission.standard) {
        self.bundleID = bundleID
        self.permissions = permissions
    }
}

/// One guest's provisioning playbook as a run needs it: its entry file and every file it may
/// include, as paths relative to the playbook directory in UTF-8 byte order, and the
/// fingerprint clean points, templates and project bases record. See
/// docs/plans/2026-12-01-vm-playbook-provisioning-design.md.
public struct VMPlaybook: Codable, Equatable, Sendable {
    public var entry: String
    /// Every file a run stages, `entry` included.
    public var files: [String]
    public var fingerprint: String
    /// macOS only: the apps `macos.grants` gives privacy permissions when the VM's clean point
    /// is taken. Nil in records written before grants existed.
    public var grants: [VMAppGrant]?

    public init(entry: String, files: [String], fingerprint: String, grants: [VMAppGrant]? = nil) {
        self.entry = entry
        self.files = files
        self.fingerprint = fingerprint
        self.grants = grants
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

    /// Apps that get privacy permissions in a macOS guest, one per line: a bundle id, then
    /// optionally the permissions (`VMAppPermission`) in place of the standard two. `#` starts
    /// a comment. A file like any other in the directory, so it is part of both guests'
    /// fingerprints.
    public static let grantsFileName = "macos.grants"

    /// The apps `macos.grants` lists, or nil when a line names no bundle id or an unknown
    /// permission: a typo must block provisioning rather than publish a base without the grant.
    /// Lines for the same app add up.
    static func parseGrants(_ data: Data) -> [VMAppGrant]? {
        var grants: [VMAppGrant] = []
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let words = line.prefix { $0 != "#" }.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let id = words.first else { continue }
            guard id.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9.-]*/) != nil else { return nil }
            var permissions: [VMAppPermission] = []
            for word in words.dropFirst() {
                guard let permission = VMAppPermission(rawValue: word) else { return nil }
                permissions.append(permission)
            }
            if permissions.isEmpty { permissions = VMAppPermission.standard }
            let index = grants.firstIndex { $0.bundleID == id } ?? grants.endIndex
            if index == grants.endIndex { grants.append(VMAppGrant(bundleID: id, permissions: [])) }
            for permission in permissions where !grants[index].permissions.contains(permission) {
                grants[index].permissions.append(permission)
            }
        }
        return grants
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
        var grants: [VMAppGrant]?
        if guest == .macOS, let file = files.first(where: { $0.path == grantsFileName }) {
            guard let parsed = parseGrants(file.data) else {
                let names = VMAppPermission.allCases.map(\.rawValue).joined(separator: ", ")
                return .invalid(
                    "\(relativeDirectory)/\(grantsFileName) must list one bundle id per line, optionally followed by permissions (\(names)).")
            }
            grants = parsed
        }
        return .playbook(VMPlaybook(
            entry: entry, files: files.map(\.path),
            fingerprint: fingerprint(guest: guest, runnerTag: runnerTag, entry: entry, files: files),
            grants: grants))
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
