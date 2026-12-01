import Crypto
import Foundation

/// When a running worktree VM should pause to free its memory.
public enum VMIdlePolicy {
    /// Seconds without activity before a macOS VM pauses.
    public static let idleAfter: TimeInterval = 900

    /// Idle time counts from the latest of the last agent call, the last user input, and when the
    /// VM started running, so a VM that booted and was never used still pauses. Linux guests never
    /// save state, so they never idle-pause.
    public static func shouldPause(
        guest: VMGuestOS, lastAgentCall: Date?, agentCallInFlight: Bool, lastUserInput: Date?,
        takenOver: Bool, starting: Bool, inSetupFlow: Bool, runningSince: Date, now: Date
    ) -> Bool {
        guard guest == .macOS, !agentCallInFlight, !takenOver, !starting, !inSetupFlow else { return false }
        let lastActivity = [lastAgentCall, lastUserInput, runningSince].compactMap { $0 }.max() ?? runningSince
        return now.timeIntervalSince(lastActivity) >= idleAfter
    }
}

/// Whether a saved machine state may be restored.
public enum VMSavedState {
    /// `state.json`, written beside `state.vzvmsave` once the state is saved: the disk it belongs
    /// to. It lives in the VM's bundle, not the registry, which older builds rewrite without it.
    public struct Info: Codable, Equatable, Sendable {
        /// `disk.img`'s modification time when the state was saved.
        public var diskStamp: Date

        public init(diskStamp: Date) {
            self.diskStamp = diskStamp
        }
    }

    /// A state file is valid only for the disk it was saved with: any later change to `disk.img`
    /// (for example a cold boot by an older build) makes it stale.
    public static func isValid(pausedDiskStamp: Date?, currentDiskModified: Date) -> Bool {
        guard let pausedDiskStamp else { return false }
        return currentDiskModified <= pausedDiskStamp
    }
}

/// Bundles under `vms/worktrees/` that no live worktree owns.
public enum VMOrphans {
    /// A bundle is an orphan when no record names it, or the record's worktree is gone. A bundle
    /// whose record's worktree exists is never listed. `bundleName` maps a worktree id and guest
    /// to its bundle directory name.
    public static func find(
        bundleNames: [String], records: [WorktreeVMRecord], worktreeExists: (String) -> Bool,
        bundleName: (String, VMGuestOS) -> String
    ) -> [String] {
        var live = Set<String>()
        for record in records {
            let (worktree, guest) = VMIdentity.parse(recordID: record.id)
            if worktreeExists(worktree) { live.insert(bundleName(worktree, guest)) }
        }
        return bundleNames.filter { !live.contains($0) }
    }
}

/// A snapshot of a freshly set-up VM that it can be reset to.
public struct VMCleanPoint: Codable, Equatable, Sendable {
    public var createdAt: Date
    /// The fingerprint of the playbook the point was taken after; nil without one. Points
    /// written before playbooks carry a script hash instead, which isn't read.
    public var playbookFingerprint: String?

    public init(createdAt: Date, playbookFingerprint: String? = nil) {
        self.createdAt = createdAt
        self.playbookFingerprint = playbookFingerprint
    }
}

/// A project's VM template: a worktree VM's disk right after the project's playbook for its
/// guest succeeded, which later VMs of the project clone instead of the golden, skipping the playbook.
/// Each project has one slot per guest.
public struct VMTemplate: Codable, Equatable, Sendable {
    public var projectID: String
    public var guest: VMGuestOS
    /// The golden bundle's directory name.
    public var goldenBuild: String
    /// When the golden's `.sealed` marker was written: a re-customized golden keeps its build.
    public var goldenSealedAt: Date
    public var playbookFingerprint: String
    public var createdAt: Date

    public init(
        projectID: String, guest: VMGuestOS, goldenBuild: String, goldenSealedAt: Date,
        playbookFingerprint: String, createdAt: Date
    ) {
        self.projectID = projectID
        self.guest = guest
        self.goldenBuild = goldenBuild
        self.goldenSealedAt = goldenSealedAt
        self.playbookFingerprint = playbookFingerprint
        self.createdAt = createdAt
    }

    /// Directory name of the project's template slot for `guest`. Project ids may contain "/".
    public static func slotName(projectID: String, guest: VMGuestOS) -> String {
        SHA256.hash(data: Data("\(projectID)\n\(guest.rawValue)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// True when a VM of this golden and playbook may be cloned from this template.
    public func matches(goldenBuild: String, goldenSealedAt: Date, playbookFingerprint: String?) -> Bool {
        goldenBuild == self.goldenBuild && Self.sameSecond(goldenSealedAt, self.goldenSealedAt)
            && playbookFingerprint == self.playbookFingerprint
    }

    /// True when nothing can match it again: its project is gone, or its guest's current golden
    /// (nil when none is installed) differs in build or seal stamp.
    public func isStale(liveProjectIDs: Set<String>, currentGolden: (build: String, sealedAt: Date)?) -> Bool {
        guard liveProjectIDs.contains(projectID), let currentGolden else { return true }
        return currentGolden.build != goldenBuild || !Self.sameSecond(currentGolden.sealedAt, goldenSealedAt)
    }

    /// File-system stamps and their JSON round trip differ below a second.
    private static func sameSecond(_ a: Date, _ b: Date) -> Bool {
        abs(a.timeIntervalSince(b)) < 1
    }
}
