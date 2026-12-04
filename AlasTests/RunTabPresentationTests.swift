import Foundation
import Testing
@testable import Alas

struct RunTabPresentationTests {
    private let epoch = Date(timeIntervalSince1970: 1_700_000_000)

    private func script(
        cwd: String? = nil,
        endpoint: URL? = nil
    ) -> RunScript {
        RunScript(
            scope: .repo,
            fileName: "dev.sh",
            fileURL: URL(fileURLWithPath: "/wt/.alas/scripts/dev.sh"),
            displayName: "Dev Server",
            onExit: .keep,
            cwd: cwd,
            isExecutable: true,
            endpoint: endpoint
        )
    }

    private func record(
        status: RunStatus,
        startedAt: Date? = nil,
        finishedAt: Date? = nil,
        failureID: String? = nil,
        endpoint: URL? = nil,
        portConflict: RunPortConflict? = nil,
        host: String? = nil,
        sessionID: String? = nil
    ) -> RunRecord {
        RunRecord(
            id: "run-1",
            scriptKey: "repo:dev.sh",
            scriptName: "Dev Server",
            worktreeID: "wt-1",
            branch: "main",
            target: RunExecutionTarget(host: host, workingDirectory: "/wt"),
            endpoint: endpoint,
            status: status,
            startedAt: startedAt ?? epoch,
            finishedAt: finishedAt,
            sessionID: sessionID,
            failureID: failureID,
            portConflict: portConflict
        )
    }

    private func row(
        script: RunScript? = nil,
        record: RunRecord? = nil,
        hasTerminal: Bool = false,
        hasReport: Bool = true,
        host: String? = nil,
        workingDirectory: String = "/wt",
        now: Date? = nil
    ) -> RunRowPresentation {
        RunTabPresentation.row(
            RunRowInput(
                script: script ?? self.script(),
                record: record,
                hasTerminal: hasTerminal,
                hasReport: hasReport,
                target: RunExecutionTarget(host: host, workingDirectory: workingDirectory)
            ),
            now: now ?? epoch
        )
    }

    // MARK: - States

    @Test func initialScriptScanShowsLoadingPlaceholder() {
        #expect(RunTabLoadingPresentation.showsPlaceholder(scannedWorktreeID: nil, worktreeID: "wt-1"))
        #expect(!RunTabLoadingPresentation.showsPlaceholder(scannedWorktreeID: "wt-1", worktreeID: "wt-1"))
        #expect(RunTabLoadingPresentation.showsPlaceholder(scannedWorktreeID: "wt-1", worktreeID: "wt-2"))
    }

