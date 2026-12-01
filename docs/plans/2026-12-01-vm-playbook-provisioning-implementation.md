# Worktree VM playbook provisioning: implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the shared guest setup script with one Ansible playbook per guest OS, run inside the VM through a pinned uv and ansible-core, then add sign-in steps that run after the clean point.

**Architecture:** AlasCore resolves `.alas/vm/` into a per-guest `VMPlaybook` (files plus fingerprint) and parses run logs. The app stages a run into the VM's transfer share, starts an Alas-owned POSIX `sh` launcher detached through the guest helper, and follows `log` and `exit` from the host. The existing first-boot, template, and project-base flows carry a playbook and its fingerprint where they carried a script and its hash. Phase 2 adds `vmSignIn` to `.alas/config.json`, a pure readiness reducer, and checks run through the helper after each start.

**Tech Stack:** Swift 5.9+ / SwiftUI, Swift Testing, AlasCore SwiftPM package, Virtualization.framework guests, POSIX `sh`, uv 0.13.10, Python 3.13, ansible-core 2.22.1.

**Spec:** `docs/plans/2026-12-01-vm-playbook-provisioning-design.md`

## Global Constraints

- Prerequisite: `nacho/linux-base` (2cd250cdd, per-guest project bases) is merged. Rebase onto it before Task 1. Every file path and line reference below is against that branch.
- Playbooks live in `.alas/vm/`: entries `macos.yml`, `linux.yml`; per-user `macos.local.yml`, `linux.local.yml` replace the committed entry for that guest.
- Source limits: 2,000 files and 16 MiB per guest. An escaping symlink, a non-regular file, or an exceeded limit makes the source invalid and blocks provisioning. It never falls back to "no playbook".
- Fingerprint: SHA-256 over `alas-vm-playbook-v1`, the guest wire name, the runner tag, `entry` plus entry name, then each file's path, byte length, and bytes in UTF-8 byte order of the paths.
- Pins: uv `0.13.10`; `uv-aarch64-apple-darwin.tar.gz` SHA-256 `e419bf07533bdbf48795fc793601c834dd79db57a8c49ce8e25cfe3a8639958d`; `uv-aarch64-unknown-linux-musl.tar.gz` SHA-256 `68174084fe40b6300361c5b2038066120dc62c92920c22a0f31f6fc74b066b57`; Python `3.13`; ansible-core `2.22.1` (requires Python ≥ 3.13).
- Host uv cache: `~/Library/Caches/Alas/VMProvision/uv-<version>/<target>/uv`.
- Staging: `<transfer>/.alas-provision/<run-id>/`. Guest transfer paths: `/Volumes/My Shared Files/transfer` (macOS), `/mnt/alas/transfer` (Linux).
- Guest runner state: `$HOME/.local/share/alas-provision/<runner id>/`.
- A run is capped at two hours. "Stop", takeover and VM stop are `interrupted`, not failures.
- Sign-in steps never run in a project base draft and never enter a clean point, template or base.
- Process-group facts that the launcher relies on, verified in code: both helpers put each run in its own process group and signal that group only on timeout or cancel (`VMGuestShellRunner.run` cancels its deadline task after the leader exits; `runner.rs` signals only outside `Phase::Running`). A `nohup … &` child with its output redirected therefore outlives a start command that returns normally. No `setsid` is needed.
- Tests: Swift Testing only. Follow AGENTS.md "Testing policy". `.timeLimit` only `.minutes(5)` on AlasCore tests, and only to catch hangs. No fixed `Task.sleep` synchronization.
- Commits: Conventional Commits, no agent attribution.
- UI copy: English, sentence case, no em dashes.

## Review Focus

1. **The macOS transfer path has spaces** (`/Volumes/My Shared Files/transfer`). The start and stop commands must quote it so the launcher runs. Pinned in Task 4: `aRunStagesThePlaybookStartsTheLauncherAndEndsWithItsExitFile` asserts the exact quoted command.
2. **Playbook paths with spaces** (`roles/My Role/tasks/main.yml`) must be fingerprinted and staged under the same relative path. Pinned in Task 1 (fixture role directory has a space) and Task 4 (staged file exists).
3. **A local override next to the committed entry.** Only the override is the entry, and the committed file of that guest is neither hashed nor staged. Pinned in Task 1: `aLocalOverrideReplacesTheCommittedEntry`.
4. **The launcher must outlive the helper's start command and stop must end everything it started.** Pinned in Task 4 by two launcher tests that spawn through the real `VMGuestShellRunner`, which uses the helper's process-group semantics.
5. **Records written before this change** (clean points and templates with `setupScriptHash`, drafts with `script`) must load without crashing and never match a playbook. Pinned in Task 5: `recordsFromBeforePlaybooksCarryNoFingerprint` and `aDraftPreparedWithAScriptIsObsolete`.

## File structure

AlasCore (no app imports):

- Create `Packages/AlasCore/Sources/AlasPlatform/VM/VMPlaybook.swift`: `VMPlaybook`, `VMPlaybookSource`, `VMPlaybookResolver` (resolution, limits, fingerprint).
- Create `Packages/AlasCore/Sources/AlasPlatform/VM/VMPlaybookLog.swift`: current-step and failure-summary parsing.
- Modify `Packages/AlasCore/Sources/AlasPlatform/VM/VMLifecycle.swift`: fingerprint fields replace script hashes.
- Create `Packages/AlasCore/Sources/AlasModel/Persistence/VMSignInStep.swift` (phase 2).
- Create `Packages/AlasCore/Sources/AlasPlatform/VM/VMSignInState.swift` (phase 2).
- Modify `Packages/AlasCore/Sources/AlasModel/Persistence/RepoConfig.swift`, `RepoConfigStore.swift`, `ProjectConfig.swift`, `Packages/AlasCore/Sources/AlasIntegrations/Projects/ProjectsManager.swift`.
- Modify `Packages/AlasCore/Sources/AlasAgentKit/Harness/NotificationService.swift` (phase 2).

App:

- Create `Alas/Resources/VMProvision/provision.sh`, `Alas/Resources/VMProvision/requirements.txt`.
- Create `Alas/Sources/VM/VMPlaybookPins.swift`, `Alas/Sources/VM/VMUVCache.swift`, `Alas/Sources/VM/VMPlaybookRunner.swift`.
- Create `Alas/Sources/App/AppState+VMSignIn.swift` (phase 2).
- Modify `Alas/Sources/VM/VMFirstBootSetup.swift`, `WorktreeVMManager.swift`, `ProjectVMBaseStore.swift`, `ProjectVMBaseWindow.swift`, `VMTabScreen.swift`, `VirtualMachineTabView.swift`, `VMComputerUseRoute.swift`, `Alas/Sources/App/AppState.swift`, `AppState+VMLifecycle.swift`, `AppState+ComputerUse.swift`, `DesignCaptureVM.swift`, `Alas/Sources/Dialogs/NewProjectDialog.swift`, `project.yml`, `Alas.xcodeproj`.

Tests:

- Create `Packages/AlasCore/Tests/AlasCoreTests/VMPlaybookTests.swift`, `VMSignInStateTests.swift`.
- Create `AlasTests/VMUVCacheTests.swift`, `AlasTests/VMPlaybookRunnerTests.swift`.
- Modify `Packages/AlasCore/Tests/AlasCoreTests/VMLifecycleTests.swift`, `AlasTests/WorktreeVMManagerTests.swift`, `AlasTests/ProjectVMBaseStoreTests.swift`, `AlasTests/VMTabScreenTests.swift`, `AlasTests/VMComputerUseRouteTests.swift`, `AlasTests/ProjectsManagerTests.swift`, `AlasTests/Persistence/RepoConfigTests.swift`.

Docs: `README.md` (Worktree VMs), `CHANGELOG.md`, `docs/manual-test.md`.

---

## Phase 1: playbook provisioning

### Task 1: Resolve a guest's playbook and fingerprint it

**Files:**
- Create: `Packages/AlasCore/Sources/AlasPlatform/VM/VMPlaybook.swift`
- Test: `Packages/AlasCore/Tests/AlasCoreTests/VMPlaybookTests.swift`

**Interfaces:**
- Consumes: `VMGuestOS.wireName` (`WorktreeVMRecord.swift`), `RepoConfigStore.confinedRegularFile(_:under:checkout:)`.
- Produces:
  - `public struct VMPlaybook: Codable, Equatable, Sendable { entry: String; files: [String]; fingerprint: String }`
  - `public enum VMPlaybookSource: Equatable, Sendable { case none, invalid(String), playbook(VMPlaybook); var playbook: VMPlaybook? }`
  - `public enum VMPlaybookResolver { static let relativeDirectory = ".alas/vm"; struct Limits; static func entryNames(_:) -> (local: String, shared: String); static func resolve(checkout:guest:runnerTag:limits:) -> VMPlaybookSource; static func resolve(directory:checkout:guest:runnerTag:limits:) -> VMPlaybookSource }`

- [ ] **Step 1: Write the failing tests**

