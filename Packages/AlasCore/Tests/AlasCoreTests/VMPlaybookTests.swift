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

    enum Unusable: CaseIterable {
        case symlinkOutside, tooManyFiles, tooLarge, directoryOutsideCheckout, entryIsDirectory
    }

    /// Skipping an unusable file would publish a base that silently lacks part of the setup.
    @Test(arguments: Unusable.allCases)
    func anUnusableTreeBlocksProvisioning(_ problem: Unusable) throws {
        let outsideCheckout = FileManager.default.temporaryDirectory
            .appendingPathComponent("vm-playbook-outside-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: checkout)
            try? FileManager.default.removeItem(at: outsideCheckout)
        }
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
        case .directoryOutsideCheckout:
            try FileManager.default.createDirectory(at: outsideCheckout, withIntermediateDirectories: true)
            try Data("- hosts: localhost\n".utf8).write(to: outsideCheckout.appendingPathComponent("linux.yml"))
            let directory = checkout.appendingPathComponent(".alas/vm")
            try FileManager.default.removeItem(at: directory)
            try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: outsideCheckout)
        case .entryIsDirectory:
            try FileManager.default.createDirectory(
                at: checkout.appendingPathComponent(".alas/vm/macos.local.yml"), withIntermediateDirectories: true)
        }
        guard case .invalid = resolve(.macOS, limits: limits) else {
            Issue.record("Expected an invalid source")
            return
        }
    }

    /// nil `expected`: the file blocks provisioning.
    @Test(arguments: [
        (
            "# Alas\nio.nlopez.alas\n\n io.nlopez.alas.dev  full-disk-access # debug builds\nio.nlopez.alas input-monitoring accessibility\n",
            [
                VMAppGrant(bundleID: "io.nlopez.alas", permissions: [.accessibility, .screenRecording, .inputMonitoring]),
                VMAppGrant(bundleID: "io.nlopez.alas.dev", permissions: [.fullDiskAccess]),
            ]
        ),
        ("", []),
        ("io.nlopez.alas camera\n", nil),
        ("io.nlopez.alas';DROP\n", nil),
    ] as [(String, [VMAppGrant]?)])
    func macosGrantsListsTheAppsAMacOSGuestGrants(_ text: String, _ expected: [VMAppGrant]?) throws {
        defer { try? FileManager.default.removeItem(at: checkout) }
        try write("macos.grants", text)
        if let expected {
            #expect(resolve(.macOS).playbook?.grants == expected)
        } else if case .invalid = resolve(.macOS) {} else {
            Issue.record("Expected an invalid source")
        }
        #expect(resolve(.linux).playbook?.grants == .some(nil))
    }

    @Test(arguments: [true, false])
    func withoutAnEntryForTheGuestThereIsNoPlaybook(directoryExists: Bool) throws {
        defer { try? FileManager.default.removeItem(at: checkout) }
        let directory = checkout.appendingPathComponent(".alas/vm")
        try FileManager.default.removeItem(at: directory.appendingPathComponent("macos.yml"))
        if !directoryExists { try FileManager.default.removeItem(at: directory) }
        #expect(resolve(.macOS) == .none)
    }

    /// A Linux-only tree too large to walk is the Linux guest's problem, not macOS's.
    @Test func aGuestWithoutAnEntryIgnoresTheOtherGuestsOversizedTree() throws {
        defer { try? FileManager.default.removeItem(at: checkout) }
        try FileManager.default.removeItem(at: checkout.appendingPathComponent(".alas/vm/macos.yml"))
        var limits = VMPlaybookResolver.Limits.standard
        limits.files = 1
        #expect(resolve(.macOS, limits: limits) == .none)
        guard case .invalid = resolve(.linux, limits: limits) else {
            Issue.record("Expected the Linux source to be invalid")
            return
        }
    }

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
        (failedRun, "fatal: No package matching 'jqq' is available"),
        (#"fatal: [localhost]: FAILED! => {"changed": true, "stdout": ""# + String(repeating: "x", count: 2000)
            + #"", "msg": "non-zero return code", "stderr_lines": ["boom", "E: Unable to locate package jqq"]}"#,
         "fatal: non-zero return code (E: Unable to locate package jqq)"),
        ("ALAS: installing Python 3.13 and ansible-core\nerror: Failed to fetch `https://pypi.org/simple/ansible-core/`\n  Caused by: dns error\n",
         "ALAS: installing Python 3.13 and ansible-core\nerror: Failed to fetch `https://pypi.org/simple/ansible-core/`\n  Caused by: dns error"),
    ])
    func aFailureIsSummarizedByItsFatalLinesElseTheLastOutput(_ log: String, _ expected: String) {
        #expect(VMPlaybookLog.failureSummary(in: log) == expected)
    }
}