    @Test func startingScriptScanInvalidatesPreviousScanMarker() {
        #expect(RunTabLoadingPresentation.scanMarkerAfterStartingRefresh(
            scannedWorktreeID: "wt-1",
            refreshingWorktreeID: "wt-1"
        ) == nil)
        #expect(RunTabLoadingPresentation.scanMarkerAfterStartingRefresh(
            scannedWorktreeID: "wt-1",
            refreshingWorktreeID: "wt-2"
        ) == "wt-1")
    }

    @Test func staleScriptRefreshesCannotCommitAfterWorktreeSwitch() {
        #expect(RunTabLoadingPresentation.acceptsRefreshCompletion(
            startedWorktreeID: "wt-1",
            activeWorktreeID: "wt-1",
            isCancelled: false
        ))
        #expect(!RunTabLoadingPresentation.acceptsRefreshCompletion(
            startedWorktreeID: "wt-1",
            activeWorktreeID: "wt-2",
            isCancelled: false
        ))
        #expect(!RunTabLoadingPresentation.acceptsRefreshCompletion(
            startedWorktreeID: "wt-1",
            activeWorktreeID: "wt-1",
            isCancelled: true
        ))
    }

    @Test func staleHistoryLoadsCannotCommitAfterWorktreeOrPageChanges() {
        #expect(RunTabLoadingPresentation.acceptsHistoryLoadCompletion(
            requestedWorktreeID: "wt-1",
            requestedPageIndex: 1,
            requestedRevision: 2,
            activeWorktreeID: "wt-1",
            currentPageIndex: 1,
            currentRevision: 2,
            isCancelled: false
        ))
        #expect(!RunTabLoadingPresentation.acceptsHistoryLoadCompletion(
            requestedWorktreeID: "wt-1",
            requestedPageIndex: 1,
            requestedRevision: 2,
            activeWorktreeID: "wt-2",
            currentPageIndex: 1,
            currentRevision: 2,
            isCancelled: false
        ))
        #expect(!RunTabLoadingPresentation.acceptsHistoryLoadCompletion(
            requestedWorktreeID: "wt-1",
            requestedPageIndex: 1,
            requestedRevision: 2,
            activeWorktreeID: "wt-1",
            currentPageIndex: 0,
            currentRevision: 2,
            isCancelled: false
        ))
        #expect(!RunTabLoadingPresentation.acceptsHistoryLoadCompletion(
            requestedWorktreeID: "wt-1",
            requestedPageIndex: 1,
            requestedRevision: 2,
            activeWorktreeID: "wt-1",
            currentPageIndex: 1,
            currentRevision: 3,
            isCancelled: false
        ))
    }

    @Test func historyDetailIncludesBranchAndCompletionTime() {
        let finishedAt = epoch.addingTimeInterval(-180)
        let entry = RunHistorySummary(
            id: "run-1",
            scriptKey: "repo:dev.sh",
            scriptName: "Dev Server",
            worktreeID: "wt-1",
            branch: "feature/run-history",
            target: RunExecutionTarget(host: nil, workingDirectory: "/wt"),
            endpoint: nil,
            outcome: .succeeded,
            startedAt: finishedAt.addingTimeInterval(-125),
            finishedAt: finishedAt,
            portConflict: nil
        )

        #expect(RunTabPresentation.historyDetail(entry, now: epoch) == "Succeeded · 2m 5s · feature/run-history · 3m ago")
    }

    @Test func neverRunScriptOffersRunOnly() {
        let row = row()
        #expect(row.statusLabel == "Not run")
        #expect(row.tone == .idle)
        #expect(row.detail == nil)
        #expect(row.actions == [.start(label: "Run"), .edit])
    }

    @Test func runningScriptOffersStopAndRestart() {
        let row = row(
            record: record(status: .running),
            hasTerminal: true,
            now: epoch.addingTimeInterval(180)
        )
        #expect(row.statusLabel == "Running")
        #expect(row.tone == .active)
        #expect(row.isActive)
        #expect(row.detail == "Started 3m ago")
        #expect(row.actions == [.stop, .restart, .openTerminal, .edit])
    }

    @Test func runningScriptWithEndpointOffersOpen() {
        let endpoint = URL(string: "http://localhost:3000")!
        let row = row(
            script: script(endpoint: endpoint),
            record: record(status: .running, endpoint: endpoint)
        )
        #expect(row.actions.contains(.openEndpoint(endpoint)))
    }

    /// Mid-launch there is nothing serving yet, so the endpoint link would
    /// only produce a connection refused.
    @Test func startingScriptDoesNotOfferItsEndpointYet() {
        let endpoint = URL(string: "http://localhost:3000")!
        let row = row(
            script: script(endpoint: endpoint),
            record: record(status: .starting, endpoint: endpoint)
        )
        #expect(row.statusLabel == "Starting")
        #expect(row.detail == "Launching terminal")
        #expect(!row.actions.contains(.openEndpoint(endpoint)))
    }

    @Test func completedRunOffersItsDurableReport() {
        let row = row(
            record: record(
                status: .finished(.failed(exitCode: 42)),
                finishedAt: epoch.addingTimeInterval(75)
            ),
            now: epoch.addingTimeInterval(75 + 3_600)
        )
        #expect(row.statusLabel == "Failed")
        #expect(row.tone == .failure)
        #expect(row.detail == "exit 42 · 1m 15s · 1h ago")
        #expect(row.actions == [.start(label: "Rerun"), .showReport(runID: "run-1"), .edit])
    }

    @Test func completedRunHidesUnavailableReport() {
        let row = row(
            record: record(status: .finished(.stopped), finishedAt: epoch.addingTimeInterval(30)),
            hasReport: false,
            now: epoch.addingTimeInterval(30)
        )
        #expect(row.actions == [.start(label: "Rerun"), .edit])
    }

    @Test func succeededRunReportsDurationWithoutClaimingVerification() {
        let row = row(
            record: record(status: .finished(.succeeded), finishedAt: epoch.addingTimeInterval(9)),
            now: epoch.addingTimeInterval(9)
        )
        #expect(row.statusLabel == "Succeeded")
        #expect(row.tone == .success)
        #expect(row.detail == "9s · just now")
        #expect(row.actions == [.start(label: "Rerun"), .showReport(runID: "run-1"), .edit])
    }

    @Test func stoppedRunSaysSoInsteadOfFailing() {
        let row = row(
            record: record(status: .finished(.stopped), finishedAt: epoch.addingTimeInterval(30)),
            now: epoch.addingTimeInterval(30)
        )
        #expect(row.statusLabel == "Stopped")
        #expect(row.tone == .warning)
        #expect(row.detail == "stopped before it finished · 30s · just now")
    }

    @Test func interruptedRunIsNeverPresentedAsSuccess() {
        let row = row(
            record: record(status: .finished(.unknown), finishedAt: epoch.addingTimeInterval(30)),
            now: epoch.addingTimeInterval(30)
        )
        #expect(row.statusLabel == "Unknown")
        #expect(row.tone == .warning)
        #expect(row.detail == "no exit status observed · 30s · just now")
        #expect(!row.actions.contains(.openEndpoint(URL(string: "http://localhost:3000")!)))
    }

    // MARK: - Terminal lifetime

    /// An open shell is not evidence a command is running: it only decides
    /// whether "jump to terminal" has a destination.
    @Test func liveTerminalDoesNotMakeAFinishedRunLookActive() {
        let row = row(record: record(status: .finished(.succeeded), finishedAt: epoch), hasTerminal: true)
        #expect(!row.isActive)
        #expect(row.statusLabel == "Succeeded")
        #expect(row.actions == [.start(label: "Rerun"), .showReport(runID: "run-1"), .openTerminal, .edit])
    }

    // MARK: - Execution host

    @Test func localWorktreeRootShowsNoExtraLocationChip() {
        let row = row(workingDirectory: "/wt")
        #expect(row.locationLabel == nil)
        #expect(row.locationDetail == "This Mac · /wt")
    }

    @Test func localSubdirectoryShowsTheRelativeWorkingDirectory() {
        let row = row(script: script(cwd: "apps/web"), workingDirectory: "/wt/apps/web")
        #expect(row.locationLabel == "apps/web")
        #expect(row.locationDetail == "This Mac · /wt/apps/web")
    }

    @Test func remoteTargetShowsHostAndWorkingDirectory() {
        let row = row(
            script: script(cwd: "apps/web"),
            host: "devbox",
            workingDirectory: "/srv/wt/apps/web"
        )
        #expect(row.locationLabel == "devbox · apps/web")
        #expect(row.locationDetail == "devbox · /srv/wt/apps/web")
    }

    // MARK: - Peer rows

    /// A peer's row reads as the local one, without Terminal unless its console
    /// is listed, Edit only for a repository script on a host that edits files,
    /// and names the host instead of this Mac.
    @Test func peerRowsOfferTheHostsActionsAndItsListedConsole() {
        let script = HostRunScript(scope: .repo, fileName: "dev.sh", name: "Dev Server", cwd: nil, target: RunExecutionTarget(host: nil, workingDirectory: "/wt"))
        let finished = RunTabPresentation.peerRow(
            PeerRuns.Row(script: script, record: record(status: .finished(.failed(exitCode: 42)), finishedAt: epoch.addingTimeInterval(75))),
            hostName: "Studio", consoleIds: [], now: epoch.addingTimeInterval(75 + 3_600))
        #expect(finished.detail == "exit 42 · 1m 15s · 1h ago")
        #expect(finished.actions == [.start(label: "Rerun"), .showReport(runID: "run-1")])
        #expect(finished.locationDetail == "Studio · /wt")
        let running = RunTabPresentation.peerRow(PeerRuns.Row(script: script, record: record(status: .running)), hostName: "Studio", consoleIds: [], now: epoch)
        #expect(running.actions == [.stop, .restart])
        let hosted = PeerRuns.Row(script: script, record: record(status: .running, sessionID: "console-1"))
        #expect(RunTabPresentation.peerRow(hosted, hostName: "Studio", consoleIds: ["console-1"], now: epoch).actions == [.stop, .restart, .openTerminal])
        #expect(RunTabPresentation.peerRow(hosted, hostName: "Studio", consoleIds: ["other"], now: epoch).actions == [.stop, .restart])
        #expect(RunTabPresentation.peerRow(hosted, hostName: "Studio", consoleIds: [], editsFiles: true, now: epoch).actions
            == [.stop, .restart, .edit])
        let global = HostRunScript(scope: .global, fileName: "lint.sh", name: "Lint", cwd: nil, target: script.target)
        #expect(RunTabPresentation.peerRow(PeerRuns.Row(script: global, record: nil), hostName: "Studio", consoleIds: [], editsFiles: true, now: epoch)
            .actions.contains(.edit) == false)
    }

    /// A loopback endpoint opens only through a host that forwards it, and
    /// never for a run over SSH; another loopback spelling never opens; any
    /// other opens as declared.
    @Test(arguments: [
        ("http://localhost:3000", false, nil, false),
        ("http://localhost:3000", true, nil, true),
        ("http://localhost:3000", true, "devbox", false),
        ("http://0.0.0.0:3000", true, nil, false),
        ("http://[0:0:0:0:0:0:0:1]:3000", true, nil, false),
        ("http://devbox.local:3000", false, nil, true),
    ] as [(String, Bool, String?, Bool)])
    func peerRowsOfferTheRunsEndpoint(endpoint: String, servesForward: Bool, sshHost: String?, offered: Bool) throws {
        let url = try #require(URL(string: endpoint))
        let script = HostRunScript(scope: .repo, fileName: "dev.sh", name: "Dev Server", cwd: nil, target: RunExecutionTarget(host: nil, workingDirectory: "/wt"))
        let row = RunTabPresentation.peerRow(
            PeerRuns.Row(script: script, record: record(status: .running, endpoint: url, host: sshHost)),
            hostName: "Studio", consoleIds: [], servesForward: servesForward, now: epoch)
        #expect(row.actions == (offered ? [.stop, .restart, .openEndpoint(url)] : [.stop, .restart]))
    }

    // MARK: - Port conflicts

    @Test func portConflictNamesTheOtherOwnerWithoutOfferingToKillIt() {
        let row = row(record: record(
            status: .running,
            portConflict: .ownedByRun(worktreeID: "wt-2", branch: "feature", scriptName: "Web")
        ))
        #expect(row.conflictLabel == "Port already served by Web on feature")
        // Reporting a collision must not turn into an offer to kill anything
        // but our own run.
        #expect(row.actions == [.stop, .restart, .edit])
    }

    @Test func externalPortConflictIsReportedGenerically() {
        let row = row(record: record(status: .running, portConflict: .externalProcess))
        #expect(row.conflictLabel == "Port already in use by another process")
    }

    // MARK: - Formatting

    @Test func durationsFormatByMagnitude() {
        #expect(RunTabPresentation.format(duration: 0.2) == "0s")
        #expect(RunTabPresentation.format(duration: 45) == "45s")
        #expect(RunTabPresentation.format(duration: 90) == "1m 30s")
        #expect(RunTabPresentation.format(duration: 3_780) == "1h 3m")
    }

    @Test func relativeTimesFormatByMagnitude() {
        #expect(RunTabPresentation.relative(from: epoch, to: epoch) == "just now")
        #expect(RunTabPresentation.relative(from: epoch, to: epoch.addingTimeInterval(59)) == "just now")
        #expect(RunTabPresentation.relative(from: epoch, to: epoch.addingTimeInterval(600)) == "10m ago")
        #expect(RunTabPresentation.relative(from: epoch, to: epoch.addingTimeInterval(7_200)) == "2h ago")
        #expect(RunTabPresentation.relative(from: epoch, to: epoch.addingTimeInterval(3 * 86_400)) == "3d ago")
    }
}