```swift
import AlasModel
import Foundation
import Testing
@testable import AlasPlatform

@Suite struct VMPlaybookTests {
    private let checkout = FileManager.default.temporaryDirectory
        .appendingPathComponent("vm-playbook-\(UUID().uuidString)", isDirectory: true)

    init() throws {
        try write("macos.yml", "- hosts: localhost\n")
        try write("linux.yml", "- hosts: localhost\n")
        try write("roles/My Role/tasks/main.yml", "- debug: msg=hi\n")
    }

    private func write(_ path: String, _ text: String) throws {
        let url = checkout.appendingPathComponent(".alas/vm/\(path)")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func resolve(
        _ guest: VMGuestOS, runnerTag: String = "r1", limits: VMPlaybookResolver.Limits = .standard
    ) -> VMPlaybookSource {
        VMPlaybookResolver.resolve(checkout: checkout, guest: guest, runnerTag: runnerTag, limits: limits)
    }

    enum Edit: CaseIterable, CustomTestStringConvertible {
        case otherGuestEntry, sharedRole, localOverride, dsStore, runnerPins
        var testDescription: String { "\(self)" }
        /// Whether the edit changes the macOS and the Linux fingerprint.
        var changes: (macOS: Bool, linux: Bool) {
            switch self {
            case .otherGuestEntry: (false, true)
            case .sharedRole: (true, true)
            // Same content as macos.yml: the entry's name alone changes the fingerprint.
            case .localOverride: (true, false)
            case .dsStore: (false, false)
            case .runnerPins: (true, true)
            }
        }
    }

    @Test(arguments: Edit.allCases)
    func anEditChangesOnlyTheFingerprintsOfTheGuestsItReaches(_ edit: Edit) throws {
        defer { try? FileManager.default.removeItem(at: checkout) }
        let before = (resolve(.macOS).playbook?.fingerprint, resolve(.linux).playbook?.fingerprint)
        var tag = "r1"
        switch edit {
        case .otherGuestEntry: try write("linux.yml", "- hosts: localhost\n  tasks: []\n")
        case .sharedRole: try write("roles/My Role/tasks/main.yml", "- debug: msg=bye\n")
        case .localOverride: try write("macos.local.yml", "- hosts: localhost\n")
        case .dsStore: try write("roles/.DS_Store", "junk")
        case .runnerPins: tag = "r2"
        }
        let after = (
            resolve(.macOS, runnerTag: tag).playbook?.fingerprint, resolve(.linux, runnerTag: tag).playbook?.fingerprint
        )
        #expect(before.0 != nil && before.1 != nil)
        #expect((before.0 != after.0) == edit.changes.macOS)
        #expect((before.1 != after.1) == edit.changes.linux)
    }

    @Test func aLocalOverrideReplacesTheCommittedEntry() throws {
        defer { try? FileManager.default.removeItem(at: checkout) }
        try write("macos.local.yml", "- hosts: localhost\n")
        let playbook = try #require(resolve(.macOS).playbook)
        #expect(playbook.entry == "macos.local.yml")
        #expect(playbook.files == ["macos.local.yml", "roles/My Role/tasks/main.yml"])
    }

    enum Unusable: CaseIterable { case symlinkOutside, tooManyFiles, tooLarge }

    /// Skipping an unusable file would publish a base that silently lacks part of the setup.
    @Test(arguments: Unusable.allCases)
    func anUnusableTreeBlocksProvisioning(_ problem: Unusable) throws {
        defer { try? FileManager.default.removeItem(at: checkout) }
        var limits = VMPlaybookResolver.Limits.standard
        switch problem {
        case .symlinkOutside:
            let outside = checkout.appendingPathComponent("secret.txt")
            try Data("x".utf8).write(to: outside)
            let link = checkout.appendingPathComponent(".alas/vm/files/secret.txt")
            try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        case .tooManyFiles: limits.files = 1
        case .tooLarge: limits.bytes = 10
        }
        guard case .invalid = resolve(.macOS, limits: limits) else {
            Issue.record("Expected an invalid source")
            return
        }
    }

    @Test(arguments: [true, false])
    func withoutAnEntryForTheGuestThereIsNoPlaybook(directoryExists: Bool) throws {
        defer { try? FileManager.default.removeItem(at: checkout) }
        let directory = checkout.appendingPathComponent(".alas/vm")
        try FileManager.default.removeItem(at: directory.appendingPathComponent("macos.yml"))
        if !directoryExists { try FileManager.default.removeItem(at: directory) }
        #expect(resolve(.macOS) == .none)
    }
}
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `swift test --package-path Packages/AlasCore --filter VMPlaybookTests`
Expected: build failure, `cannot find 'VMPlaybookResolver' in scope`.

- [ ] **Step 3: Implement**

```swift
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
        // Relative paths; symlinked directories are listed, not entered.
        guard let listed = try? fm.subpathsOfDirectory(atPath: directory.path) else {
            return .invalid("\(relativeDirectory)/ couldn't be read.")
        }
        let names = entryNames(guest)
        let other = entryNames(guest == .macOS ? .linux : .macOS)
        let present = Set(listed)
        let entry: String
        if present.contains(names.local) {
            entry = names.local
        } else if present.contains(names.shared) {
            entry = names.shared
        } else {
            return .none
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
            guard files.count < limits.files else {
                return .invalid("\(relativeDirectory)/ has more than \(limits.files) files.")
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
```

Note: the `.tooLarge` case uses `limits.bytes = 10` with an 18-byte `macos.yml`, and the bytes check happens before `Data(contentsOf:)`, so an oversized file is never read.

- [ ] **Step 4: Run the tests to verify they pass**

Run: `swift test --package-path Packages/AlasCore --filter VMPlaybookTests`
Expected: PASS, 12 test cases.

- [ ] **Step 5: Commit**

`feat(vm): resolve per-guest worktree VM playbooks from .alas/vm`

### Task 2: Read the run log

**Files:**
- Create: `Packages/AlasCore/Sources/AlasPlatform/VM/VMPlaybookLog.swift`
- Test: `Packages/AlasCore/Tests/AlasCoreTests/VMPlaybookTests.swift` (extend)

**Interfaces:**
- Produces: `public enum VMPlaybookLog { static let launcherPrefix = "ALAS: "; static func currentStep(in log: String) -> String?; static func failureSummary(in log: String, maxLines: Int = 3) -> String? }`. Task 4's launcher prints `ALAS: …` lines; the runner calls both functions on the log's last 64 KiB.

- [ ] **Step 1: Write the failing tests** (append inside `VMPlaybookTests`)

```swift
    static let failedRun = """
        ALAS: installing Python 3.13 and ansible-core
        PLAY [localhost] ***************************************************************
        TASK [Gathering Facts] *********************************************************
        ok: [localhost]
        TASK [Install jq] **************************************************************
        fatal: [localhost]: FAILED! => {"changed": false, "msg": "No package matching 'jqq' is available"}
        PLAY RECAP *********************************************************************
        localhost                  : ok=1    changed=0    unreachable=0    failed=1
        """

    @Test(arguments: [
        ("", nil),
        ("ALAS: installing Python 3.13 and ansible-core\n", "installing Python 3.13 and ansible-core"),
        (failedRun, "Install jq"),
    ] as [(String, String?)])
    func theCurrentStepIsTheLastTaskOrLauncherStep(_ log: String, _ expected: String?) {
        #expect(VMPlaybookLog.currentStep(in: log) == expected)
    }

    @Test(arguments: [
        (failedRun,
         #"fatal: [localhost]: FAILED! => {"changed": false, "msg": "No package matching 'jqq' is available"}"#),
        ("ALAS: installing Python 3.13 and ansible-core\nerror: Failed to fetch `https://pypi.org/simple/ansible-core/`\n  Caused by: dns error\n",
         "ALAS: installing Python 3.13 and ansible-core\nerror: Failed to fetch `https://pypi.org/simple/ansible-core/`\n  Caused by: dns error"),
    ])
    func aFailureIsSummarizedByItsFatalLinesElseTheLastOutput(_ log: String, _ expected: String) {
        #expect(VMPlaybookLog.failureSummary(in: log) == expected)
    }
```

- [ ] **Step 2: Run to verify failure**

Run: `swift test --package-path Packages/AlasCore --filter VMPlaybookTests`
Expected: build failure, `cannot find 'VMPlaybookLog' in scope`.

- [ ] **Step 3: Implement**

```swift
import Foundation

/// Reads a playbook run's log: the step it is on, and why a failed run failed.
public enum VMPlaybookLog {
    /// What the launcher puts before its own steps, which come before Ansible's.
    public static let launcherPrefix = "ALAS: "

    /// The last step the log names: an Ansible `TASK [...]` or a launcher step.
    public static func currentStep(in log: String) -> String? {
        for line in log.split(whereSeparator: \.isNewline).reversed() {
            if line.hasPrefix("TASK ["), let close = line.lastIndex(of: "]") {
                return String(line[line.index(line.startIndex, offsetBy: 6)..<close])
            }
            if line.hasPrefix(launcherPrefix) { return String(line.dropFirst(launcherPrefix.count)) }
        }
        return nil
    }

    /// Ansible's last `fatal:` or `FAILED!` lines, else the last lines of output (a `uv` or
    /// `ansible-galaxy` error). Lines are cut to 300 characters.
    public static func failureSummary(in log: String, maxLines: Int = 3) -> String? {
        let lines = log.split(whereSeparator: \.isNewline).map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let fatal = lines.filter { $0.hasPrefix("fatal:") || $0.contains("FAILED!") }
        let chosen = (fatal.isEmpty ? lines : fatal).suffix(maxLines)
            .map { $0.count > 300 ? String($0.prefix(300)) + "…" : $0 }
        return chosen.isEmpty ? nil : chosen.joined(separator: "\n")
    }
}
```

- [ ] **Step 4: Run to verify pass**

Run: `swift test --package-path Packages/AlasCore --filter VMPlaybookTests`
Expected: PASS.

- [ ] **Step 5: Commit**

`feat(vm): read the current step and failure from a playbook run log`

### Task 3: Pinned runner resources and the host uv cache

**Files:**
- Create: `Alas/Resources/VMProvision/provision.sh`
- Create: `Alas/Resources/VMProvision/requirements.txt` (generated)
- Create: `Alas/Sources/VM/VMPlaybookPins.swift`
- Create: `Alas/Sources/VM/VMUVCache.swift`
- Modify: `project.yml` (resources), regenerate `Alas.xcodeproj`
- Test: `AlasTests/VMUVCacheTests.swift`

**Interfaces:**
- Produces:
  - `enum VMPlaybookPins { static let uvVersion: String; static let python: String; static func uvArchive(_: VMGuestOS) -> (target: String, sha256: String); static let resources: URL?; static let runnerTag: String; static let runnerID: String }`
  - `struct VMUVCache: Sendable { directory: URL; version; archive; fetch; static let standard; struct Mismatch: LocalizedError; func binary(for: VMGuestOS) async throws -> URL }`
  - `provision.sh start|stop|run`, reading `run.env` (`ALAS_GUEST_OS`, `ALAS_ENTRY`, `ALAS_RUNNER_ID`, `ALAS_PYTHON`, optional `ALAS_STATE_DIR`), and writing `pgid`, `log`, `inventory.ini`, `exit` next to itself.

- [ ] **Step 1: Write the launcher** `Alas/Resources/VMProvision/provision.sh`

```sh
#!/bin/sh
# Runs a project's worktree VM playbook inside the guest. Alas stages this file next to the
# playbook files and starts it through the guest helper. See
# docs/plans/2026-12-01-vm-playbook-provisioning-design.md.
#
#   provision.sh start   detach the run and return; the run writes ./log, then ./exit
#   provision.sh stop    end a started run and everything it started
#   provision.sh run     the run itself; start runs it under nohup
set -u
dir=$(cd "$(dirname "$0")" && pwd -P) || exit 1
. "$dir/run.env" || exit 1

start() {
    rm -f "$dir/exit" "$dir/exit.tmp"
    # The helper gives the start command a process group of its own. The detached run stays
    # in it, so stop can end the run with everything it started.
    ps -o pgid= -p $$ | tr -d ' ' >"$dir/pgid" || exit 1
    nohup /bin/sh "$dir/provision.sh" run </dev/null >"$dir/log" 2>&1 &
    exit 0
}

stop() {
    [ -s "$dir/pgid" ] || exit 0
    pgid=$(cat "$dir/pgid")
    kill -s TERM -- "-$pgid" 2>/dev/null || exit 0
    i=0
    while [ "$i" -lt 20 ] && kill -s 0 -- "-$pgid" 2>/dev/null; do
        sleep 0.1
        i=$((i + 1))
    done
    kill -s KILL -- "-$pgid" 2>/dev/null
    exit 0
}

install_runner() {
    [ -f "$root/venv/.alas-ready" ] && return 0
    echo "ALAS: installing Python $ALAS_PYTHON and ansible-core"
    rm -rf "$root/venv"
    mkdir -p "$root" || return 1
    cp "$dir/uv" "$root/uv" && chmod 755 "$root/uv" || return 1
    xattr -c "$root/uv" 2>/dev/null
    "$root/uv" venv --quiet --python "$ALAS_PYTHON" "$root/venv" || return 1
    "$root/uv" pip install --quiet --python "$root/venv/bin/python" --require-hashes --only-binary :all: \
        -r "$dir/requirements.txt" || return 1
    touch "$root/venv/.alas-ready"
}

run_playbook() {
    install_runner || return 1
    if [ -f "$dir/vm/requirements.yml" ]; then
        echo "ALAS: installing collections from requirements.yml"
        "$root/venv/bin/ansible-galaxy" collection install -r "$dir/vm/requirements.yml" \
            -p "$root/collections" || return 1
    fi
    printf 'localhost ansible_connection=local ansible_python_interpreter=%s\n' \
        "$root/venv/bin/python" >"$dir/inventory.ini" || return 1
    echo "ALAS: running $ALAS_ENTRY"
    cd "$dir/vm" || return 1
    "$root/venv/bin/ansible-playbook" -i "$dir/inventory.ini" -e "@$dir/alas-vars.json" "$ALAS_ENTRY"
}

run() {
    case "$ALAS_GUEST_OS" in
    macos)
        PATH=/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
        LANG=en_US.UTF-8 ;;
    *)
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
        LANG=C.UTF-8 ;;
    esac
    LC_ALL=$LANG
    export PATH LANG LC_ALL
    export ANSIBLE_NOCOLOR=1 ANSIBLE_FORCE_COLOR=0 ANSIBLE_RETRY_FILES_ENABLED=0 PYTHONUNBUFFERED=1
    # Ansible ignores an ansible.cfg in a world-writable cwd, which the share may look like.
    [ -f "$dir/vm/ansible.cfg" ] && export ANSIBLE_CONFIG="$dir/vm/ansible.cfg"
    root="${ALAS_STATE_DIR:-$HOME/.local/share/alas-provision}/$ALAS_RUNNER_ID"
    export UV_PYTHON_INSTALL_DIR="$root/python" UV_CACHE_DIR="$root/uv-cache"
    export UV_PYTHON_PREFERENCE=only-managed UV_NO_CONFIG=1
    export ANSIBLE_COLLECTIONS_PATH="$root/collections"
    run_playbook
    status=$?
    printf '%s\n' "$status" >"$dir/exit.tmp" && mv "$dir/exit.tmp" "$dir/exit"
}

case "${1:-}" in
start) start ;;
stop) stop ;;
run) run ;;
*) echo "usage: provision.sh start|stop|run" >&2; exit 2 ;;
esac
```

`ALAS_STATE_DIR` exists for the launcher tests in Task 4; Alas never writes it.

- [ ] **Step 2: Generate the hash-locked requirements**

```bash
printf 'ansible-core==2.22.1\n' > /tmp/alas-ansible.in
uv pip compile /tmp/alas-ansible.in --universal --python-version 3.13 --generate-hashes \
  --no-header -o Alas/Resources/VMProvision/requirements.txt
```

Expected: a file that starts with `ansible-core==2.22.1 \` followed by `--hash=sha256:` lines, plus its dependencies (`jinja2`, `markupsafe`, `pyyaml`, `cryptography`, `cffi`, `pycparser`, `packaging`, `resolvelib`), each with hashes.

- [ ] **Step 3: Bundle the folder.** In `project.yml`, after the `Alas/Resources/WhatsNew` entry under the Alas target's `sources`:

```yaml
      - path: Alas/Resources/VMProvision
        buildPhase: resources
        type: folder
```

Run: `xcodegen`
Expected: `Alas.xcodeproj/project.pbxproj` gains a `VMProvision` folder reference in the Alas target's resources phase.

- [ ] **Step 4: Write the failing cache tests** `AlasTests/VMUVCacheTests.swift`

```swift
import AlasCore
import CryptoKit
import Foundation
import Testing
@testable import Alas

struct VMUVCacheTests {
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("vm-uv-cache-\(UUID().uuidString)", isDirectory: true)

    private actor Fetches {
        private(set) var count = 0
        func record() { count += 1 }
    }

    @Test func aDownloadThatDoesNotMatchItsPinIsNeverExtracted() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = VMUVCache(
            directory: directory, archive: { _ in ("test-target", String(repeating: "0", count: 64)) },
            fetch: { _ in Data("not an archive".utf8) })
        await #expect(throws: VMUVCache.Mismatch.self) { try await cache.binary(for: .linux) }
        let binary = directory.appendingPathComponent("uv-\(VMPlaybookPins.uvVersion)/test-target/uv")
        #expect(!FileManager.default.fileExists(atPath: binary.path))
    }

    @Test func aMatchingArchiveIsExtractedOnceAndReused() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("src/uv-test-target", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let uv = source.appendingPathComponent("uv")
        try Data("#!/bin/sh\n".utf8).write(to: uv)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: uv.path)
        let archive = directory.appendingPathComponent("uv.tar.gz")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-czf", archive.path, "-C", source.deletingLastPathComponent().path, "uv-test-target"]
        try tar.run()
        tar.waitUntilExit()
        let data = try Data(contentsOf: archive)
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let fetches = Fetches()
        let cache = VMUVCache(
            directory: directory.appendingPathComponent("cache"), archive: { _ in ("test-target", sha) },
            fetch: { _ in await fetches.record(); return data })

        let first = try await cache.binary(for: .macOS)
        let second = try await cache.binary(for: .macOS)

        #expect(first == second)
        #expect(FileManager.default.isExecutableFile(atPath: first.path))
        #expect(await fetches.count == 1)
    }
}
```

- [ ] **Step 5: Run to verify failure**

Run: `xcodebuild -project Alas.xcodeproj -scheme Alas -destination 'platform=macOS' -skipPackagePluginValidation -skipMacroValidation -only-testing AlasTests/VMUVCacheTests test`
Expected: build failure, `cannot find 'VMUVCache' in scope`.

- [ ] **Step 6: Implement** `Alas/Sources/VM/VMPlaybookPins.swift`

```swift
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
```

`Alas/Sources/VM/VMUVCache.swift`

```swift
import AlasCore
import CryptoKit
import Foundation

/// The `uv` binaries guests install Python and Ansible with. Each pinned archive is
/// downloaded once and checked against its SHA-256 before anything is extracted.
struct VMUVCache: Sendable {
    struct Mismatch: LocalizedError {
        var errorDescription: String? { "The downloaded uv didn't match its pinned SHA-256, so Alas didn't use it." }
    }

    let directory: URL
    var version = VMPlaybookPins.uvVersion
    var archive: @Sendable (VMGuestOS) -> (target: String, sha256: String) = VMPlaybookPins.uvArchive
    var fetch: @Sendable (URL) async throws -> Data = { url in
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    static let standard = VMUVCache(
        directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Alas/VMProvision", isDirectory: true))

    func binary(for guest: VMGuestOS) async throws -> URL {
        let (target, sha256) = archive(guest)
        let fm = FileManager.default
        let home = directory.appendingPathComponent("uv-\(version)/\(target)", isDirectory: true)
        let binary = home.appendingPathComponent("uv")
        if fm.isExecutableFile(atPath: binary.path) { return binary }
        let url = URL(string: "https://github.com/astral-sh/uv/releases/download/\(version)/uv-\(target).tar.gz")!
        let data = try await fetch(url)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == sha256 else { throw Mismatch() }
        let scratch = directory.appendingPathComponent(".partial-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let tarball = scratch.appendingPathComponent("uv.tar.gz")
        try data.write(to: tarball)
        try Self.untar(tarball, into: scratch)
        let extracted = scratch.appendingPathComponent("uv-\(target)/uv")
        guard fm.isExecutableFile(atPath: extracted.path) else { throw CocoaError(.fileReadCorruptFile) }
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        // Two VMs may download at once; both binaries are the same pinned one.
        do {
            try fm.moveItem(at: extracted, to: binary)
        } catch where fm.isExecutableFile(atPath: binary.path) {}
        return binary
    }

    private static func untar(_ archive: URL, into directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = ["-xzf", archive.path, "-C", directory.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
    }
}
```

- [ ] **Step 7: Run to verify pass**

Run: the Step 5 command.
Expected: PASS, `Test run with 2 tests in 1 suite`.

- [ ] **Step 8: Commit** `project.yml`, `Alas.xcodeproj`, the two resources and the two Swift files.

`feat(vm): pin uv, Python and ansible-core for worktree VM playbooks`

### Task 4: The playbook runner

**Files:**
- Create: `Alas/Sources/VM/VMPlaybookRunner.swift`
- Test: `AlasTests/VMPlaybookRunnerTests.swift`

**Interfaces:**
- Consumes: `VMPlaybook`, `VMPlaybookLog` (Tasks 1-2), `VMPlaybookPins`, `VMUVCache` (Task 3), `VMComputerUseRoute.transferGuestPath(for:)`, `VMGuestAccount.alas.password`, `LinuxCloudInit.shareMountPoint`, `VMGuestRunResult`, `VMGuestClient.Failure.stopped`.
- Produces:
  - `struct VMPlaybookGuest { guest: VMGuestOS; transferHost: URL; run: @MainActor (String, Int) async throws -> VMGuestRunResult; isRunning: @MainActor () -> Bool }`
  - `struct VMPlaybookContext { enum Kind: String { case worktree, projectBase = "project_base" }; kind; projectName: String; hasWorktreeShare: Bool }`
  - `struct VMPlaybookResult: Equatable { exitCode: Int32?; timedOut: Bool; summary: String? }`
  - `@MainActor @Observable final class VMPlaybookRunner { struct Progress { step: String?; log: URL; startedAt: Date }; private(set) var progress: [String: Progress]; func run(recordID:playbook:source:context:in:) async throws -> VMPlaybookResult }`. It throws `CancellationError` after stopping the guest run, and `VMGuestClient.Failure.stopped` when the VM stopped.

- [ ] **Step 1: Write the failing tests**

```swift
import AlasCore
import Foundation
import Testing
@testable import Alas
@testable import AlasComputerUseKit

@MainActor
struct VMPlaybookRunnerTests {
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("vm-playbook-runner-\(UUID().uuidString)", isDirectory: true)
    private var source: URL { root.appendingPathComponent("source", isDirectory: true) }
    private var transfer: URL { root.appendingPathComponent("transfer", isDirectory: true) }
    private static let resources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Alas/Resources/VMProvision", isDirectory: true)
    private let playbook = VMPlaybook(
        entry: "macos.yml", files: ["macos.yml", "roles/My Role/tasks/main.yml"], fingerprint: "f")
    private let baseContext = VMPlaybookContext(kind: .projectBase, projectName: "Alas", hasWorktreeShare: false)

    @MainActor private final class Guest {
        var commands: [String] = []
        var running = true
    }

    private func guest(_ fake: Guest) -> VMPlaybookGuest {
        VMPlaybookGuest(
            guest: .macOS, transferHost: transfer,
            run: { command, _ in
                fake.commands.append(command)
                return VMGuestRunResult(exitCode: 0, stdout: "", stderr: "", truncated: false, timedOut: false)
            },
            isRunning: { fake.running })
    }

    private func makeRunner() throws -> VMPlaybookRunner {
        for path in playbook.files {
            let url = source.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("- hosts: localhost\n".utf8).write(to: url)
        }
        let uv = root.appendingPathComponent("uv")
        try Data("#!/bin/sh\n".utf8).write(to: uv)
        let runner = VMPlaybookRunner()
        runner.resources = Self.resources
        runner.uvBinary = { _ in uv }
        runner.pollInterval = .zero
        return runner
    }

    /// The single run directory under the transfer share.
    private func runDirectory() throws -> URL {
        let staging = transfer.appendingPathComponent(".alas-provision", isDirectory: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: staging.path)
        return staging.appendingPathComponent(try #require(names.first), isDirectory: true)
    }

    @Test func aRunStagesThePlaybookStartsTheLauncherAndEndsWithItsExitFile() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = Guest()
        let runner = try makeRunner()
        var polls = 0
        var stepSeen: String?
        runner.sleep = { [unowned runner] _ in
            polls += 1
            let run = try runDirectory()
            if polls == 1 { try Data("ALAS: installing\nTASK [Install jq] ****\n".utf8).write(to: run.appendingPathComponent("log")) }
            if polls == 2 {
                stepSeen = runner.progress["vm"]?.step
                try Data("0\n".utf8).write(to: run.appendingPathComponent("exit"))
            }
        }

        let result = try await runner.run(
            recordID: "vm", playbook: playbook, source: source, context: baseContext, in: guest(fake))

        #expect(result == VMPlaybookResult(exitCode: 0, timedOut: false, summary: nil))
        let run = try runDirectory()
        #expect(fake.commands == ["/bin/sh '/Volumes/My Shared Files/transfer/.alas-provision/\(run.lastPathComponent)/provision.sh' start"])
        for path in ["vm/macos.yml", "vm/roles/My Role/tasks/main.yml", "uv", "provision.sh", "requirements.txt"] {
            #expect(FileManager.default.fileExists(atPath: run.appendingPathComponent(path).path), "\(path)")
        }
        let env = try String(contentsOf: run.appendingPathComponent("run.env"), encoding: .utf8)
        #expect(env.contains("ALAS_ENTRY='macos.yml'") && env.contains("ALAS_GUEST_OS='macos'"))
        let vars = try #require(JSONSerialization.jsonObject(
            with: Data(contentsOf: run.appendingPathComponent("alas-vars.json"))) as? [String: Any])
        #expect(vars["alas_context"] as? String == "project_base")
        #expect(vars["alas_worktree_dir"] == nil)
        #expect(stepSeen == "Install jq")
        #expect(runner.progress["vm"] == nil)
    }

    @Test func aFailedRunReportsItsExitStatusAndFatalLines() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let stale = transfer.appendingPathComponent(".alas-provision/old", isDirectory: true)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        let runner = try makeRunner()
        runner.sleep = { _ in
            let run = try runDirectory()
            try Data("TASK [Install jq] ***\nfatal: [localhost]: FAILED! => {}\n".utf8).write(to: run.appendingPathComponent("log"))
            try Data("2\n".utf8).write(to: run.appendingPathComponent("exit"))
        }

        let result = try await runner.run(
            recordID: "vm", playbook: playbook, source: source, context: baseContext, in: guest(Guest()))

        #expect(result == VMPlaybookResult(exitCode: 2, timedOut: false, summary: "fatal: [localhost]: FAILED! => {}"))
        #expect(!FileManager.default.fileExists(atPath: stale.path))
    }

    enum Ending: CaseIterable { case cancelled, deadline, vmStopped }

    /// A run that doesn't end by itself is stopped in the guest, unless the VM itself is gone.
    @Test(arguments: Ending.allCases)
    func aRunThatDoesNotFinishIsStopped(_ ending: Ending) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = Guest()
        let runner = try makeRunner()
        var clock = Date(timeIntervalSince1970: 0)
        runner.now = { clock }
        runner.sleep = { _ in
            switch ending {
            case .cancelled: throw CancellationError()
            case .deadline: clock = clock.addingTimeInterval(2 * 60 * 60)
            case .vmStopped: fake.running = false
            }
        }

        let outcome = await Result {
            try await runner.run(recordID: "vm", playbook: playbook, source: source, context: baseContext, in: guest(fake))
        }

        switch (ending, outcome) {
        case (.cancelled, .failure(let error)): #expect(error is CancellationError)
        case (.deadline, .success(let result)): #expect(result.timedOut && result.exitCode == nil)
        case (.vmStopped, .failure(let error)): #expect((error as? VMGuestClient.Failure) == .stopped)
        default: Issue.record("Unexpected outcome \(outcome) for \(ending)")
        }
        #expect(fake.commands.last?.hasSuffix("provision.sh' stop") == (ending != .vmStopped))
    }

    // MARK: - The launcher, spawned the way the macOS guest helper spawns commands

    /// Stages `provision.sh` with a fake `uv` whose `ansible-playbook` runs `playbookBody`.
    private func stageLauncher(playbookBody: String) throws -> URL {
        let run = root.appendingPathComponent("run", isDirectory: true)
        try FileManager.default.createDirectory(at: run.appendingPathComponent("vm"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: Self.resources.appendingPathComponent("provision.sh"), to: run.appendingPathComponent("provision.sh"))
        try Data("ansible-core==0\n".utf8).write(to: run.appendingPathComponent("requirements.txt"))
        try Data("- hosts: localhost\n".utf8).write(to: run.appendingPathComponent("vm/macos.yml"))
        try Data("""
            ALAS_GUEST_OS='macos'
            ALAS_ENTRY='macos.yml'
            ALAS_RUNNER_ID='test'
            ALAS_PYTHON='3.13'
            ALAS_STATE_DIR='\(root.appendingPathComponent("state").path)'

            """.utf8).write(to: run.appendingPathComponent("run.env"))
        let uv = run.appendingPathComponent("uv")
        try Data("""
            #!/bin/sh
            # Fake uv: `venv <dir>` makes a venv whose ansible-playbook runs the test's body.
            case "$1" in
            venv)
                for last; do :; done
                mkdir -p "$last/bin"
                printf '#!/bin/sh\\n%s\\n' '\(playbookBody)' >"$last/bin/ansible-playbook"
                chmod 755 "$last/bin/ansible-playbook" ;;
            esac
            exit 0

            """.utf8).write(to: uv)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: uv.path)
        return run
    }

    private func helperRun(_ command: String) async -> VMGuestRunResult {
        await VMGuestShellRunner().run(command, timeout: .seconds(30))
    }

    private func waitForFile(_ url: URL, seconds: TimeInterval = 20) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !FileManager.default.fileExists(atPath: url.path) {
            guard Date() < deadline else { throw CancellationError() }
            await Task.yield()
        }
    }

    @Test func theLauncherReturnsAtOnceAndItsDetachedRunWritesTheExitStatus() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let run = try stageLauncher(playbookBody: "echo \"TASK [Fake task] ***\"; exit 2")

        let start = await helperRun("/bin/sh '\(run.path)/provision.sh' start")
        #expect(start.exitCode == 0 && !start.timedOut)

        try await waitForFile(run.appendingPathComponent("exit"))
        #expect(try String(contentsOf: run.appendingPathComponent("exit"), encoding: .utf8) == "2\n")
        #expect(try String(contentsOf: run.appendingPathComponent("log"), encoding: .utf8).contains("TASK [Fake task]"))
    }

    @Test func stopEndsTheRunAndEverythingItStarted() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let run = try stageLauncher(playbookBody: "echo started; sleep 300")
        _ = await helperRun("/bin/sh '\(run.path)/provision.sh' start")
        let log = run.appendingPathComponent("log")
        let deadline = Date().addingTimeInterval(20)
        while (try? String(contentsOf: log, encoding: .utf8))?.contains("started") != true {
            guard Date() < deadline else { Issue.record("The run never started"); return }
            await Task.yield()
        }
        let pgid = try String(contentsOf: run.appendingPathComponent("pgid"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let stop = await helperRun("/bin/sh '\(run.path)/provision.sh' stop")

        #expect(stop.exitCode == 0)
        // Orphans of the killed run are reaped by launchd; until then the group still answers.
        let gone = Date().addingTimeInterval(20)
        while await helperRun("/bin/kill -s 0 -- -\(pgid)").exitCode == 0 {
            guard Date() < gone else { Issue.record("The run's process group outlived stop"); return }
            await Task.yield()
        }
        #expect(!FileManager.default.fileExists(atPath: run.appendingPathComponent("exit").path))
    }
}
```

`Result { try await … }`: add the small `Result.init(catching:) async` overload to this file if the target lacks one:

```swift
private extension Result where Failure == any Error {
    init(_ body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
```

- [ ] **Step 2: Run to verify failure**

Run: `xcodebuild … -only-testing AlasTests/VMPlaybookRunnerTests test`
Expected: build failure, `cannot find 'VMPlaybookRunner' in scope`.

- [ ] **Step 3: Implement** `Alas/Sources/VM/VMPlaybookRunner.swift`

```swift
import AlasComputerUseKit
import AlasCore
import Foundation
import Observation

/// What a playbook run needs from the VM it runs in.
struct VMPlaybookGuest {
    var guest: VMGuestOS
    /// The VM's writable transfer share, on the host.
    var transferHost: URL
    /// Runs a shell command through the guest helper.
    var run: @MainActor (_ command: String, _ timeoutSeconds: Int) async throws -> VMGuestRunResult
    /// False once the VM stopped.
    var isRunning: @MainActor () -> Bool
}

/// What a playbook sees as `alas_*` variables.
struct VMPlaybookContext {
    enum Kind: String { case worktree, projectBase = "project_base" }
    var kind: Kind
    var projectName: String
    /// A project base draft has no worktree share.
    var hasWorktreeShare: Bool
}

struct VMPlaybookResult: Equatable {
    var exitCode: Int32?
    var timedOut: Bool
    /// Why it failed, from the log; nil for a run that succeeded.
    var summary: String?
}

/// Runs a project's playbook in a VM: stages it into the VM's transfer share, starts the
/// launcher detached through the guest helper, and follows its log and exit file from the host,
/// so a run isn't bound by the helper's 600-second command limit.
@MainActor @Observable
final class VMPlaybookRunner {
    struct Progress: Equatable {
        var step: String?
        let log: URL
        let startedAt: Date
    }

    struct StartFailed: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Runs in progress, by registry id.
    private(set) var progress: [String: Progress] = [:]

    @ObservationIgnored var uvBinary: (VMGuestOS) async throws -> URL = { try await VMUVCache.standard.binary(for: $0) }
    @ObservationIgnored var resources = VMPlaybookPins.resources
    @ObservationIgnored var runnerID = VMPlaybookPins.runnerID
    @ObservationIgnored var sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    @ObservationIgnored var now: () -> Date = Date.init
    @ObservationIgnored var pollInterval: Duration = .seconds(1)
    @ObservationIgnored var deadline: TimeInterval = 2 * 60 * 60

    static let stagingDirectory = ".alas-provision"
    /// What progress reads each poll, and what a failure summary reads once.
    private static let progressTailBytes: UInt64 = 64 * 1024
    private static let summaryTailBytes: UInt64 = 1024 * 1024

    func run(
        recordID: String, playbook: VMPlaybook, source: URL, context: VMPlaybookContext, in guest: VMPlaybookGuest
    ) async throws -> VMPlaybookResult {
        let runID = UUID().uuidString
        let host = try await stage(playbook, from: source, runID: runID, context: context, guest: guest)
        let launcher = "/bin/sh '\(VMComputerUseRoute.transferGuestPath(for: guest.guest))/\(Self.stagingDirectory)/\(runID)/provision.sh'"
        let log = host.appendingPathComponent("log")
        let started = now()
        progress[recordID] = Progress(step: nil, log: log, startedAt: started)
        defer { progress[recordID] = nil }

        let start = try await guest.run("\(launcher) start", 60)
        guard start.exitCode == 0 else {
            throw StartFailed(message: "The playbook launcher didn't start: \(start.stderr.isEmpty ? start.stdout : start.stderr)")
        }
        do {
            while true {
                try await sleep(pollInterval)
                guard guest.isRunning() else { throw VMGuestClient.Failure.stopped }
                // A tail that names no step (one long task's output) keeps the last one shown.
                if let step = VMPlaybookLog.currentStep(in: Self.tail(of: log, bytes: Self.progressTailBytes)) {
                    progress[recordID]?.step = step
                }
                if let code = Self.exitCode(in: host) {
                    return VMPlaybookResult(
                        exitCode: code, timedOut: false,
                        summary: code == 0 ? nil : VMPlaybookLog.failureSummary(in: Self.tail(of: log, bytes: Self.summaryTailBytes)))
                }
                if now().timeIntervalSince(started) >= deadline {
                    await stop(launcher, in: guest)
                    return VMPlaybookResult(
                        exitCode: nil, timedOut: true,
                        summary: VMPlaybookLog.failureSummary(in: Self.tail(of: log, bytes: Self.summaryTailBytes)))
                }
            }
        } catch {
            if guest.isRunning() { await stop(launcher, in: guest) }
            throw error
        }
    }

    /// Unstructured, so a cancelled run still reaches the guest.
    private func stop(_ launcher: String, in guest: VMPlaybookGuest) async {
        await Task { _ = try? await guest.run("\(launcher) stop", 30) }.value
    }

    /// Copies the run's files into `<transfer>/.alas-provision/<runID>/`, removing earlier runs.
    private func stage(
        _ playbook: VMPlaybook, from source: URL, runID: String, context: VMPlaybookContext, guest: VMPlaybookGuest
    ) async throws -> URL {
        guard let resources else { throw StartFailed(message: "Alas is missing its VMProvision resources.") }
        let uv = try await uvBinary(guest.guest)
        let fm = FileManager.default
        let staging = guest.transferHost.appendingPathComponent(Self.stagingDirectory, isDirectory: true)
        try? fm.removeItem(at: staging)
        let host = staging.appendingPathComponent(runID, isDirectory: true)
        let files = host.appendingPathComponent("vm", isDirectory: true)
        try fm.createDirectory(at: files, withIntermediateDirectories: true)
        for path in playbook.files {
            let destination = files.appendingPathComponent(path)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: source.appendingPathComponent(path).resolvingSymlinksInPath(), to: destination)
        }
        try fm.copyItem(at: uv, to: host.appendingPathComponent("uv"))
        for name in ["provision.sh", "requirements.txt"] {
            try fm.copyItem(at: resources.appendingPathComponent(name), to: host.appendingPathComponent(name))
        }
        let env = """
            ALAS_GUEST_OS='\(guest.guest.wireName)'
            ALAS_ENTRY='\(playbook.entry)'
            ALAS_RUNNER_ID='\(runnerID)'
            ALAS_PYTHON='\(VMPlaybookPins.python)'

            """
        try Data(env.utf8).write(to: host.appendingPathComponent("run.env"))
        try JSONSerialization.data(withJSONObject: Self.variables(guest: guest.guest, context: context), options: [.sortedKeys])
            .write(to: host.appendingPathComponent("alas-vars.json"))
        return host
    }

    static func variables(guest: VMGuestOS, context: VMPlaybookContext) -> [String: Any] {
        var variables: [String: Any] = [
            "alas_guest_os": guest.wireName,
            "alas_context": context.kind.rawValue,
            "alas_transfer_dir": VMComputerUseRoute.transferGuestPath(for: guest),
            "alas_project_name": context.projectName,
        ]
        if context.hasWorktreeShare {
            variables["alas_worktree_dir"] = guest == .linux
                ? LinuxCloudInit.shareMountPoint + "/worktree" : "/Volumes/My Shared Files/worktree"
        }
        // The golden's fixed, documented account password: not a secret.
        if guest == .macOS { variables["ansible_become_password"] = VMGuestAccount.alas.password }
        return variables
    }

    private static func exitCode(in host: URL) -> Int32? {
        guard let text = try? String(contentsOf: host.appendingPathComponent("exit"), encoding: .utf8) else { return nil }
        return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The log's last `bytes`, starting at a line: a tail that begins mid-line drops that fragment,
    /// so text inside a long line is never read as a step or a failure.
    private static func tail(of log: URL, bytes: UInt64) -> String {
        guard let handle = try? FileHandle(forReadingFrom: log) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let offset = size > bytes ? size - bytes : 0
        try? handle.seek(toOffset: offset)
        var data = (try? handle.readToEnd()) ?? Data()
        if offset > 0 {
            guard let newline = data.firstIndex(of: UInt8(ascii: "\n")) else { return "" }
            data = data[data.index(after: newline)...]
        }
        return String(decoding: data, as: UTF8.self)
    }
}
```

- [ ] **Step 4: Run to verify pass**

Run: the Step 2 command.
Expected: PASS, `Test run with 7 tests in 1 suite` (one is parameterized over 3 cases).

- [ ] **Step 5: Commit**

`feat(vm): run worktree VM playbooks detached and follow them from the host`

### Task 5: Cut provisioning over from scripts to playbooks

This task replaces the script in every flow at once: the hash fields, first boot, templates, and project base drafts. It can't compile halfway.

**Files:**
- Modify: `Packages/AlasCore/Sources/AlasPlatform/VM/VMLifecycle.swift:61-126`
- Modify: `Alas/Sources/VM/VMFirstBootSetup.swift` (whole file)
- Modify: `Alas/Sources/App/AppState.swift:383-394,2286-2301`
- Modify: `Alas/Sources/App/AppState+VMLifecycle.swift:40-193`
- Modify: `Alas/Sources/App/AppState+ComputerUse.swift:259`
- Modify: `Alas/Sources/VM/WorktreeVMManager.swift:141-206,531-555,630-645,1166-1187,1339-1410,1494-1515,2631-2766`
- Modify: `Alas/Sources/VM/ProjectVMBaseStore.swift:9-50,218-260`
- Modify: `Alas/Sources/VM/VMComputerUseRoute.swift:36`
- Test: `Packages/AlasCore/Tests/AlasCoreTests/VMLifecycleTests.swift:78-118`, `AlasTests/WorktreeVMManagerTests.swift`, `AlasTests/ProjectVMBaseStoreTests.swift`, `AlasTests/VMComputerUseRouteTests.swift:270`

**Interfaces:**
- Consumes: Tasks 1-4.
- Produces:
  - `VMCleanPoint(createdAt:playbookFingerprint:)`, `VMTemplate(…, playbookFingerprint:…)`, `VMTemplate.matches(goldenBuild:goldenSealedAt:playbookFingerprint:)`. `VMCleanPoint.scriptHash(_:)` is deleted.
  - `struct VMSetupFailure: Equatable { exitCode: Int32?; timedOut: Bool; summary: String? }` (in `VMFirstBootSetup.swift`).
  - `VMFirstBootSetup.Outcome.playbookFailed(VMSetupFailure)` replaces `.scriptFailed`; `runPlaybook: (String, VMPlaybook) async throws -> VMPlaybookResult` replaces `runScript`; `run(recordID:playbook:alreadySucceeded:)`, `executePlaybook(recordID:playbook:)`.
  - `WorktreeVMManager.projectVMOwner: (String) -> String?` (project id); `WorktreeVMManager.projectPlaybookFingerprint: (String, VMGuestOS) -> String?`; `WorktreeVMManager.projectDisplayName: (String) -> String`; `WorktreeVMManager.playbookRunner: VMPlaybookRunner`.
  - `struct VMPlaybookSnapshot { let source: URL; let playbook: VMPlaybook }`; `prepareProjectDraft(projectID:guest:playbook:mode:)`.
  - `ProjectVMBaseStore.Provenance.playbookFingerprint`, `Draft.playbook: VMPlaybook?`, `Setup.failed(exitCode:summary:)`, `Setup.obsolete`, `ProjectVMBaseStore.draftPlaybookDirectory(projectID:draftID:)`.
  - `AppState.vmPlaybookSource(for:guest:) -> VMPlaybookSource`, `vmPlaybookSource(recordID:)`, `vmSetupsRunning`, `vmSetupFailures: [String: VMSetupFailure]`, `vmPlaybookSucceeded: [String: String?]`, `saveVMCleanPoint(recordID:playbookFingerprint:)`.

- [ ] **Step 1: Update the core records and their tests.** In `VMLifecycle.swift`:

```swift
/// A snapshot of a freshly set-up VM that it can be reset to.
public struct VMCleanPoint: Codable, Equatable, Sendable {
    public var createdAt: Date
    /// The fingerprint of the playbook the point was taken after; nil without one. Points
    /// written before playbooks carry `setupScriptHash`, which isn't read.
    public var playbookFingerprint: String?

    public init(createdAt: Date, playbookFingerprint: String? = nil) {
        self.createdAt = createdAt
        self.playbookFingerprint = playbookFingerprint
    }
}
```

Delete `scriptHash(_:)`. In `VMTemplate`, rename `setupScriptHash` to `playbookFingerprint` (stored property, init parameter, and the `matches` parameter and comparison). Update both doc comments to say "playbook" for "guest setup script". A `template.json` from before fails to decode (missing key), so `readTemplate` returns nil and no clone matches it.

In `VMLifecycleTests.swift`, replace `scriptHashIgnoresBlankScripts` with:

```swift
    /// Clean points and templates written before playbooks never vouch for one.
    @Test func recordsFromBeforePlaybooksCarryNoFingerprint() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let point = try decoder.decode(
            VMCleanPoint.self, from: Data(#"{"createdAt":"2026-11-01T00:00:00Z","setupScriptHash":"abc"}"#.utf8))
        #expect(point.playbookFingerprint == nil)
        #expect(throws: DecodingError.self) {
            try decoder.decode(VMTemplate.self, from: Data(#"""
                {"projectID":"p1","guest":"macOS","goldenBuild":"25A1","goldenSealedAt":"2026-11-01T00:00:00Z",
                 "setupScriptHash":"abc","createdAt":"2026-11-01T00:00:00Z"}
                """#.utf8))
        }
    }
```

In `templateMatching`, rename the argument label to `playbookFingerprint:` and the constructor field. Keep `projectVMSettingsDefaultOffAndRoundTrip`: `vmGuestSetupScript` stays persisted for the notice in Task 6.

Run: `swift test --package-path Packages/AlasCore --filter VMLifecycleTests`
Expected: PASS.

- [ ] **Step 2: Replace `VMFirstBootSetup.swift`**

```swift
import AlasComputerUseKit
import AlasCore
import Foundation

/// Why a VM's playbook didn't succeed.
struct VMSetupFailure: Equatable {
    /// Nil when the run timed out, was killed, or never started.
    var exitCode: Int32?
    var timedOut: Bool
    /// From the run's log, or why it couldn't start.
    var summary: String?
}

/// A new VM's first boot: once its guest helper answers, runs the project's playbook for the
/// VM's guest, then takes the VM's clean point. A failed run leaves the VM running with no clean
/// point.
@MainActor
struct VMFirstBootSetup {
    enum Outcome: Equatable {
        case cleanPointTaken
        case playbookFailed(VMSetupFailure)
        /// The helper never answered, the VM stopped, or the user took it over or stopped the run:
        /// nothing is recorded, and the next start tries again.
        case interrupted
        /// The playbook succeeded (or there was none), but the clean point couldn't be taken.
        case cleanPointFailed(String)
        /// The clean point was taken, but the VM couldn't start again afterwards.
        case notRestarted(String)
    }

    /// Thrown by `runPlaybook` when the user took the VM over mid-run.
    struct TakenOver: Error {}

    let manager: WorktreeVMManager
    /// Waits until VM `recordID`'s guest helper says hello; false when it never does.
    let waitForHelper: (_ recordID: String) async -> Bool
    /// Runs `playbook` in VM `recordID`.
    let runPlaybook: (_ recordID: String, _ playbook: VMPlaybook) async throws -> VMPlaybookResult
    /// Whether this run still owns the VM's setup. A stop hands it to the VM's next start, so a
    /// run that outlived its VM must not touch the one started after it.
    var isCurrent: () -> Bool = { true }

    enum PlaybookOutcome: Equatable {
        case succeeded, failed(VMSetupFailure), helperUnavailable, interrupted
    }

    func executePlaybook(recordID: String, playbook: VMPlaybook?) async -> PlaybookOutcome {
        let helperReady = await waitForHelper(recordID)
        guard !Task.isCancelled, isCurrent() else { return .interrupted }
        guard helperReady else { return .helperUnavailable }
        guard let playbook else { return .succeeded }
        let result: VMPlaybookResult
        do {
            result = try await runPlaybook(recordID, playbook)
        } catch {
            if error is TakenOver || error is CancellationError || manager.runningVMs[recordID] == nil {
                return .interrupted
            }
            return .failed(VMSetupFailure(exitCode: nil, timedOut: false, summary: error.localizedDescription))
        }
        guard !Task.isCancelled, isCurrent() else { return .interrupted }
        guard result.exitCode == 0 else {
            return .failed(VMSetupFailure(exitCode: result.exitCode, timedOut: result.timedOut, summary: result.summary))
        }
        return .succeeded
    }

    /// Without a playbook, or with one that already succeeded, goes straight to the clean point.
    func run(recordID: String, playbook: VMPlaybook?, alreadySucceeded: Bool = false) async -> Outcome {
        switch await executePlaybook(recordID: recordID, playbook: alreadySucceeded ? nil : playbook) {
        case .succeeded: break
        case .failed(let failure): return .playbookFailed(failure)
        case .helperUnavailable, .interrupted: return .interrupted
        }
        let vm = VMIdentity.parse(recordID: recordID)
        do {
            try await manager.takeCleanPoint(
                worktreeID: vm.worktree, guest: vm.guest, playbookFingerprint: playbook?.fingerprint,
                publishTemplate: playbook != nil)
        } catch let error as WorktreeVMManager.RestartFailed {
            return .notRestarted(error.message)
        } catch {
            return .cleanPointFailed(error.localizedDescription)
        }
        return .cleanPointTaken
    }
}
```

Keep `VMCleanPointIssue` as it is at the end of the file.

- [ ] **Step 3: Project bases.** In `ProjectVMBaseStore.swift`:

```swift
    struct Provenance: Codable, Equatable, Sendable {
        let sharedBuild: String
        let sharedSealedAt: Date
        /// Nil without a playbook, and for bases prepared before playbooks.
        let playbookFingerprint: String?
    }

    enum Setup: Codable, Equatable, Sendable {
        case pending
        case failed(exitCode: Int32?, summary: String?)
        case ready
        /// Prepared with a guest setup script, which Alas no longer runs.
        case obsolete
    }

    struct Draft: Codable, Equatable, Sendable {
        let id: UUID
        let createdAt: Date
        let provenance: Provenance
        /// Its snapshot is in `draftPlaybookDirectory`. Nil without one.
        let playbook: VMPlaybook?
        var setup: Setup

        init(id: UUID, createdAt: Date, provenance: Provenance, playbook: VMPlaybook?, setup: Setup) {
            self.id = id
            self.createdAt = createdAt
            self.provenance = provenance
            self.playbook = playbook
            self.setup = setup
        }

        private enum CodingKeys: String, CodingKey { case id, createdAt, provenance, playbook, setup, script }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(UUID.self, forKey: .id)
            createdAt = try c.decode(Date.self, forKey: .createdAt)
            provenance = try c.decode(Provenance.self, forKey: .provenance)
            playbook = try c.decodeIfPresent(VMPlaybook.self, forKey: .playbook)
            let decoded = try c.decode(Setup.self, forKey: .setup)
            // A script draft that hadn't finished setup can never finish it now.
            let hadScript = (try? c.decodeIfPresent(String.self, forKey: .script)) != nil
            setup = hadScript && decoded != .ready ? .obsolete : decoded
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id)
            try c.encode(createdAt, forKey: .createdAt)
            try c.encode(provenance, forKey: .provenance)
            try c.encodeIfPresent(playbook, forKey: .playbook)
            try c.encode(setup, forKey: .setup)
        }
    }

    enum DraftSource {
        case saved
        case shared(bundle: VMBundle, provenance: Provenance, playbook: VMPlaybookSnapshot?)
    }
```

Add, at file scope:

```swift
/// A playbook as resolved from a checkout, for a draft to copy.
struct VMPlaybookSnapshot {
    let source: URL
    let playbook: VMPlaybook
}
```

`Failure.notReady` message: `"The playbook must succeed before saving this draft."`

Add to the store and the transaction:

```swift
    /// Where draft `draftID` keeps its copy of the playbook it was prepared with. Inside the draft's
    /// bundle, so discarding or retiring the draft removes it, and saving copies only the disk.
    func draftPlaybookDirectory(projectID: String, draftID: UUID) -> URL {
        Self.draftURL(in: slot(projectID), id: draftID).appendingPathComponent("alas-playbook", isDirectory: true)
    }
```

In `replaceDraft`, replace the `script` local and the `Draft(…)` line:

```swift
            let snapshot: VMPlaybookSnapshot?
            switch source {
            case .saved:
                guard let base = state.base else { throw Failure.changed }
                bundle = try baseBundle(base)
                provenance = base.provenance
                snapshot = nil
            case .shared(let source, let origin, let selected):
                guard source.isSealed else { throw Failure.changed }
                bundle = source
                provenance = origin
                snapshot = selected
            }
            let draft = Draft(
                id: UUID(), createdAt: .now, provenance: provenance, playbook: snapshot?.playbook,
                setup: snapshot == nil ? .ready : .pending)
            let destination = ProjectVMBaseStore.draftURL(in: slot, id: draft.id)
            try prepareSlot()
            try ProjectVMBaseStore.stageClone(guest, from: bundle, to: destination, identity: identity)
            do {
                if let snapshot {
                    let copy = destination.appendingPathComponent("alas-playbook", isDirectory: true)
                    for path in snapshot.playbook.files {
                        let target = copy.appendingPathComponent(path)
                        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try FileManager.default.copyItem(at: snapshot.source.appendingPathComponent(path).resolvingSymlinksInPath(), to: target)
                    }
                }
                var next = state
                next.draft = draft
                try commit(next)
            } catch {
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
            return draft
```

In `ProjectVMBaseStoreTests.swift`, change `scriptHash: nil` to `playbookFingerprint: nil` and `.shared(bundle:provenance:script: nil)` to `.shared(bundle:provenance:playbook: nil)`. Add:

```swift
    @Test func aDraftPreparedWithAScriptIsObsolete() throws {
        let json = #"""
            {"id":"6B1B1C4A-5F0E-4E8B-9C33-5C0A3B2E9D11","createdAt":0,
             "provenance":{"sharedBuild":"25A1","sharedSealedAt":0,"scriptHash":"h"},
             "script":"brew install jq","setup":{"pending":{}}}
            """#
        let draft = try JSONDecoder().decode(ProjectVMBaseStore.Draft.self, from: Data(json.utf8))
        #expect(draft.setup == .obsolete)
        #expect(draft.playbook == nil && draft.provenance.playbookFingerprint == nil)
    }
```

- [ ] **Step 4: The manager.** In `WorktreeVMManager.swift`:

Replace the owner closure at lines 144-145:

```swift
    /// The local Git project id of this worktree, including when it has no playbook.
    @ObservationIgnored var projectVMOwner: (String) -> String? = { _ in nil }
    /// The fingerprint of the playbook this worktree's project gives `guest`; nil without one.
    @ObservationIgnored var projectPlaybookFingerprint: (_ worktreeID: String, _ guest: VMGuestOS) -> String? = { _, _ in nil }
    /// A project's name, for its playbooks' `alas_project_name`.
    @ObservationIgnored var projectDisplayName: (String) -> String = { $0 }
    /// Runs playbooks in this manager's VMs and project base drafts.
    let playbookRunner = VMPlaybookRunner()
```

Replace `draftSetup()` (lines 198-206):

```swift
    private func draftSetup(projectID: String, guest: VMGuestOS, draftID: UUID) -> VMFirstBootSetup {
        if let makeDraftSetup { return makeDraftSetup(self) }
        let source = projectBases(guest).draftPlaybookDirectory(projectID: projectID, draftID: draftID)
        let context = VMPlaybookContext(kind: .projectBase, projectName: projectDisplayName(projectID), hasWorktreeShare: false)
        return VMFirstBootSetup(
            manager: self, waitForHelper: { [self] in await waitForSetupHelper(recordID: $0) },
            runPlaybook: { [self] id, playbook in
                guard let client = guestClient(recordID: id) else { throw VMGuestClient.Failure.stopped }
                return try await playbookRunner.run(
                    recordID: id, playbook: playbook, source: source, context: context,
                    in: VMPlaybookGuest(
                        guest: guest, transferHost: projectDraftTransferDirectory(draftID),
                        run: { try await client.run($0, timeoutSeconds: $1) },
                        isRunning: { [weak self] in self?.runningVMs[id] != nil }))
            })
    }
```

`vmSource` and `createFromProjectBaseIfPresent`: replace `let owner = projectVMOwner(worktreeID)` and `owner.projectID` with `let projectID = projectVMOwner(worktreeID)` and `projectID`.

`cloneProjectBase` (630-645): `guard let projectID = projectVMOwner(worktreeID) else { return nil }`, `withProject(projectID)`, and `writeCleanPoint(id, bundle: …, playbookFingerprint: base?.provenance.playbookFingerprint)`.

`takeCleanPoint`, `writeCleanPoint`, `cloneFromTemplate`, `templateToPublish`: rename the `setupScriptHash` parameter and tuple field to `playbookFingerprint` throughout, and construct `VMCleanPoint(createdAt: Date(), playbookFingerprint: …)`.

`matchingTemplate` (1379-1389):

```swift
    private func matchingTemplate(
        worktreeID: String, guest: VMGuestOS, goldenBuild: String, goldenSealedMarker: URL
    ) -> (slot: URL, playbookFingerprint: String)? {
        guard let projectID = projectVMOwner(worktreeID),
              let fingerprint = projectPlaybookFingerprint(worktreeID, guest),
              let sealedAt = Self.sealedAt(goldenSealedMarker) else { return nil }
        let slot = Self.templateSlot(projectID: projectID, guest: guest, root: root)
        guard let template = Self.readTemplate(at: slot), template.projectID == projectID,
              template.matches(goldenBuild: goldenBuild, goldenSealedAt: sealedAt, playbookFingerprint: fingerprint)
        else { return nil }
        return (slot, template.playbookFingerprint)
    }
```

`templateToPublish` (1499-1501): replace `let owner = projectVMOwner(vm.worktree), owner.setupScriptHash != nil` with `let projectID = projectVMOwner(vm.worktree), projectPlaybookFingerprint(vm.worktree, vm.guest) == playbookFingerprint`, and use `projectID` in the `VMTemplate(…)` initializer. That also refuses to publish when the playbook changed while the run was in progress.

`prepareProjectDraft` and `selectProjectDraft` (2631-2690): replace `script: String?` with `playbook: VMPlaybookSnapshot?`, drop the `selectedScript` line, and build:

```swift
                    source = .shared(bundle: golden, provenance: .init(
                        sharedBuild: golden.url.lastPathComponent, sharedSealedAt: sealedAt,
                        playbookFingerprint: playbook?.playbook.fingerprint), playbook: playbook)
```

Error string at 2642: `"Wait for the playbook to finish"`.

`scheduleDraftSetup` (2723-2766):

```swift
        guard let playbook = draft.playbook, draft.setup != .ready, draft.setup != .obsolete,
              retry || draft.setup == .pending else { return nil }
        guard !diskOperations.contains(id), !pausing.contains(id), runningVMs[id] != nil,
              let generation = try registry.read().records.first(where: { $0.id == id })?.bootGeneration else {
            throw VMError(message: "Start the draft before running its playbook")
        }
        …
            var setup = draftSetup(projectID: projectID, guest: guest, draftID: draftID)
            setup.isCurrent = { [weak self] in self?.projectDraftRuns[draftID]?.token == token }
            let result = await setup.executePlaybook(recordID: id, playbook: playbook)
            guard projectDraftRuns[draftID]?.token == token, runningVMs[id] != nil else { return }
            let next: ProjectVMBaseStore.Setup
            switch result {
            case .succeeded: next = .ready
            case .failed(let failure): next = .failed(exitCode: failure.exitCode, summary: failure.summary)
            case .helperUnavailable: next = .failed(exitCode: nil, summary: "The VM's guest helper didn't answer.")
            case .interrupted: return
            }
```

- [ ] **Step 5: AppState.** In `AppState.swift` (383-394):

```swift
    /// The setup run (its project's playbook for the VM's guest, then its clean point) each VM is
    /// in, by registry id. A stop releases it, so a run that outlives its VM publishes nothing into
    /// the VM started after it. Observed so a VM tab shows it.
    var vmSetupRuns: [String: UUID] = [:]
    /// VMs in a setup run; they never idle-pause.
    var vmSetupsRunning: Set<String> { Set(vmSetupRuns.keys) }
    /// VMs whose playbook failed, or couldn't run, by registry id. Cleared once the clean point
    /// is taken.
    var vmSetupFailures: [String: VMSetupFailure] = [:]
    /// VMs whose playbook succeeded but whose clean point wasn't taken, by registry id, with the
    /// playbook's fingerprint, so the next start goes straight to the clean point.
    @ObservationIgnored var vmPlaybookSucceeded: [String: String?] = [:]
```

Rename `vmSetupScriptsRunning` at every call site (`AppState+VMLifecycle.swift:48`, `AppState+ComputerUse.swift:259`, `VirtualMachineTabView.swift:366,454,476,488`, `AppState.swift:2296`). Replace the owner wiring (2297-2301):

```swift
        vmManager.projectVMOwner = { [weak self] worktreeID in
            guard let self, let project = projectAndWorktree(withWorktreeId: worktreeID)?.project,
                  project.host == nil, !project.isFolder else { return nil }
            return project.id
        }
        vmManager.projectPlaybookFingerprint = { [weak self] worktreeID, guest in
            guard let self, let project = projectAndWorktree(withWorktreeId: worktreeID)?.project else { return nil }
            return vmPlaybookSource(for: project, guest: guest).playbook?.fingerprint
        }
        vmManager.projectDisplayName = { [weak self] id in self?.projects.first { $0.id == id }?.name ?? id }
```

In `AppState+VMLifecycle.swift`, replace `vmGuestSetupScript(recordID:)` and `effectiveVMGuestSetupScript(for:)` (57-61, 77-80) with:

```swift
    /// The playbook `project` gives `guest`, read from its primary checkout: it runs once per
    /// project and guest, so it must not vary by worktree. Remote projects and folders have none.
    func vmPlaybookSource(for project: ProjectConfig, guest: VMGuestOS) -> VMPlaybookSource {
        guard project.host == nil, !project.isFolder else { return .none }
        return VMPlaybookResolver.resolve(
            checkout: URL(fileURLWithPath: project.path, isDirectory: true), guest: guest,
            runnerTag: VMPlaybookPins.runnerTag)
    }

    /// The playbook of VM `recordID`'s project for that VM's guest.
    func vmPlaybookSource(recordID: String) -> VMPlaybookSource {
        let vm = VMIdentity.parse(recordID: recordID)
        guard let project = projectAndWorktree(withWorktreeId: vm.worktree)?.project else { return .none }
        return vmPlaybookSource(for: project, guest: vm.guest)
    }
```

`repoVMDefaults(for:)` keeps only `forNewWorktrees` for now (Task 6 reshapes it); make it return `Bool?` and update `effectiveVMForNewWorktrees`.

`runVMSetup` (86-116):

```swift
    func runVMSetup(recordID: String, rerunScript: Bool = false, claimed: UUID? = nil) async {
        guard let run = claimed ?? beginVMSetupRun(recordID) else { return }
        defer { endVMSetupRun(recordID, run) }
        let source = vmPlaybookSource(recordID: recordID)
        if case .invalid(let reason) = source {
            vmSetupFailures[recordID] = VMSetupFailure(exitCode: nil, timedOut: false, summary: reason)
            return
        }
        let playbook = source.playbook
        let succeeded = !rerunScript && vmPlaybookSucceeded[recordID] == playbook?.fingerprint
        vmCleanPointIssues.removeValue(forKey: recordID)
        var setup = makeVMFirstBootSetup()
        setup.isCurrent = { [weak self] in self?.vmSetupRuns[recordID] == run }
        let outcome = await setup.run(recordID: recordID, playbook: playbook, alreadySucceeded: succeeded)
        guard vmSetupRuns[recordID] == run else { return }
        switch outcome {
        case .cleanPointTaken:
            vmCleanPointTaken(recordID: recordID)
        case .notRestarted(let message):
            vmCleanPointTaken(recordID: recordID)
            vmCleanPointIssues[recordID] = .notRestarted(message)
        case .playbookFailed(let failure):
            vmSetupFailures[recordID] = failure
        case .interrupted:
            break
        case .cleanPointFailed(let message):
            vmLogger.error("Taking the clean point of VM \(recordID, privacy: .public) failed: \(message, privacy: .public)")
            vmSetupFailures.removeValue(forKey: recordID)
            vmPlaybookSucceeded.updateValue(playbook?.fingerprint, forKey: recordID)
            vmCleanPointIssues[recordID] = .notSaved(message)
        }
    }
```

Keep the `rerunScript:` label: the tab's "Run again" calls it. `saveVMCleanPoint(recordID:playbookFingerprint:)` uses `vmPlaybookSucceeded[recordID] ?? playbookFingerprint`. `vmCleanPointTaken` clears `vmPlaybookSucceeded`.

Replace `makeVMFirstBootSetup` and `runVMSetupScript`:

```swift
    private func makeVMFirstBootSetup() -> VMFirstBootSetup {
        VMFirstBootSetup(
            manager: vmManager,
            waitForHelper: { [vmManager] in await vmManager.waitForSetupHelper(recordID: $0) },
            runPlaybook: { [weak self] recordID, playbook in
                guard let self else { throw VMGuestClient.Failure.stopped }
                return try await runVMPlaybook(playbook, recordID: recordID)
            }
        )
    }

    /// Runs the playbook like `vm_run` runs a command: registered in `vmRuns`, so a takeover
    /// cancels it, and then it counts as interrupted rather than failed.
    private func runVMPlaybook(_ playbook: VMPlaybook, recordID: String) async throws -> VMPlaybookResult {
        let vm = VMIdentity.parse(recordID: recordID)
        guard !vmTakenOver.contains(recordID) else { throw VMFirstBootSetup.TakenOver() }
        guard let client = vmManager.guestClient(for: vm.worktree, guest: vm.guest),
              let project = projectAndWorktree(withWorktreeId: vm.worktree)?.project else {
            throw VMGuestClient.Failure.stopped
        }
        let guest = VMPlaybookGuest(
            guest: vm.guest, transferHost: vmManager.transferDirectory(forWorktree: vm.worktree, guest: vm.guest),
            run: { try await client.run($0, timeoutSeconds: $1) },
            isRunning: { [vmManager] in vmManager.runningVMs[recordID] != nil })
        let source = URL(fileURLWithPath: project.path, isDirectory: true)
            .appendingPathComponent(VMPlaybookResolver.relativeDirectory, isDirectory: true)
        let context = VMPlaybookContext(kind: .worktree, projectName: project.name, hasWorktreeShare: true)
        let run = Task { [vmManager] in
            try await vmManager.playbookRunner.run(
                recordID: recordID, playbook: playbook, source: source, context: context, in: guest)
        }
        vmPlaybookRuns[recordID] = run
        defer { if vmPlaybookRuns[recordID] == run { vmPlaybookRuns[recordID] = nil } }
        let result = await run.result
        if vmTakenOver.contains(recordID) { throw VMFirstBootSetup.TakenOver() }
        return try result.get()
    }

    /// The VM tab's "Stop": ends the playbook run without a takeover, so it counts as interrupted.
    func stopVMPlaybook(recordID: String) {
        vmPlaybookRuns[recordID]?.cancel()
    }
```

`vmRuns` holds `Task<VMGuestRunResult, any Error>` (`AppState.swift:375`), so a playbook run gets its own slot. Add next to it in `AppState.swift`:

```swift
    /// The playbook run of each VM in a setup run, by registry id. A takeover or "Stop" cancels it.
    @ObservationIgnored var vmPlaybookRuns: [String: Task<VMPlaybookResult, any Error>] = [:]
```

In `takeOverVM(recordID:)` (`AppState+ComputerUse.swift:537`), after the `vmRuns` loop: `vmPlaybookRuns[recordID]?.cancel()`.

`VMComputerUseRoute.swift:36` and `VMComputerUseRouteTests.swift:270`: `"computer_vm_starting: This worktree's VM is still being provisioned. Try again in a moment."`

- [ ] **Step 6: Update the manager tests.** In `WorktreeVMManagerTests.swift`:
  - `SetupScriptRuns` → `PlaybookRuns` with `var runs: [(playbook: VMPlaybook, hadCleanPoint: Bool)]`, `var exitCode: Int32? = 0`, `var stopsVM = false`.
  - `makeFirstBootSetup` uses `runPlaybook: { recordID, playbook in … return VMPlaybookResult(exitCode: runs.exitCode, timedOut: runs.exitCode == nil, summary: nil) }`.
  - `private static let playbook = VMPlaybook(entry: "macos.yml", files: ["macos.yml"], fingerprint: "f1")` replaces `setupScript`. Replace `manager.projectVMOwner = { _ in (project, VMCleanPoint.scriptHash(…)) }` with `manager.projectVMOwner = { _ in project }; manager.projectPlaybookFingerprint = { _, _ in Self.playbook.fingerprint }`.
  - `.run(recordID:script:scriptSucceeded:)` → `.run(recordID:playbook:alreadySucceeded:)`; `setupScriptHash` → `playbookFingerprint` in expectations. Drop the `timeout == 600` assertion: the 600-second cap is gone.
  - `rerunningTheSetupScriptPublishesNothing`: rename to `rerunningThePlaybookPublishesNothing`, and set a different fingerprint (`"f2"`) where it set `"brew install fd"`.
  - `prepareDraft(_:guest:script:)` → `prepareDraft(_:guest:playbook:)` taking `VMPlaybookSnapshot?`. Add a helper that writes `macos.yml` into a temp source directory and returns `VMPlaybookSnapshot(source:playbook:)`.
  - `failedDraftOnlyRetriesItsCapturedScript` → `failedDraftOnlyRetriesItsCapturedPlaybook`: prepare with fingerprint `"old"`, re-prepare with `"new"`, and expect `runs.runs.map(\.playbook.fingerprint) == ["old", "old"]`. Do the same for `retryingFailedDraftRunsItsScriptAfterTakingASlot`, renamed to `…ItsPlaybook…`.
  - `seedProjectBase`: `.shared(bundle: golden, provenance: .init(sharedBuild: "25A1", sharedSealedAt: .now, playbookFingerprint: nil), playbook: nil)`.

- [ ] **Step 7: Build and run the affected suites**

Run: `swift test --package-path Packages/AlasCore --filter VMLifecycleTests`, then
`xcodebuild … -only-testing AlasTests/WorktreeVMManagerTests -only-testing AlasTests/ProjectVMBaseStoreTests -only-testing AlasTests/VMComputerUseRouteTests -only-testing AlasTests/VMPlaybookRunnerTests test`
Expected: PASS. Check the `Test run with N tests in M suites` line names 4 suites. The UI files still reference removed symbols until Task 6. Fix those call sites in this step only as far as needed to compile, and let Task 6 own the UI wording and behavior:
  - `VirtualMachineTabView.swift:401-402`: pass `false` for `newSetupScript`.
  - `:489`: `VMTabScreen.setupFailureMessage(exitCode: failure.exitCode)`.
  - `:725`: `record.cleanPoint?.playbookFingerprint`.
  - `ProjectVMBaseWindow.swift:186`: `case .failed(let exitCode, _)`.
  - `:295`: `playbook: nil`.
  - `:382`: compare against `nil`.
  - `DesignCaptureVM.swift`: no change yet.

- [ ] **Step 8: Commit**

`feat(vm)!: provision worktree VMs and project bases with per-guest playbooks`

Body: `- Replace the guest setup script hash with each guest's playbook fingerprint in clean points, templates and project bases.` and `- Clean points and templates from before carry no fingerprint and never match; script drafts that hadn't finished become obsolete.`

### Task 6: VM tab, base window and project settings; remove the script

**Files:**
- Modify: `Alas/Sources/VM/VMTabScreen.swift:131-145`
- Modify: `Alas/Sources/VM/VirtualMachineTabView.swift:135-160,360-500,700-735`
- Modify: `Alas/Sources/VM/ProjectVMBaseWindow.swift:48-56,180-200,289-300,358-395`
- Modify: `Alas/Sources/Dialogs/NewProjectDialog.swift:125-130,1040-1085,1495-1505,1800-1812`
- Modify: `Alas/Sources/App/AppState+VMLifecycle.swift:63-80` (`repoVMDefaults`)
- Modify: `Alas/Sources/App/DesignCaptureVM.swift:195-200`
- Modify: `Packages/AlasCore/Sources/AlasModel/Persistence/RepoConfig.swift:29-30`, `RepoConfigStore.swift:150-167`, `ProjectConfig.swift:223-225`, `Packages/AlasCore/Sources/AlasIntegrations/Projects/ProjectsManager.swift:396-412`
- Modify: `README.md` (Worktree VMs), `CHANGELOG.md`, `docs/manual-test.md`
- Test: `AlasTests/VMTabScreenTests.swift:142-155`, `AlasTests/ProjectsManagerTests.swift:1245-1266`

**Interfaces:**
- Consumes: Task 5's `AppState.vmPlaybookSource(for:guest:)`, `vmSetupFailures`, `VMPlaybookRunner.progress`, `ProjectVMBaseStore.Setup`.
- Produces:
  - `VMTabScreen.offersNewPlaybook(cleanPoint: VMCleanPoint?, projectFingerprint: String?) -> Bool`
  - `VMTabScreen.setupFailureMessage(_ failure: VMSetupFailure) -> String`
  - `ProjectsManager.setVMSettings(projectId:forNewWorktrees:repoForNewWorktrees:)`
  - `ProjectsManager.dismissLegacyVMGuestSetupScript(projectId:)`
  - `AppState.repoVMDefaults(for:) -> (forNewWorktrees: Bool?, hasLegacyScript: Bool)`

- [ ] **Step 1: Write the failing tests.** Replace the `aChangedScriptIsOffered` test in `VMTabScreenTests.swift`:

```swift
    /// "Run the new playbook" shows once the project's playbook differs from the clean point's.
    @Test(arguments: [
        (nil, "f1", false),
        (VMCleanPoint(createdAt: savedAt, playbookFingerprint: "f1"), "f1", false),
        (VMCleanPoint(createdAt: savedAt, playbookFingerprint: "f1"), "f2", true),
        (VMCleanPoint(createdAt: savedAt), "f1", true),
        (VMCleanPoint(createdAt: savedAt, playbookFingerprint: "f1"), nil, false),
    ] as [(VMCleanPoint?, String?, Bool)])
    func aChangedPlaybookIsOffered(_ cleanPoint: VMCleanPoint?, _ fingerprint: String?, _ offered: Bool) {
        #expect(VMTabScreen.offersNewPlaybook(cleanPoint: cleanPoint, projectFingerprint: fingerprint) == offered)
    }

    @Test(arguments: [
        (VMSetupFailure(exitCode: 2, timedOut: false, summary: "fatal: [localhost]: FAILED! => {}"),
         "The playbook failed (exit 2): fatal: [localhost]: FAILED! => {}"),
        (VMSetupFailure(exitCode: nil, timedOut: true, summary: nil), "The playbook didn't finish within 2 hours."),
        (VMSetupFailure(exitCode: nil, timedOut: false, summary: ".alas/vm/ has more than 2000 files."),
         "The playbook couldn't run: .alas/vm/ has more than 2000 files."),
    ])
    func aSetupFailureSaysWhatWentWrong(_ failure: VMSetupFailure, _ expected: String) {
        #expect(VMTabScreen.setupFailureMessage(failure) == expected)
    }
```

Replace `vmSettingsStoreOnlyOverridesOfTheRepoDefaults` in `ProjectsManagerTests.swift`:

```swift
    @Test(arguments: [
        (true, nil, true as Bool?), (false, nil, nil), (true, true, nil), (false, true, false),
    ] as [(Bool, Bool?, Bool?)])
    func vmSettingsStoreOnlyOverridesOfTheRepoDefault(_ toggle: Bool, _ repo: Bool?, _ stored: Bool?) {
        let manager = ProjectsManager(persistedProjects: [
            ProjectConfig(id: "p", name: "R", path: "/tmp/r", color: "#fff", addedAt: .distantPast),
        ])
        manager.setVMSettings(projectId: "p", forNewWorktrees: toggle, repoForNewWorktrees: repo)
        #expect(manager.projects[0].vmForNewWorktrees == stored)
    }
```

- [ ] **Step 2: Run to verify failure**

Run: `xcodebuild … -only-testing AlasTests/VMTabScreenTests -only-testing AlasTests/ProjectsManagerTests test`
Expected: build failure on `offersNewPlaybook` and on the `setVMSettings` signature.

- [ ] **Step 3: Implement the pure pieces.** `VMTabScreen.swift`:

```swift
extension VMTabScreen {
    /// Whether to offer "Run the new playbook": the project has one for this guest, and it isn't
    /// the one the clean point was taken after.
    static func offersNewPlaybook(cleanPoint: VMCleanPoint?, projectFingerprint: String?) -> Bool {
        guard let cleanPoint, let projectFingerprint else { return false }
        return cleanPoint.playbookFingerprint != projectFingerprint
    }

    static func setupFailureMessage(_ failure: VMSetupFailure) -> String {
        if failure.timedOut { return "The playbook didn't finish within 2 hours." }
        guard let code = failure.exitCode else {
            return "The playbook couldn't run: \(failure.summary ?? "it didn't start.")"
        }
        return "The playbook failed (exit \(code))" + (failure.summary.map { ": \($0)" } ?? ".")
    }
}
```

`ProjectsManager.swift` (396-412):

```swift
    /// Sets whether new worktrees get a macOS VM. Stores only what differs from the repo's
    /// `.alas/config.json`, so a later change to the repo still reaches a project the user never
    /// overrode. Callers persist via `AppState.saveProjects()`.
    public func setVMSettings(projectId: String, forNewWorktrees: Bool, repoForNewWorktrees: Bool? = nil) {
        guard let idx = projects.firstIndex(where: { $0.id == projectId }) else { return }
        projects[idx].vmForNewWorktrees = forNewWorktrees == (repoForNewWorktrees ?? false) ? nil : forNewWorktrees
    }

    /// Forgets the per-user guest setup script once the user has moved it to a playbook.
    public func dismissLegacyVMGuestSetupScript(projectId: String) {
        guard let idx = projects.firstIndex(where: { $0.id == projectId }) else { return }
        projects[idx].vmGuestSetupScript = nil
    }
```

`ProjectConfig.swift:223-225` doc comment: `/// A guest setup script from before playbooks. Never run; kept only so project settings can show it until the user dismisses it.`

Delete `RepoConfig.vmSetupScriptPath`, `RepoConfigStore.maxVMSetupScriptBytes`, and `RepoConfigStore.vmSetupScript(checkout:)`. `repoVMDefaults(for:)`:

```swift
    /// The repo's `.alas/` VM defaults, read from the primary checkout. `hasLegacyScript` is
    /// whether it still has a `.alas/vm-setup.sh`, which Alas no longer runs.
    func repoVMDefaults(for project: ProjectConfig) -> (forNewWorktrees: Bool?, hasLegacyScript: Bool) {
        guard project.host == nil else { return (nil, false) }
        let checkout = URL(fileURLWithPath: project.path, isDirectory: true)
        let legacy = checkout.appendingPathComponent(".alas/vm-setup.sh").path
        return (repoConfig(worktreeRoot: checkout)?.vmForNewWorktrees, FileManager.default.fileExists(atPath: legacy))
    }
```

- [ ] **Step 4: Run the Step 2 command.** Expected: PASS.

- [ ] **Step 5: VM tab.** In `VirtualMachineTabView.swift`:
  - Add `@State private var projectFingerprint: String?`. Set it in `refresh()` from `state.vmPlaybookSource(recordID: recordID).playbook?.fingerprint`. The resolver reads the tree, so it never runs in `body`.
  - Line 401: `newSetupScript: !record.fromProjectBase && VMTabScreen.offersNewPlaybook(cleanPoint: record.cleanPoint, projectFingerprint: projectFingerprint)`.
  - The button at 470: `"Run the new playbook"`. The note at 366: `"running its playbook"`.
  - Lines 144-146: `setupFailureCallout(failure)` with `VMTabScreen.setupFailureMessage(failure)`. Keep the "Run again" and "Skip and save clean point" actions. The message carries the fatal lines; the full log stays in the transfer folder until the next run.
  - Add a progress callout above the failure callout, shown while `vms.playbookRunner.progress[recordID]` exists:

```swift
            if let progress = vms.playbookRunner.progress[recordID] {
                VMCallout(
                    tone: .info, title: "Running the playbook",
                    message: progress.step.map { "\($0) · started \(progress.startedAt.formatted(date: .omitted, time: .shortened))" }
                        ?? "Starting…"
                ) {} actions: {
                    AlasButton(title: "Show log", compact: true) { NSWorkspace.shared.open(progress.log) }
                    AlasButton(title: "Stop", compact: true) { state.stopVMPlaybook(recordID: recordID) }
                }
            }
```

  The log lives in the VM's transfer folder, outside any worktree, so it opens with the default app for `.log` files rather than `AppState.openFile`, which only takes worktree-relative paths. `stopVMPlaybook(recordID:)` is defined in Task 5.
  - `saveCleanPoint()` at 725: `let fingerprint = record.cleanPoint?.playbookFingerprint` and `state.saveVMCleanPoint(recordID: recordID, playbookFingerprint: fingerprint)`.

- [ ] **Step 6: Base window.** In `ProjectVMBaseWindow.swift`:
  - `message(guest:)` `.rebuild`: `"Use the current \(image) and this project's \(kind) playbook. The saved base stays in use until you save the new draft."`
  - `prepareDraft` (293-300):

```swift
        guard let project else { return }
        let playbook: VMPlaybookSnapshot?
        switch state.vmPlaybookSource(for: project, guest: guest) {
        case .none: playbook = nil
        case .invalid(let reason):
            errorMessage = reason
            return
        case .playbook(let resolved):
            playbook = VMPlaybookSnapshot(
                source: URL(fileURLWithPath: project.path, isDirectory: true)
                    .appendingPathComponent(VMPlaybookResolver.relativeDirectory, isDirectory: true),
                playbook: resolved)
        }
        switch try await vms.prepareProjectDraft(projectID: projectID, guest: guest, playbook: playbook, mode: mode) {
```

  - Draft callouts (184-197): the running callout title becomes `"Running the playbook"`. Its message is the runner's current step for `recordID` (`vms.playbookRunner.progress[recordID]?.step ?? "Save is available after it succeeds."`), and it has a "Show log" action as in the tab. For `.failed(let exitCode, let summary)`, use the message `VMTabScreen.setupFailureMessage(VMSetupFailure(exitCode: exitCode, timedOut: false, summary: summary)) + " Retry runs the same playbook on this disk without undoing its previous changes."` For `.obsolete`, use `VMCallout(title: "Prepared with a guest setup script", message: "Alas no longer runs guest setup scripts. Discard this draft and prepare a new one.")` with no Retry.
  - `ProjectVMBaseStatusText` (358-395): add `let playbook: VMPlaybookSource` (the dialog passes it, see Step 7). Replace the script lines:

```swift
                    Text("New \(kind) VMs and Reset from scratch use this base without running the playbook.")
                    …
                    if let fingerprint = playbook.playbook?.fingerprint, fingerprint != base.provenance.playbookFingerprint {
                        Text(base.provenance.playbookFingerprint == nil
                             ? "This base was prepared before the \(kind) playbook."
                             : "The \(kind) playbook has changed since this base was prepared.")
                    }
                } else {
                    Text("New \(kind) VMs use the default base and the \(kind) playbook.")
                }
```

- [ ] **Step 7: Project settings.** In `NewProjectDialog.swift`:
  - Delete `@State vmGuestSetupScript` and the "Guest setup script" editor block (1066-1077 on the branch). Change `vmRepoDefaults` to `(forNewWorktrees: Bool?, hasLegacyScript: Bool) = (nil, false)`. Add `@State private var vmPlaybooks: [VMGuestOS: VMPlaybookSource] = [:]` and `@State private var legacyScript: String?`.
  - Where the dialog loads (1500-1502):

```swift
            vmRepoDefaults = state.repoVMDefaults(for: project)
            vmPlaybooks = [.macOS: state.vmPlaybookSource(for: project, guest: .macOS),
                           .linux: state.vmPlaybookSource(for: project, guest: .linux)]
            legacyScript = project.vmGuestSetupScript
```

  - Inside the existing per-guest `ForEach` (from `nacho/linux-base`), above `ProjectVMBaseStatusText`, add a playbook line and pass `playbook: vmPlaybooks[guest] ?? .none` to the status text:

```swift
                            Text(Self.playbookLine(vmPlaybooks[guest] ?? .none, guest: guest))
                                .font(scale.metaFont)
                                .foregroundColor(theme.color("fg-muted"))
```

```swift
    static func playbookLine(_ source: VMPlaybookSource, guest: VMGuestOS) -> String {
        let kind = guest == .linux ? "Linux" : "macOS"
        switch source {
        case .none:
            return "\(kind) playbook: none. Add .alas/vm/\(guest.wireName).yml to provision new \(kind) VMs."
        case .invalid(let reason):
            return "\(kind) playbook can't run: \(reason)"
        case .playbook(let playbook):
            let mine = playbook.entry.hasSuffix(".local.yml") ? " (only you)" : ""
            return "\(kind) playbook: .alas/vm/\(playbook.entry)\(mine) · \(playbook.files.count) files"
        }
    }
```

  - Below the `ForEach`, the notices:

```swift
                if let legacyScript {
                    VMCallout(
                        title: "Alas no longer runs your guest setup script",
                        message: "Move it into .alas/vm/macos.local.yml or linux.local.yml, for example as an ansible.builtin.script task."
                    ) {} actions: {
                        AlasButton(title: "Copy script", compact: true) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(legacyScript, forType: .string)
                        }
                        AlasButton(title: "Dismiss", compact: true) {
                            state.projectsManager.dismissLegacyVMGuestSetupScript(projectId: original.id)
                            state.saveProjects()
                            self.legacyScript = nil
                        }
                    }
                }
                if vmRepoDefaults.hasLegacyScript {
                    Text("This repo's .alas/vm-setup.sh is ignored. Alas runs .alas/vm/macos.yml and linux.yml instead.")
                        .font(scale.metaFont)
                        .foregroundColor(theme.color("fg-muted"))
                }
```

  - The save call (1806-1810): `state.projectsManager.setVMSettings(projectId: project.id, forNewWorktrees: vmForNewWorktrees, repoForNewWorktrees: vmRepoDefaults.forNewWorktrees)`.
  - `DesignCaptureVM.swift`: the `"running: setup script failed"` cell becomes `"running: playbook failed"`, using `VMTabScreen.setupFailureMessage(VMSetupFailure(exitCode: 2, timedOut: false, summary: "fatal: [localhost]: FAILED! => {\"msg\": \"No package matching 'jqq' is available\"}"))`.

- [ ] **Step 8: Docs.** README "Worktree VMs": replace the `.alas/vm-setup.sh` bullet and the paragraph after it with:

````markdown
- **`.alas/vm/macos.yml`** and **`.alas/vm/linux.yml`** are Ansible playbooks Alas
  runs inside a new VM of that guest before taking its clean point. Either may be
  missing. Shared roles and files can live next to them. `macos.local.yml` and
  `linux.local.yml` replace the committed playbook for you alone; add them to
  `.gitignore`. A `requirements.yml` installs Ansible Galaxy collections first.

Alas reads them from the project's main checkout, copies them into the VM, and runs
`ansible-playbook` there against `localhost` with a pinned Python and ansible-core,
so the host needs neither. The VM tab shows the current task and the log. A
changed playbook gets its own template and marks saved bases as out of date;
editing `linux.yml` leaves macOS VMs alone.

```yaml
# .alas/vm/linux.yml
- hosts: localhost
  tasks:
    - name: Install jq
      become: true
      ansible.builtin.apt: { name: jq, update_cache: true }
```

```yaml
# .alas/vm/macos.yml (Homebrew installs as the alas user; its installer asks sudo for the password)
- hosts: localhost
  tasks:
    - name: Install Homebrew
      ansible.builtin.shell: |
        echo "{{ ansible_become_password }}" | sudo -S -v
        NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
      args: { creates: /opt/homebrew/bin/brew }
    - name: Install jq
      community.general.homebrew: { name: jq }
```

Playbooks see `alas_guest_os` (`macos` or `linux`), `alas_context` (`worktree` or
`project_base`), `alas_transfer_dir`, `alas_project_name`, and, in worktree VMs,
`alas_worktree_dir`. Alas no longer runs `.alas/vm-setup.sh` or a guest setup
script from project settings.
````

The macOS example uses `community.general`, so note right after it: "The macOS example needs `community.general`: list it in `.alas/vm/requirements.yml` (`collections: [{ name: community.general }]`)." Replace "guest setup script" with "playbook" in the project base paragraph.

CHANGELOG (Unreleased, features): `- **Playbooks for worktree VMs.** New macOS and Linux worktree VMs and project bases are provisioned with \`.alas/vm/macos.yml\` and \`.alas/vm/linux.yml\`, Ansible playbooks Alas runs inside the VM with a pinned Python and ansible-core. The VM tab shows the current task and log, and runs can last up to two hours. \`.alas/vm-setup.sh\` and the guest setup script in project settings are no longer run; project settings shows your old script so you can move it.`

`docs/manual-test.md`: add a section "Worktree VM playbooks". Cover these steps against a scratch repo that has the README's two example playbooks:
  - New macOS and Linux VMs reach their clean point and have `jq`.
  - The VM tab shows "Install jq" while it runs.
  - "Stop" during the Python install leaves the VM running without a clean point, and the next start provisions again.
  - A task changed to `jqq` fails with the fatal line in the callout.
  - A second worktree's VM clones the template without running.
  - Editing `linux.yml` re-provisions only the next Linux VM.
  - "Customize Linux base…" runs the playbook in the draft without a worktree share.
  - A project with an old per-user script shows the notice, and Dismiss clears it.

- [ ] **Step 9: Build and run**

Run: `swift test --package-path Packages/AlasCore`, then
`xcodebuild … -only-testing AlasTests/VMTabScreenTests -only-testing AlasTests/ProjectsManagerTests -only-testing AlasTests/WorktreeVMManagerTests -only-testing AlasTests/ProjectVMBaseStoreTests test`
Expected: PASS. Then `rg -n "setupScript|SetupScript|vm-setup|scriptHash" Alas Packages AlasTests`. Expected: only the `vmGuestSetupScript` model field and its notice, the `.alas/vm-setup.sh` existence check, and the `rerunScript:` parameter label.

- [ ] **Step 10: Commit**

`feat(vm): show playbook progress and status, and stop running guest setup scripts`

---

## Phase 2: sign-in steps

### Task 7: Declare sign-in steps in `.alas/config.json`

**Files:**
- Create: `Packages/AlasCore/Sources/AlasModel/Persistence/VMSignInStep.swift`
- Modify: `Packages/AlasCore/Sources/AlasModel/Persistence/RepoConfig.swift`
- Test: `AlasTests/Persistence/RepoConfigTests.swift`

**Interfaces:**
- Produces: `public struct VMSignInStep: Equatable, Sendable { id, title: String; check, instructions: String? }`, `public struct VMSignInSteps: Equatable, Sendable { macOS: [VMSignInStep]; linux: [VMSignInStep]; isEmpty }`, `RepoConfig.vmSignIn: VMSignInSteps`.

- [ ] **Step 1: Write the failing test** (in `RepoConfigTests`)

```swift
    /// A bad step drops only itself: missing id or title, a repeated id, or the wrong type.
    @Test func decodesSignInStepsAndDropsBadOnes() throws {
        let json = #"""
            {"version":1,"vmSignIn":{
              "macos":[
                {"id":" github ","title":"GitHub CLI","check":"gh auth status","instructions":"Run gh auth login."},
                {"id":"xcode","title":"Apple Account in Xcode","check":"  "},
                {"id":"github","title":"Duplicate"},
                {"title":"No id"},
                {"id":"bad","title":7}
              ],
              "linux":"not a list"}}
            """#
        let config = try #require(RepoConfig(jsonData: Data(json.utf8)))
        #expect(config.vmSignIn.macOS == [
            VMSignInStep(id: "github", title: "GitHub CLI", check: "gh auth status", instructions: "Run gh auth login."),
            VMSignInStep(id: "xcode", title: "Apple Account in Xcode", check: nil, instructions: nil),
        ])
        #expect(config.vmSignIn.linux.isEmpty)
        #expect(!config.isEmpty)
    }
```

- [ ] **Step 2: Run to verify failure**

Run: `xcodebuild … -only-testing AlasTests/RepoConfigTests test`
Expected: build failure, no `vmSignIn` member.

- [ ] **Step 3: Implement.** `VMSignInStep.swift`:

```swift
import Foundation

/// A step a person completes in each worktree VM after its clean point: signing in to a CLI,
/// an Apple Account, an SSO provider. Declared per guest in `.alas/config.json` under `vmSignIn`.
public struct VMSignInStep: Equatable, Sendable {
    public var id: String
    public var title: String
    /// Run in the guest's shell; exit 0 means done. Nil: the person marks it done.
    public var check: String?
    public var instructions: String?

    public init(id: String, title: String, check: String? = nil, instructions: String? = nil) {
        self.id = id
        self.title = title
        self.check = check
        self.instructions = instructions
    }
}

public struct VMSignInSteps: Equatable, Sendable {
    public var macOS: [VMSignInStep]
    public var linux: [VMSignInStep]

    public init(macOS: [VMSignInStep] = [], linux: [VMSignInStep] = []) {
        self.macOS = macOS
        self.linux = linux
    }

    public var isEmpty: Bool { macOS.isEmpty && linux.isEmpty }
}
```

In `RepoConfig.swift`: add `public var vmSignIn = VMSignInSteps()`, the `vmSignIn` coding key, `&& vmSignIn.isEmpty` in `isEmpty`, and in `init?(jsonData:)` after `vmForNewWorktrees`:

```swift
        vmSignIn = (try? raw.container.decodeIfPresent(RawSignIn.self, forKey: .vmSignIn))?.steps ?? VMSignInSteps()
```

with the private decoding types:

```swift
    private struct RawStep: Decodable {
        var id: String
        var title: String
        var check: String?
        var instructions: String?
    }

    private struct TolerantStep: Decodable {
        let step: RawStep?
        init(from decoder: Decoder) throws { step = try? RawStep(from: decoder) }
    }

    /// Each guest's list decodes on its own, so a bad `linux` keeps `macos`.
    private struct RawSignIn: Decodable {
        let steps: VMSignInSteps
        private enum Keys: String, CodingKey { case macos, linux }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            func list(_ key: Keys) -> [VMSignInStep] {
                let entries = (try? c.decodeIfPresent([TolerantStep].self, forKey: key)) ?? nil
                var seen = Set<String>()
                return (entries ?? []).compactMap { entry in
                    guard let raw = entry.step else { return nil }
                    func trimmed(_ value: String?) -> String? {
                        value.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
                    }
                    guard let id = trimmed(raw.id), let title = trimmed(raw.title), seen.insert(id).inserted else { return nil }
                    return VMSignInStep(id: id, title: title, check: trimmed(raw.check), instructions: trimmed(raw.instructions))
                }
            }
            steps = VMSignInSteps(macOS: list(.macos), linux: list(.linux))
        }
    }
```

- [ ] **Step 4: Run to verify pass.** Same command. Expected: PASS.

- [ ] **Step 5: Commit**

`feat(vm): declare worktree VM sign-in steps in .alas/config.json`

### Task 8: Decide a VM's sign-in state

**Files:**
- Create: `Packages/AlasCore/Sources/AlasPlatform/VM/VMSignInState.swift`
- Test: `Packages/AlasCore/Tests/AlasCoreTests/VMSignInStateTests.swift`

**Interfaces:**
- Consumes: `VMSignInStep`, `VMSignInSteps` (Task 7).
- Produces: `public enum VMSignInCheck { passed, failed, timedOut }`, `public struct VMSignInPending { step; checkTimedOut }`, `public enum VMSignInState { ready, checking, waiting([VMSignInPending]); static func evaluate(steps:checks:confirmed:) }`, `extension VMSignInSteps { func steps(for: VMGuestOS) }`.

- [ ] **Step 1: Write the failing test**

```swift
import AlasModel
import Testing
@testable import AlasPlatform

@Suite struct VMSignInStateTests {
    static let gh = VMSignInStep(id: "gh", title: "GitHub CLI", check: "gh auth status")
    static let xcode = VMSignInStep(id: "xcode", title: "Apple Account in Xcode")

    @Test(arguments: [
        ([:], Set<String>(), VMSignInState.checking),
        (["gh": .passed], [], .waiting([VMSignInPending(step: xcode, checkTimedOut: false)])),
        (["gh": .timedOut], ["xcode"], .waiting([VMSignInPending(step: gh, checkTimedOut: true)])),
        (["gh": .failed], [], .waiting([VMSignInPending(step: gh, checkTimedOut: false),
                                        VMSignInPending(step: xcode, checkTimedOut: false)])),
        (["gh": .passed], ["xcode"], .ready),
    ] as [([String: VMSignInCheck], Set<String>, VMSignInState)])
    func aVMIsReadyOnceEveryStepIsDone(
        _ checks: [String: VMSignInCheck], _ confirmed: Set<String>, _ expected: VMSignInState
    ) {
        #expect(VMSignInState.evaluate(steps: [Self.gh, Self.xcode], checks: checks, confirmed: confirmed) == expected)
    }

    /// A step removed from the config no longer holds the VM back, even if it was never done.
    @Test func onlyDeclaredStepsCount() {
        #expect(VMSignInState.evaluate(steps: [], checks: ["gh": .failed], confirmed: []) == .ready)
    }
}
```

- [ ] **Step 2: Run to verify failure**

Run: `swift test --package-path Packages/AlasCore --filter VMSignInStateTests`
Expected: build failure.

- [ ] **Step 3: Implement**

```swift
import AlasModel

public enum VMSignInCheck: Equatable, Sendable { case passed, failed, timedOut }

public struct VMSignInPending: Equatable, Sendable {
    public var step: VMSignInStep
    public var checkTimedOut: Bool

    public init(step: VMSignInStep, checkTimedOut: Bool) {
        self.step = step
        self.checkTimedOut = checkTimedOut
    }
}

/// Whether a worktree VM's person-only steps are done. Evaluated from the steps the config
/// declares now, so removing a step releases the VM.
public enum VMSignInState: Equatable, Sendable {
    case ready
    /// A step's check hasn't answered yet.
    case checking
    /// Steps still to do, in declared order.
    case waiting([VMSignInPending])

    public static func evaluate(
        steps: [VMSignInStep], checks: [String: VMSignInCheck], confirmed: Set<String>
    ) -> VMSignInState {
        var pending: [VMSignInPending] = []
        for step in steps {
            guard step.check != nil else {
                if !confirmed.contains(step.id) { pending.append(VMSignInPending(step: step, checkTimedOut: false)) }
                continue
            }
            switch checks[step.id] {
            case nil: return .checking
            case .passed: continue
            case .failed: pending.append(VMSignInPending(step: step, checkTimedOut: false))
            case .timedOut: pending.append(VMSignInPending(step: step, checkTimedOut: true))
            }
        }
        return pending.isEmpty ? .ready : .waiting(pending)
    }
}

extension VMSignInSteps {
    public func steps(for guest: VMGuestOS) -> [VMSignInStep] {
        guest == .macOS ? macOS : linux
    }
}
```

- [ ] **Step 4: Run to verify pass.** Expected: PASS.

- [ ] **Step 5: Commit**

`feat(vm): decide whether a worktree VM's sign-in steps are done`

### Task 9: Run sign-in checks and hand the VM to the user

**Files:**
- Create: `Alas/Sources/App/AppState+VMSignIn.swift`
- Modify: `Alas/Sources/VM/WorktreeVMManager.swift` (confirmations file; `restoreCleanPoint` 1572-1598)
- Modify: `Alas/Sources/App/AppState.swift` (state, near 383-396)
- Modify: `Alas/Sources/App/AppState+VMLifecycle.swift:42-55` (`vmStarted`), `forgetVMSetup`
- Modify: `Alas/Sources/VM/VirtualMachineTabView.swift` (checklist callout)
- Modify: `Alas/Sources/VM/VMComputerUseRoute.swift:151-230` (`statusReply` `signIn`)
- Modify: `Alas/Sources/App/AppState+ComputerUse.swift:446-470` (`vmStatus`)
- Modify: `Packages/AlasCore/Sources/AlasAgentKit/Harness/NotificationService.swift`
- Modify: `Alas/Sources/VM/ProjectVMBaseWindow.swift` (one line of copy), `README.md`, `CHANGELOG.md`, `docs/manual-test.md`
- Test: `AlasTests/WorktreeVMManagerTests.swift`, `AlasTests/VMComputerUseRouteTests.swift`

**Interfaces:**
- Consumes: `RepoConfig.vmSignIn`, `VMSignInState.evaluate` (Tasks 7-8).
- Produces:
  - `WorktreeVMManager.signInConfirmations(recordID:) -> Set<String>`, `confirmSignIn(recordID:stepID:) throws`
  - `AppState.vmSignIn: [String: VMSignInState]`, `refreshVMSignIn(recordID:) async`, `confirmVMSignIn(recordID:stepID:)`
  - `VMComputerUseRoute.statusReply(route:helper:transferHostPath:userDriving:signIn:)`
  - `NotificationService.notifyVMSignIn(title:body:projectId:worktreeId:)`

Decision recorded here: "flags the worktree for attention" (spec) is implemented as the notification, whose click selects the worktree, plus the VM tab callout. A new `AttentionKind` would have to ship through the remote wire protocol (`RemoteAttentionRequest`) to every client. Raise that separately if wanted.

- [ ] **Step 1: Write the failing tests.** In `WorktreeVMManagerTests.swift`, after `resetToCleanStopsTheVMAndSwapsTheDisk`:

```swift
    /// The clean point is taken before anyone signs in, so a reset VM asks again.
    @Test func resettingToTheCleanPointForgetsSignInConfirmations() async throws {
        _ = try addRecord("/repo/a")
        let manager = makeManager()
        _ = try await manager.startVM(worktreeID: "/repo/a")
        try await manager.takeCleanPoint(worktreeID: "/repo/a", guest: .macOS)
        try manager.confirmSignIn(recordID: "/repo/a", stepID: "xcode")
        #expect(manager.signInConfirmations(recordID: "/repo/a") == ["xcode"])

        try await manager.resetToClean(worktreeID: "/repo/a", guest: .macOS)

        #expect(manager.signInConfirmations(recordID: "/repo/a").isEmpty)
    }
```

In `VMComputerUseRouteTests.swift`, after `statusReply`:

```swift
    /// An agent learns what the person still has to do instead of failing in a signed-out tool.
    @Test func statusReplyReportsPendingSignIn() throws {
        let step = VMSignInStep(id: "gh", title: "GitHub CLI", check: "gh auth status")
        let reply = VMComputerUseRoute.statusReply(
            route: .guest(worktreeID: "w", guest: .linux), helper: Self.linuxAnswered, transferHostPath: "/host/t",
            signIn: .waiting([VMSignInPending(step: step, checkTimedOut: false)]))
        let object = try Self.object(reply)
        #expect(object["sign_in"] as? NSDictionary == [
            "state": "waiting", "pending": [["id": "gh", "title": "GitHub CLI"]],
        ] as NSDictionary)
        let plain = try Self.object(VMComputerUseRoute.statusReply(
            route: .guest(worktreeID: "w", guest: .linux), helper: Self.linuxAnswered, transferHostPath: "/host/t"))
        #expect(plain["sign_in"] == nil)
    }
```

- [ ] **Step 2: Run to verify failure**

Run: `xcodebuild … -only-testing AlasTests/WorktreeVMManagerTests -only-testing AlasTests/VMComputerUseRouteTests test`
Expected: build failure on `confirmSignIn` and the `signIn:` label.

- [ ] **Step 3: Manager.** In `WorktreeVMManager.swift`, near `cleanDirectory(of:)`:

```swift
    /// `sign-in.json`: the steps without a check the person marked done in this VM. Not part of
    /// any clean point; a reset removes it.
    nonisolated static func signInFile(of bundle: VMBundle) -> URL {
        bundle.url.appendingPathComponent("sign-in.json")
    }

    private struct SignInConfirmations: Codable { var confirmed: [String] }

    func signInConfirmations(recordID: String) -> Set<String> {
        guard let data = try? Data(contentsOf: Self.signInFile(of: bundle(forID: recordID))),
              let decoded = try? JSONDecoder().decode(SignInConfirmations.self, from: data) else { return [] }
        return Set(decoded.confirmed)
    }

    func confirmSignIn(recordID: String, stepID: String) throws {
        let confirmed = signInConfirmations(recordID: recordID).union([stepID]).sorted()
        try JSONEncoder().encode(SignInConfirmations(confirmed: confirmed))
            .write(to: Self.signInFile(of: bundle(forID: recordID)), options: .atomic)
    }
```

At the top of `restoreCleanPoint(_:bundle:)`: `try? FileManager.default.removeItem(at: Self.signInFile(of: bundle))`. Reset from scratch makes a new bundle, so it needs nothing.

- [ ] **Step 4: Status reply.** In `VMComputerUseRoute.swift`, add `signIn: VMSignInState? = nil` to `statusReply(route:helper:transferHostPath:userDriving:)` and to `VMStatusEntry` (as a fifth tuple element; update `statusReplyListsBothVMs`'s tuples with `nil`). Apply it in both reply builders:

```swift
        if let signIn { object["sign_in"] = signInObject(signIn) }
```

```swift
    private static func signInObject(_ state: VMSignInState) -> [String: Any] {
        switch state {
        case .ready: ["state": "ready", "pending": [] as [Any]]
        case .checking: ["state": "checking", "pending": [] as [Any]]
        case .waiting(let pending):
            ["state": "waiting", "pending": pending.map { ["id": $0.step.id, "title": $0.step.title] }]
        }
    }
```

In `AppState.vmStatus`, pass `signIn: vmSignIn[VMIdentity.recordID(worktree: id, guest: guest)]` for `.guest` routes, and the same per entry in the `.ambiguous` branch.

- [ ] **Step 5: Notification.** In `NotificationService.swift`, after `notifyWorktreePull`:

```swift
    /// A worktree VM is waiting for the person to sign in. Clicking selects the worktree.
    public func notifyVMSignIn(title: String, body: String, projectId: String, worktreeId: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["projectId": projectId, "worktreeId": worktreeId, "sessionId": worktreeId]
        notificationAdder(UNNotificationRequest(
            identifier: "vm-sign-in-\(worktreeId)-\(UUID().uuidString)", content: content, trigger: nil))
    }
```

- [ ] **Step 6: AppState.** In `AppState.swift`, next to `vmSetupFailures`:

```swift
    /// Each running worktree VM's sign-in state, by registry id; absent without steps.
    var vmSignIn: [String: VMSignInState] = [:]
    /// The last check result of each step with a check, by registry id and step id.
    @ObservationIgnored var vmSignInChecks: [String: [String: VMSignInCheck]] = [:]
```

`Alas/Sources/App/AppState+VMSignIn.swift`:

```swift
import AlasComputerUseKit
import AlasCore
import Foundation

extension AppState {
    static let vmSignInCheckTimeoutSeconds = 30

    /// The steps VM `recordID`'s project declares for its guest, read from the primary checkout.
    func vmSignInSteps(recordID: String) -> [VMSignInStep] {
        let vm = VMIdentity.parse(recordID: recordID)
        guard let project = projectAndWorktree(withWorktreeId: vm.worktree)?.project, project.host == nil else { return [] }
        let checkout = URL(fileURLWithPath: project.path, isDirectory: true)
        return repoConfig(worktreeRoot: checkout)?.vmSignIn.steps(for: vm.guest) ?? []
    }

    /// Runs every step's check in VM `recordID`, then re-evaluates its state. Posts a
    /// notification when the VM starts waiting for the person.
    func refreshVMSignIn(recordID: String) async {
        let steps = vmSignInSteps(recordID: recordID)
        guard !steps.isEmpty else {
            vmSignIn[recordID] = nil
            return
        }
        let vm = VMIdentity.parse(recordID: recordID)
        vmSignInChecks[recordID] = [:]
        vmSignIn[recordID] = .checking
        guard await vmManager.waitForSetupHelper(recordID: recordID),
              let client = vmManager.guestClient(for: vm.worktree, guest: vm.guest) else { return }
        var checks: [String: VMSignInCheck] = [:]
        for step in steps {
            guard let check = step.check else { continue }
            let result = try? await client.run(check, timeoutSeconds: Self.vmSignInCheckTimeoutSeconds)
            checks[step.id] = result.map { $0.timedOut ? .timedOut : ($0.exitCode == 0 ? .passed : .failed) } ?? .failed
        }
        vmSignInChecks[recordID] = checks
        reevaluateVMSignIn(recordID: recordID, steps: steps, notify: true)
    }

    /// "Mark as done" for a step without a check.
    func confirmVMSignIn(recordID: String, stepID: String) {
        try? vmManager.confirmSignIn(recordID: recordID, stepID: stepID)
        reevaluateVMSignIn(recordID: recordID, steps: vmSignInSteps(recordID: recordID), notify: false)
    }

    private func reevaluateVMSignIn(recordID: String, steps: [VMSignInStep], notify: Bool) {
        let before = vmSignIn[recordID]
        let state = VMSignInState.evaluate(
            steps: steps, checks: vmSignInChecks[recordID] ?? [:],
            confirmed: vmManager.signInConfirmations(recordID: recordID))
        vmSignIn[recordID] = state
        guard notify, case .waiting(let pending) = state else { return }
        if case .waiting = before { return }
        let vm = VMIdentity.parse(recordID: recordID)
        guard let (project, worktree) = projectAndWorktree(withWorktreeId: vm.worktree) else { return }
        let kind = vm.guest == .linux ? "Linux" : "macOS"
        harness.notifications.notifyVMSignIn(
            title: "\(worktree.displayName)'s \(kind) VM needs you to sign in",
            body: pending.map(\.step.title).joined(separator: ", "),
            projectId: project.id, worktreeId: worktree.id)
    }
}
```

Use the worktree name property `AppState` already uses in notifications (check `notifyRunScriptFinished`'s caller in `AppState+RunScripts.swift` around line 395). Replace `displayName` if it is spelled differently.

In `vmStarted(recordID:)` (`AppState+VMLifecycle.swift`), after the draft guard and before the first-boot guard, decide which path the VM takes:

```swift
        let firstBoot = WorktreeVMManager.runsFirstBootSetup(
            recordID: recordID, firstBootPending: vmManager.isFirstBootPending(recordID: recordID),
            setupRunning: vmSetupsRunning.contains(recordID), setupFailed: vmSetupFailures[recordID] != nil)
        guard firstBoot else {
            // A VM past its first boot (including the restart after its clean point) checks sign-in.
            Task { await refreshVMSignIn(recordID: recordID) }
            return
        }
```

Keep the existing claim-and-run body after it. In `vmStopped(recordID:)` and `forgetVMSetup(recordID:)`: `vmSignIn[recordID] = nil; vmSignInChecks[recordID] = nil`.

- [ ] **Step 7: VM tab checklist.** In `VirtualMachineTabView.swift`, below the clean-point issue callout:

```swift
            if case .running = screen, case .waiting(let pending)? = state.vmSignIn[recordID] {
                VMCallout(
                    title: "Sign in to finish setting up this VM",
                    message: pending.map { item in
                        "\(item.step.title)" + (item.checkTimedOut ? " (its check timed out)" : "")
                            + (item.step.instructions.map { ": \($0)" } ?? "")
                    }.joined(separator: "\n")
                ) {} actions: {
                    AlasButton(title: "Check again", compact: true) {
                        Task { await state.refreshVMSignIn(recordID: recordID) }
                    }
                    ForEach(pending.filter { $0.step.check == nil }, id: \.step.id) { item in
                        AlasButton(title: "Mark \(item.step.title) as done", compact: true) {
                            state.confirmVMSignIn(recordID: recordID, stepID: item.step.id)
                        }
                    }
                }
            }
```

`ProjectVMBaseWindow` draft view: under the running callout, add `Text("Sign-in steps run in each worktree VM, not in the base, so no credentials reach a disk other VMs clone.")` in the muted meta style the window uses for its status lines.

- [ ] **Step 8: Docs.** README, after the playbook paragraph:

````markdown
Sign-ins that need a person go in `.alas/config.json`, per guest:

```json
{
  "version": 1,
  "vmSignIn": {
    "macos": [
      { "id": "github", "title": "GitHub CLI", "check": "gh auth status", "instructions": "Run gh auth login in Terminal." },
      { "id": "xcode-account", "title": "Apple Account in Xcode", "instructions": "Xcode › Settings › Accounts." }
    ]
  }
}
```

After a worktree VM's clean point, Alas runs each `check` in the VM. If one fails, or a step without a
check isn't marked done, it notifies you and lists the steps in the VM tab. Sign-ins never run in a project
base draft, and resetting a VM asks again. `vm_status` reports them under `sign_in`.
````

CHANGELOG: `- **Sign-in steps for worktree VMs.** \`vmSignIn\` in \`.alas/config.json\` lists what a person has to do in each new VM, such as \`gh auth login\`. Alas checks each step after the clean point and on every start, notifies you, and lists what's left in the VM tab. Agents see it in \`vm_status\`.`

`docs/manual-test.md`: extend the playbook section with these steps:
  - With the example `vmSignIn`, a new macOS VM notifies and lists both steps after its clean point.
  - `gh auth login` in the VM, then "Check again", drops the GitHub step.
  - "Mark Apple Account in Xcode as done" makes it ready.
  - `vm_status` shows `"sign_in":{"state":"ready"…}`.
  - Reset to the clean point lists both steps again.
  - The Linux VM of the same worktree is unaffected by the macOS confirmations.

- [ ] **Step 9: Run**

Run: `xcodebuild … -only-testing AlasTests/WorktreeVMManagerTests -only-testing AlasTests/VMComputerUseRouteTests -only-testing AlasTests/RepoConfigTests test` and `swift test --package-path Packages/AlasCore --filter VMSignInStateTests`.
Expected: PASS.

- [ ] **Step 10: Commit**

`feat(vm): check worktree VM sign-in steps after the clean point and hand the VM to the user`

---

## Self-review against the spec

- Repo layout, local overrides, limits, confinement and the invalid state: Task 1. The fingerprint, including runner pins and its per-guest scope: Task 1. Runner pins in the tag: Task 3.
- Pins, host cache, and hash check before extraction: Task 3. Staging into transfer (drafts included) and the variables table: Task 4. Snapshot for drafts: Task 5.
- Launcher environment, the explicit `ANSIBLE_CONFIG`, guest runner directory, collections, and the exit file: Task 3 script, exercised in Task 4.
- Watching, progress, outcomes, the two-hour cap, and Stop: Tasks 4-6.
- Lifecycle renames and per-guest `projectPlaybookFingerprint`: Task 5. Old records: Task 5 tests.
- Script removal and both notices: Task 6. Settings rows: Task 6. Failure handling table: Tasks 1, 3, 4, 5 and 6.
- Sign-in declaration, timing, state, persistence, reset, agents, and drafts excluded: Tasks 7-9. Attention is reduced to notification plus callout, recorded in Task 9.
- Docs and changelog: Tasks 6 and 9. Manual test sections: Tasks 6 and 9.
