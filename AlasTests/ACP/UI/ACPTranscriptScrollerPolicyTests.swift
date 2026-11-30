import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Alas

/// Fabricates a fully-wired `ACPTranscriptScroller` host with no-op
/// callbacks, for tests that only care about the emitted row-spec id list —
/// not about what any particular callback does when invoked.
@MainActor
private func makeHost(
    session: ACPSession = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t"),
    contentMaxWidth: CGFloat = 800,
    typography: ACPChatTypography = .default,
    onRememberScrollAnchor: @escaping (String?, Int?, Bool) -> Void = { _, _, _ in },
    onQueueRemove: @escaping (UUID) -> Void = { _ in },
    onLoadFullToolCallContent: @escaping (String) async -> String? = { _ in nil },
    collapsesFinishedToolCalls: Bool = false
) -> ACPTranscriptScroller {
    ACPTranscriptScroller(
        session: session,
        transcript: session.transcript,
        contentMaxWidth: contentMaxWidth,
        typography: typography,
        trustedImageRoot: nil,
        onOpenDiff: { _ in },
        onLoadFullToolCallContent: onLoadFullToolCallContent,
        forkTargets: [],
        onFork: { _, _ in },
        rememberedScrollAnchor: { nil },
        onRememberScrollAnchor: onRememberScrollAnchor,
        onOpenTranscriptLink: { _ in true },
        policy: nil,
        scopeKey: "scope",
        onUserInputResponse: { _, _ in },
        onPlanResponse: { _, _ in },
        onOpenElicitationURL: { _ in true },
        onDismissElicitationURLWait: { _ in },
        onQueueEdit: { _ in },
        onQueueForceSend: { _ in },
        onQueuePromote: { _ in },
        onQueueRemove: onQueueRemove,
        onQueueRetry: { _ in },
        onQueueReorder: { _, _ in },
        onQueueClearAll: {},
        onRetryContextRecovery: {},
        onOpenForkSource: { _ in },
        agentDisplayName: { $0 },
        collapsesFinishedToolCalls: collapsesFinishedToolCalls
    )
}

@MainActor
private func withReportedChangesActions(_ host: ACPTranscriptScroller) -> ACPTranscriptScroller {
    var host = host
    host.reportedChangesActions = ACPReportedChangesActions(
        roots: { ACPReportedPathRoots(root: "/wt", physicalRoot: nil) }, openFile: { _ in }, openDiff: nil)
    return host
}

@MainActor
@Suite("ACPTranscriptScroller rowSpecs id list")
struct ACPTranscriptScrollerRowSpecsTests {
    private func message() -> ACPMessage {
        .systemNotice(id: UUID(), text: "hello")
    }

    @Test("active-turn rows do not park while static history remains reusable", arguments: [false, true])
    func activeTurnParkingPolicy(isActive: Bool) {
        let host = makeHost()
        let messages: [ACPMessage] = [
            .user(id: UUID(), text: "previous", attachments: []),
            .agent(id: UUID(), StreamingText("history")),
            .user(id: UUID(), text: "current", attachments: []),
            .agent(id: UUID(), StreamingText("live answer"))
        ]
        host.transcript.messages = messages
        host.transcript.streamingState = isActive ? .streaming : .idle
        let specs = ACPTranscriptScroller.Coordinator.rowSpecs(host: host)
        for (index, message) in messages.enumerated() {
            #expect(specs.first { $0.id == message.stableId }?.parksWhenReleased == (!isActive || index < 2))
        }
        if isActive {
            #expect(specs.first { $0.id == "__streaming_caret__" }?.parksWhenReleased == false)
        }
    }

    @Test("a message row's token changes when assistive tech turns on so mounted rows reconfigure")
    func messageRowTokenCoversPermanentActions() throws {
        let host = makeHost()
        let agent = ACPMessage.agent(id: UUID(), StreamingText("answer"))
        host.transcript.messages = [agent]
        func token(_ permanent: Bool) throws -> ACPRowEqualityToken {
            let specs = ACPTranscriptScroller.Coordinator.rowSpecs(host: host, showsActionsPermanently: permanent)
            return try #require(specs.first { $0.id == agent.stableId }).equalityToken
        }
        #expect(try !token(true).isEqual(to: token(false)))
    }

    @Test("only rows that park are considered for native drawing, so a streaming answer is never parsed")
    func nativeRowsSkipActiveTurn() {
        let host = makeHost()
        let streaming = "streaming answer \(UUID())"
        let messages: [ACPMessage] = [
            .user(id: UUID(), text: "previous", attachments: []),
            .agent(id: UUID(), StreamingText("history \(UUID())")),
            .user(id: UUID(), text: "current", attachments: []),
            .agent(id: UUID(), StreamingText(streaming))
        ]
        host.transcript.messages = messages
        host.transcript.streamingState = .streaming
        let specs = ACPTranscriptScroller.Coordinator.rowSpecs(host: host, nativeRowsEnabled: true)
        #expect(specs.first { $0.id == messages[1].stableId }?.native != nil)
        #expect(specs.first { $0.id == messages[3].stableId }?.native == nil)
        #expect(!ACPTranscriptNativeRows.hasParsed(streaming))
    }

    @Test("a row whose turn ends changes token as it becomes native, so the mounted view is replaced")
    func endingATurnChangesTheTokenOfRowsThatBecomeNative() throws {
        let host = makeHost()
        let prompt = ACPMessage.user(id: UUID(), text: "please fix the tests", attachments: [])
        host.transcript.messages = [prompt, .agent(id: UUID(), StreamingText("working"))]
        func spec() throws -> ACPTranscriptRowSpec {
            try #require(ACPTranscriptScroller.Coordinator.rowSpecs(host: host, nativeRowsEnabled: true).first { $0.id == prompt.stableId })
        }
        host.transcript.streamingState = .streaming
        let active = try spec()
        host.transcript.streamingState = .idle
        let idle = try spec()
        #expect(active.native == nil)
        #expect(idle.native != nil)
        #expect(!active.equalityToken.isEqual(to: idle.equalityToken))
    }

    @Test("idle tool rows park only after both tool and terminal finish", arguments: ["pending", "in_progress", "completed", "failed"])
    func idleToolParkingPolicy(status: String) {
        let host = makeHost()
        let call = ACPMessage.ToolCall(toolCallId: "tool", title: "Tool", status: status, terminalIds: ["terminal"])
        host.transcript.messages = [.toolCall(call)]
        host.session.terminalHost.recordMetadataTerminalInfo(terminalId: "terminal", cwd: nil)
        #expect(ACPTranscriptScroller.Coordinator.rowSpecs(host: host).first { $0.id == ACPMessage.toolCall(call).stableId }?.parksWhenReleased == false)

        host.session.terminalHost.recordMetadataExit(terminalId: "terminal", exitStatus: ACPTerminalExitStatus(exitCode: 0, signal: nil))
        #expect(ACPTranscriptScroller.Coordinator.rowSpecs(host: host).first { $0.id == ACPMessage.toolCall(call).stableId }?.parksWhenReleased == (status == "completed" || status == "failed"))
    }

    @Test("timestamp policy uses row width and trailing gutter")
    func timestampPolicyUsesRowWidthAndTrailingGutter() {
        #expect(ACPTranscriptScroller.Coordinator.availableRowContentWidth(
            contentViewWidth: 400,
            contentMaxWidth: 720
        ) == 280)
        #expect(ACPTranscriptScroller.Coordinator.availableTrailingGutterWidth(
            contentViewWidth: 400,
            contentMaxWidth: 720
        ) == 60)
        #expect(!ACPTranscriptRowContent.showsInlineTimestamp(
            availableRowContentWidth: 280,
            availableTrailingGutterWidth: 60
        ))

        let clippedWidth: CGFloat = 640
        #expect(ACPTranscriptScroller.Coordinator.availableRowContentWidth(
            contentViewWidth: clippedWidth,
            contentMaxWidth: 720
        ) == 520)
        #expect(ACPTranscriptScroller.Coordinator.availableTrailingGutterWidth(
            contentViewWidth: clippedWidth,
            contentMaxWidth: 720
        ) == 60)
        #expect(!ACPTranscriptRowContent.showsInlineTimestamp(
            availableRowContentWidth: 520,
            availableTrailingGutterWidth: 60
        ))

        let fittingWidth: CGFloat = 1_080
        #expect(ACPTranscriptScroller.Coordinator.availableRowContentWidth(
            contentViewWidth: fittingWidth,
            contentMaxWidth: 720
        ) == 720)
        #expect(ACPTranscriptScroller.Coordinator.availableTrailingGutterWidth(
            contentViewWidth: fittingWidth,
            contentMaxWidth: 720
        ) == 180)
        #expect(ACPTranscriptRowContent.showsInlineTimestamp(
            availableRowContentWidth: 720,
            availableTrailingGutterWidth: 180
        ))
    }

    @Test("message row token changes when available row width changes")
    func messageRowTokenChangesOnAvailableRowWidth() throws {
        let host = makeHost(contentMaxWidth: 720)
        let message = ACPMessage.user(id: UUID(), text: "hello", attachments: [])
        host.transcript.messages = [message]
        host.transcript.visibleHead = 0
        host.transcript.visibleTail = nil

        let narrowToken = try #require(ACPTranscriptScroller.Coordinator.rowSpecs(
            host: host,
            availableRowContentWidth: 280,
            availableTrailingGutterWidth: 60
        ).first { $0.id == message.stableId }?.equalityToken)
        let wideToken = try #require(ACPTranscriptScroller.Coordinator.rowSpecs(
            host: host,
            availableRowContentWidth: 720,
            availableTrailingGutterWidth: 180
        ).first { $0.id == message.stableId }?.equalityToken)

        #expect(!narrowToken.isEqual(to: wideToken))
    }

    @Test("plain transcript: message rows followed by the composer spacer, no head sentinel")
    func plainTranscriptIdList() {
        let host = makeHost()
        let messages = (0..<3).map { _ in message() }
        host.transcript.messages = messages
        host.transcript.visibleHead = 0
        host.transcript.visibleTail = nil

        let specs = ACPTranscriptScroller.Coordinator.rowSpecs(host: host)
        let ids = specs.map(\.id)
        let expectedMessageIds = messages.map { host.transcript.stableId(for: $0) }

        #expect(ids == expectedMessageIds + ["__composer_spacer__"])
    }

    @Test("head pagination sentinel is first when older rows are hidden")
    func headSentinelIsFirst() {
        let host = makeHost()
        let messages = (0..<5).map { _ in message() }
        host.transcript.messages = messages
        host.transcript.visibleHead = 2
        host.transcript.visibleTail = nil

        let specs = ACPTranscriptScroller.Coordinator.rowSpecs(host: host)
        let ids = specs.map(\.id)
        let expectedMessageIds = messages[2...].map { host.transcript.stableId(for: $0) }

        #expect(ids.first == "__top_pagination__")
        #expect(ids == ["__top_pagination__"] + expectedMessageIds + ["__composer_spacer__"])
    }

    @Test("streaming caret and queue rows are ordered after messages and before the composer spacer")
    func syntheticTailOrdering() {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        session.queue = [
            QueuedPrompt(blocks: [.text("queued one")], status: .pending),
            QueuedPrompt(blocks: [.text("queued two")], status: .pending),
        ]
        let host = makeHost(session: session)
        let messages = (0..<2).map { _ in message() }
        host.transcript.messages = messages
        host.transcript.visibleHead = 0
        host.transcript.visibleTail = nil
        host.transcript.streamingState = .streaming

        let specs = ACPTranscriptScroller.Coordinator.rowSpecs(host: host)
        let ids = specs.map(\.id)
        let expectedMessageIds = messages.map { host.transcript.stableId(for: $0) }

        // Exact expected order: messages, then streaming caret, then the
        // queue header (2 pending items > 1), then each queued bubble in
        // order, then the composer spacer. No permission/user-input/
        // elicitation/context-recovery rows since none apply here.
        var expected = expectedMessageIds
        expected.append("__streaming_caret__")
        expected.append("__queue_header__")
        for item in session.queue { expected.append("__queue_\(item.id)") }
        expected.append("__composer_spacer__")

        #expect(ids == expected)
    }

    /// Regression test: the pending plan card holds a typed rejection reason,
    /// just like a pending user-input prompt holds form state. Both must keep
    /// their hosting views while scrolled outside the mount band.
    @Test("pending input and plan rows stay mounted off-band")
    func onlyPendingUserInputKeepsMountedOffscreen() {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        session.queue = [QueuedPrompt(blocks: [.text("queued")], status: .pending)]
        let host = makeHost(session: session)
        let messages = (0..<2).map { _ in message() }
        host.transcript.messages = messages
        host.transcript.visibleHead = 0
        host.transcript.visibleTail = nil
        host.transcript.streamingState = .streaming
        host.transcript.pendingUserInputs = [
            ACPUserInputRequest(
                id: UUID(),
                source: .cursor(
                    id: .string("q1"),
                    params: ACPQuestionRequestParams(toolCallId: "t1", title: "Pick one", questions: [])
                ),
                title: "Pick one",
                message: "Pick one",
                fields: [],
                mode: .form
            ),
        ]
        host.transcript.pendingPlan = .init(
            id: .string("plan-1"),
            params: .init(
                toolCallId: "plan-call",
                name: "Fix ACP",
                overview: "",
                plan: "# Plan",
                todos: [],
                isProject: false,
                phases: []
            )
        )

        let specs = ACPTranscriptScroller.Coordinator.rowSpecs(host: host)
        let byId = Dictionary(uniqueKeysWithValues: specs.map { ($0.id, $0) })

        let keptIds = specs.map(\.id).filter {
            $0.hasPrefix("__pending_user_input_") || $0.hasPrefix("__pending_plan_")
        }
        #expect(keptIds.count == 2)
        for id in keptIds {
            #expect(byId[id]?.keepsMountedOffscreen == true)
        }

        // Every other row — message rows and the other synthetic rows —
        // stays with the default (unmount when off-band).
        for id in specs.map(\.id) where !keptIds.contains(id) {
            #expect(byId[id]?.keepsMountedOffscreen == false, "\(id) unexpectedly opted into keepsMountedOffscreen")
        }
    }

    private func tool(_ id: String, status: String = "completed") -> ACPMessage {
        .toolCall(.init(toolCallId: id, title: "Read \(id)", kind: "read", status: status))
    }

    @Test("finished tool calls stay individual rows when collapsing is off")
    func toolCallsStayIndividualWhenCollapsingOff() {
        let host = makeHost(collapsesFinishedToolCalls: false)
        host.transcript.messages = [tool("a"), tool("b"), tool("c", status: "in_progress")]
        host.transcript.visibleHead = 0
        host.transcript.visibleTail = nil

        let ids = ACPTranscriptScroller.Coordinator.rowSpecs(host: host).map(\.id)
        #expect(ids == ["tc-a", "tc-b", "tc-c", "__composer_spacer__"])
    }

    @Test("tool calls, running ones included, fold into one group row when collapsing is on")
    func toolCallsFoldWhenCollapsingOn() throws {
        let host = makeHost(collapsesFinishedToolCalls: true)
        host.transcript.messages = [tool("a"), tool("b"), tool("c", status: "in_progress")]
        host.transcript.visibleHead = 0
        host.transcript.visibleTail = nil

        let specs = ACPTranscriptScroller.Coordinator.rowSpecs(host: host)
        #expect(specs.map(\.id) == ["tcg-tc-a", "__composer_spacer__"])
        let group = try #require(specs.first { $0.id == "tcg-tc-a" })
        #expect(group.keepsMountedOffscreen == false)
    }

    @Test("group row token changes when a member's status changes")
    func groupTokenChangesOnMemberStatus() throws {
        let host = makeHost(collapsesFinishedToolCalls: true)
        host.transcript.messages = [tool("a"), tool("b")]
        host.transcript.visibleHead = 0
        host.transcript.visibleTail = nil
        let before = try #require(ACPTranscriptScroller.Coordinator.rowSpecs(host: host)
            .first { $0.id == "tcg-tc-a" }?.equalityToken)

        host.transcript.messages = [tool("a"), tool("b", status: "failed")]
        let after = try #require(ACPTranscriptScroller.Coordinator.rowSpecs(host: host)
            .first { $0.id == "tcg-tc-a" }?.equalityToken)

        #expect(!before.isEqual(to: after))
    }

    @Test("the trailing group of a streaming turn renders expanded")
    func liveTrailingGroupRendersExpanded() {
        let host = makeHost(collapsesFinishedToolCalls: true)
        host.transcript.messages = [tool("a"), tool("b", status: "in_progress")]
        host.transcript.visibleHead = 0
        host.transcript.visibleTail = nil
        host.transcript.streamingState = .streaming

        let ids = ACPTranscriptScroller.Coordinator.rowSpecs(
            host: host, expansionSeeds: ACPToolCallGroupExpansionSeeds()
        ).map(\.id)
        // Streaming may append synthetic tail rows; only the fold matters here.
        #expect(Array(ids.prefix(3)) == ["tcg-tc-a", "tc-a", "tc-b"])
    }

    @Test("group row token changes when the bundle's expanded state changes")
    func groupTokenChangesOnExpansion() throws {
        let host = makeHost(collapsesFinishedToolCalls: true)
        host.transcript.messages = [tool("a"), tool("b")]
        host.transcript.visibleHead = 0
        host.transcript.visibleTail = nil
        let seeds = ACPToolCallGroupExpansionSeeds()
        let collapsed = try #require(ACPTranscriptScroller.Coordinator.rowSpecs(host: host, expansionSeeds: seeds)
            .first { $0.id == "tcg-tc-a" }?.equalityToken)

        seeds.setExpanded(true, members: ["tc-a", "tc-b"])
        let expanded = try #require(ACPTranscriptScroller.Coordinator.rowSpecs(host: host, expansionSeeds: seeds)
            .first { $0.id == "tcg-tc-a" }?.equalityToken)

        // The expanded flag is store-owned and folded into the token: a
        // toggle must yield a different token or the reconciler would keep
        // the stale row content on screen.
        #expect(!collapsed.isEqual(to: expanded))
    }

    /// A checkpoint keeps the row on SwiftUI, whose control follows the same token.
    @Test(arguments: [false, true])
    func reportedChangesFollowATurn(hasCheckpoint: Bool) throws {
        let host = withReportedChangesActions(makeHost())
        let id = UUID()
        let checkpoint: [ACPMessage.Attachment] = hasCheckpoint ? [.checkpointReference(id: UUID())] : []
        host.session.replaceTranscriptMessages([
            .user(id: id, text: "please fix the tests", attachments: checkpoint + [.fileChangeReportReference(requestId: "alas-turn:a")]),
            // Steered: the turn still owes the row above its report, and that row can already be native.
            .user(id: UUID(), text: "and the docs", attachments: []),
        ])
        func spec(_ host: ACPTranscriptScroller) throws -> ACPTranscriptRowSpec {
            try #require(ACPTranscriptScroller.Coordinator.rowSpecs(host: host, nativeRowsEnabled: true).first {
                $0.id == host.transcript.stableId(for: host.transcript.messages[0])
            })
        }
        /// The native row's title, when the row is native.
        func title(_ spec: ACPTranscriptRowSpec) throws -> String? {
            #expect((spec.native != nil) != hasCheckpoint)
            guard let native = spec.native else { return nil }
            let view = try #require(native.make() as? ACPTranscriptCoreTextRowView)
            native.configure(view)
            guard case .user(_, let title) = view.content else { return nil }
            #expect((view.actions.reportedChanges != nil) == (title != nil))
            return title
        }

        host.transcript.streamingState = .streaming
        let active = try spec(host)
        #expect(try title(active) == nil)

        host.transcript.streamingState = .idle
        let finished = try spec(host)
        #expect(try title(finished) == (hasCheckpoint ? nil : "No report received"))
        #expect(!active.equalityToken.isEqual(to: finished.equalityToken))

        let report = try JSONDecoder().decode(ACPAgentFileChangeReport.self, from: Data(
            #"{"version":1,"requestId":"alas-turn:a","status":"reported","paths":["/wt/a"]}"#.utf8))
        host.transcript.replaceMessageMetadata(at: 0, with: .user(
            id: id, text: "please fix the tests",
            attachments: checkpoint + [.fileChangeReportReference(requestId: "alas-turn:a", report: report)]))
        let reported = try spec(host)
        #expect(try title(reported) == (hasCheckpoint ? nil : "Reported changes · 1"))
        #expect(!finished.equalityToken.isEqual(to: reported.equalityToken))

        // A surface without the actions, as subagent rows and mirrors are, shows no control.
        #expect(try title(spec(makeHost(session: host.session))) == nil)
    }

    @Test("expanding a native tool row swaps it for the expanded SwiftUI card")
    func expandingANativeToolRowSwapsItForTheExpandedSwiftUICard() throws {
        let host = makeHost()
        host.transcript.messages = [.user(id: UUID(), text: "go", attachments: []), tool("a")]
        let coordinator = ACPTranscriptScroller.Coordinator()
        let store = coordinator.rowExpansionStore
        func spec() throws -> ACPTranscriptRowSpec {
            try #require(ACPTranscriptScroller.Coordinator.rowSpecs(
                host: host, rowExpansionStore: store, nativeRowsEnabled: true
            ).first { $0.id == "tc-a" })
        }

        let collapsed = try spec()
        #expect(collapsed.native != nil)

        store.setExpanded(true, stableID: "tc-a")
        let expanded = try spec()
        #expect(expanded.native == nil)
        #expect(!collapsed.equalityToken.isEqual(to: expanded.equalityToken))

        store.setExpanded(false, stableID: "tc-a")
        #expect(try spec().native != nil)
    }

    @Test("a tool call whose workflow reports agents leaves native drawing and changes token with each report")
    func workflowProgressReachesItsLaunchingRow() throws {
        let host = makeHost()
        host.transcript.messages = [.user(id: UUID(), text: "go", attachments: []), tool("wf")]
        func spec() throws -> ACPTranscriptRowSpec {
            try #require(ACPTranscriptScroller.Coordinator.rowSpecs(host: host, nativeRowsEnabled: true).first { $0.id == "tc-wf" })
        }
        func report(_ state: String) {
            var update = ACPAsyncTaskUpdate(sessionUpdate: "async_task_progress", asyncTaskId: "w")
            update.toolCallId = "wf"
            update.showInTranscript = false
            update.workflow = .init(phases: [.init(index: 1, title: "Count")],
                                    agents: [.init(label: "two", state: state, phaseIndex: 1)])
            host.session.applyBackgroundTask(update, ownerSessionId: "s")
        }

        let before = try spec()
        report("start")
        let running = try spec()
        report("done")
        let done = try spec()

        #expect(before.native != nil)
        #expect(running.native == nil)
        #expect(!before.equalityToken.isEqual(to: running.equalityToken))
        #expect(!running.equalityToken.isEqual(to: done.equalityToken))
    }

    @Test("pressing a mounted native tool row swaps it for the card only after the press returns")
    func pressingAMountedNativeToolRowSwapsItAfterThePressReturns() async throws {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        session.replaceTranscriptMessages([.user(id: UUID(), text: "go", attachments: []), tool("a")])
        session.transcript.visibleHead = 0
        session.transcript.visibleTail = nil
        let scroller = ACPTranscriptScrollerView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let coordinator = ACPTranscriptScroller.Coordinator()
        coordinator.nativeRowsEnabled = true
        coordinator.attach(scroller: scroller, host: makeHost(session: session))
        scroller.layoutSubtreeIfNeeded()
        let native = try #require(coordinator.mountedRowViewForTesting(id: "tc-a") as? ACPTranscriptCoreTextRowView)

        #expect(native.accessibilityPerformPress())
        // The press is still on the stack when the store changes, so the
        // row it came from must stay mounted until the call returns.
        #expect(coordinator.mountedRowViewForTesting(id: "tc-a") === native)
        #expect(native.superview != nil)
        try await eventually("the expanded card to replace the native row") {
            coordinator.mountedRowViewForTesting(id: "tc-a") is ACPTranscriptRowHostingView
        }
    }

    @Test("an expanded truncated tool card still loads its full content")
    func expandedTruncatedToolCardsStillLoadTheirFullContent() async throws {
        let loads = LoadRecorder()
        let host = makeHost(onLoadFullToolCallContent: { id in
            await loads.record(id)
            return "full output"
        })
        var call = ACPMessage.ToolCall(toolCallId: "a", title: "Run a", kind: "execute", status: "completed", content: "partial")
        call.isContentTruncated = true
        host.transcript.messages = [.user(id: UUID(), text: "go", attachments: []), .toolCall(call)]
        let store = ACPTranscriptRowExpansionStore()
        store.setExpanded(true, stableID: "tc-a")

        let spec = try #require(ACPTranscriptScroller.Coordinator.rowSpecs(
            host: host, rowExpansionStore: store, nativeRowsEnabled: true
        ).first { $0.id == "tc-a" })
        #expect(spec.native == nil)

        // Built already expanded, the card pages its content in on appear.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: spec.build())
        defer { window.close() }
        try await eventually("the card to load its full content") {
            window.layoutIfNeeded()
            return !loads.ids.isEmpty
        }
        #expect(loads.ids == ["a"])
    }

    @MainActor
    private final class LoadRecorder {
        private(set) var ids: [String] = []
        func record(_ id: String) { ids.append(id) }
    }

    @Test("an expanded bundle emits a header spec followed by one spec per member")
    func expandedBundleEmitsHeaderAndMemberSpecs() {
        let host = makeHost(collapsesFinishedToolCalls: true)
        host.transcript.messages = [tool("a"), tool("b"), tool("c")]
        host.transcript.visibleHead = 0
        host.transcript.visibleTail = nil
        let seeds = ACPToolCallGroupExpansionSeeds()
        seeds.setExpanded(true, members: ["tc-a", "tc-b", "tc-c"])

        let ids = ACPTranscriptScroller.Coordinator.rowSpecs(
            host: host,
            expansionSeeds: seeds,
            renderRows: ACPTranscriptScroller.Coordinator.renderRows(host: host, expansionSeeds: seeds)
        ).map(\.id)
        #expect(ids == ["tcg-tc-a", "tc-a", "tc-b", "tc-c", "__composer_spacer__"])
    }

    @Test("the expansion store alone drives member specs, with no precomputed rows")
    func expansionSeedsAloneDriveMemberSpecs() {
        // The fallback fold inside rowSpecs must use the same store the
        // header spec reads, or the header renders "Hide N tools" with no
        // member rows behind it.
        let host = makeHost(collapsesFinishedToolCalls: true)
        host.transcript.messages = [tool("a"), tool("b"), tool("c")]
        host.transcript.visibleHead = 0
        host.transcript.visibleTail = nil
        let seeds = ACPToolCallGroupExpansionSeeds()
        seeds.setExpanded(true, members: ["tc-a", "tc-b", "tc-c"])

        let ids = ACPTranscriptScroller.Coordinator.rowSpecs(host: host, expansionSeeds: seeds).map(\.id)
        #expect(ids == ["tcg-tc-a", "tc-a", "tc-b", "tc-c", "__composer_spacer__"])
    }

    @Test("a member's spec id is identical to the one it gets with collapsing off")
    func memberSpecIdMatchesUngroupedSpecId() {
        let messages = [tool("a"), tool("b"), tool("c")]
        let off = makeHost(collapsesFinishedToolCalls: false)
        off.transcript.messages = messages
        off.transcript.visibleHead = 0
        off.transcript.visibleTail = nil
        let ungrouped = ACPTranscriptScroller.Coordinator.rowSpecs(host: off).map(\.id)

        let on = makeHost(collapsesFinishedToolCalls: true)
        on.transcript.messages = messages
        on.transcript.visibleHead = 0
        on.transcript.visibleTail = nil
        let seeds = ACPToolCallGroupExpansionSeeds()
        seeds.setExpanded(true, members: messages.map(\.stableId))
        let expanded = ACPTranscriptScroller.Coordinator.rowSpecs(
            host: on,
            expansionSeeds: seeds,
            renderRows: ACPTranscriptScroller.Coordinator.renderRows(host: on, expansionSeeds: seeds)
        ).map(\.id)

        // Switching the setting off while expanded removes the header and
        // leaves every card's row id untouched, so no anchor goes stale.
        #expect(expanded.filter { $0 != "tcg-tc-a" } == ungrouped)
    }

    @Test("the fork divider follows an expanded bundle's last member, not its header")
    func forkDividerFollowsExpandedBundleLastMember() {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        session.forkRecord = ACPSessionForkRecord(
            targetSessionID: "s", sourceSessionID: "source", sourceAgentID: "claude",
            sourceBoundarySequence: 2, inheritedMessageCount: 2,
            phase: .ready, mechanism: .transcriptTransfer, contextDeliveryPending: false
        )
        let host = makeHost(session: session, collapsesFinishedToolCalls: true)
        host.transcript.messages = [tool("a"), tool("b"), tool("c"), tool("d")]
        host.transcript.visibleHead = 0
        host.transcript.visibleTail = nil
        let seeds = ACPToolCallGroupExpansionSeeds()
        seeds.setExpanded(true, members: ["tc-a", "tc-b", "tc-c", "tc-d"])

        let ids = ACPTranscriptScroller.Coordinator.rowSpecs(
            host: host,
            expansionSeeds: seeds,
            renderRows: ACPTranscriptScroller.Coordinator.renderRows(host: host, expansionSeeds: seeds)
        ).map(\.id)
        // The divider must not slip between the header and its first card.
        #expect(ids == [
            "tcg-tc-a", "tc-a", "tc-b", "__fork_divider__",
            "tcg-tc-c", "tc-c", "tc-d", "__composer_spacer__",
        ])
    }

    @Test("caller-supplied render rows drive the spec list")
    func suppliedRenderRowsDriveSpecs() {
        let host = makeHost(collapsesFinishedToolCalls: true)
        host.transcript.messages = [tool("a"), tool("b"), tool("c")]
        host.transcript.visibleHead = 0
        host.transcript.visibleTail = nil

        // Hand in a fold that deliberately differs from what `renderRows`
        // would produce; the specs must follow the supplied rows, proving
        // the memoized path is actually consumed rather than recomputed.
        let supplied: [ACPTranscriptRenderRow] = [
            .message(ACPTranscriptVisibleRow(index: 0, stableId: "tc-a")),
            .toolCallGroup(ACPTranscriptToolCallGroup(members: [
                ACPTranscriptVisibleRow(index: 1, stableId: "tc-b"),
                ACPTranscriptVisibleRow(index: 2, stableId: "tc-c"),
            ])),
            // A memoized fold can be stale: a row past the transcript has no spec.
            .message(ACPTranscriptVisibleRow(index: 3, stableId: "tc-gone")),
        ]
        let ids = ACPTranscriptScroller.Coordinator.rowSpecs(host: host, renderRows: supplied).map(\.id)
        #expect(ids == ["tc-a", "tcg-tc-b", "__composer_spacer__"])
    }

    @Test("the fork divider is still emitted when the boundary message has no row")
    func forkDividerEmittedAcrossRowlessBoundary() {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        session.forkRecord = ACPSessionForkRecord(
            targetSessionID: "s", sourceSessionID: "source", sourceAgentID: "claude",
            sourceBoundarySequence: 2, inheritedMessageCount: 2,
            phase: .ready, mechanism: .transcriptTransfer, contextDeliveryPending: false
        )
        let host = makeHost(session: session, collapsesFinishedToolCalls: true)
        // The boundary (index 1) is a `.plan`, which never becomes a row.
        let plan = ACPMessage.plan(id: UUID(), [.init(content: "x", status: "pending")])
        host.transcript.messages = [tool("a"), plan, tool("c"), tool("d")]
        host.transcript.visibleHead = 0
        host.transcript.visibleTail = nil

        let ids = ACPTranscriptScroller.Coordinator.rowSpecs(host: host).map(\.id)
        #expect(ids == ["tc-a", "__fork_divider__", "tcg-tc-c", "__composer_spacer__"])
    }

    @Test("the fork divider is emitted once when the boundary row is followed by a later row")
    func forkDividerEmittedOnce() {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        session.forkRecord = ACPSessionForkRecord(
            targetSessionID: "s", sourceSessionID: "source", sourceAgentID: "claude",
            sourceBoundarySequence: 1, inheritedMessageCount: 1,
            phase: .ready, mechanism: .transcriptTransfer, contextDeliveryPending: false
        )
        let host = makeHost(session: session, collapsesFinishedToolCalls: false)
        host.transcript.messages = [tool("a"), tool("b"), tool("c")]
        host.transcript.visibleHead = 0
        host.transcript.visibleTail = nil

        let ids = ACPTranscriptScroller.Coordinator.rowSpecs(host: host).map(\.id)
        #expect(ids == ["tc-a", "__fork_divider__", "tc-b", "tc-c", "__composer_spacer__"])
    }

    @Test("the fork divider follows the group that ends at the fork boundary")
    func forkDividerFollowsGroupAtBoundary() {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        session.forkRecord = ACPSessionForkRecord(
            targetSessionID: "s", sourceSessionID: "source", sourceAgentID: "claude",
            sourceBoundarySequence: 2, inheritedMessageCount: 2,
            phase: .ready, mechanism: .transcriptTransfer, contextDeliveryPending: false
        )
        let host = makeHost(session: session, collapsesFinishedToolCalls: true)
        host.transcript.messages = [tool("a"), tool("b"), tool("c"), tool("d")]
        host.transcript.visibleHead = 0
        host.transcript.visibleTail = nil

        let ids = ACPTranscriptScroller.Coordinator.rowSpecs(host: host).map(\.id)
        #expect(ids == ["tcg-tc-a", "__fork_divider__", "tcg-tc-c", "__composer_spacer__"])
    }

    @Test("active connection recovery is rendered at the transcript tail")
    func connectionRecoveryRowAppearsAtTail() {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        #expect(session.beginConnectionRecovery())
        let host = makeHost(session: session)

        let ids = ACPTranscriptScroller.Coordinator.rowSpecs(host: host).map(\.id)

        #expect(ids == ["__connection_recovery__", "__composer_spacer__"])
    }

    @Test("stalled reconnect action is rendered for an existing transcript without recovery state")
    func stalledReconnectActionAppearsForExistingTranscript() {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        session.transcript.messages = [message()]
        session.agentState = .spawning
        let host = makeHost(session: session)

        let ids = ACPTranscriptScroller.Coordinator.rowSpecs(host: host).map(\.id)

        #expect(ids.contains("__stalled_connection__"))
        #expect(!ids.contains("__connection_recovery__"))
    }
}

/// Regression coverage for the review's fix-round-2 finding: the queued-
/// bubble spec's `build` closure captures `host.contentMaxWidth`,
/// `host.typography`, and the enumeration index `idx` (used by the drop
/// handler for reordering), but its equality token used to fold in only the
/// `QueuedPrompt` and `host.theme`. A mounted bubble whose closure was
/// retained (because the token still compared equal) rendered/measured
/// with stale typography or width, and — worse — its retained drop handler
/// kept dragging against a stale `idx` after the queue reordered.
///
/// These tests exercise `rowSpecs(host:)`'s emitted `equalityToken` (via
/// `ACPRowEqualityToken.isEqual(to:)`) directly, the same token the
/// hosting pool compares to decide whether to rebuild a mounted row.
@MainActor
@Suite("ACPTranscriptScroller queue bubble equality token")
struct ACPTranscriptScrollerQueueBubbleTokenTests {
    private func queueBubbleToken(host: ACPTranscriptScroller, id: UUID) -> ACPRowEqualityToken? {
        ACPTranscriptScroller.Coordinator.rowSpecs(host: host)
            .first { $0.id == "__queue_\(id)" }?
            .equalityToken
    }

    @Test("token is unchanged when nothing relevant changed")
    func tokenStableAcrossIdenticalHosts() throws {
        let id = UUID()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        session.queue = [QueuedPrompt(id: id, blocks: [.text("hello")], status: .pending)]
        let hostA = makeHost(session: session, contentMaxWidth: 800, typography: .default)
        let hostB = makeHost(session: session, contentMaxWidth: 800, typography: .default)

        let tokenA = try #require(queueBubbleToken(host: hostA, id: id))
        let tokenB = try #require(queueBubbleToken(host: hostB, id: id))
        #expect(tokenA.isEqual(to: tokenB))
    }

    /// Row identity is content-based: closures aren't `Equatable`, so a
    /// row's equality token cannot cover callback identity, and the
    /// reconciler keeps an already-mounted row (with the closures its build
    /// captured) whenever the token compares equal.
    ///
    /// That is precisely why `ACPTabView`'s queue callbacks re-read
    /// ownership when they fire instead of being swapped for no-ops up
    /// front — see `ACPTranscriptQueuePolicy.allowsQueueMutation`. Two hosts
    /// differing only in their queue callbacks is exactly the shape a
    /// writer↔mirror transition produces.
    @Test("token ignores callback identity, so ownership must be re-read at invocation")
    func tokenIgnoresCallbackIdentity() throws {
        let id = UUID()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        session.queue = [QueuedPrompt(id: id, blocks: [.text("hello")], status: .pending)]
        let live = makeHost(session: session, onQueueRemove: { _ in _ = id })
        let noop = makeHost(session: session, onQueueRemove: { _ in })

        let liveToken = try #require(queueBubbleToken(host: live, id: id))
        let noopToken = try #require(queueBubbleToken(host: noop, id: id))
        #expect(liveToken.isEqual(to: noopToken))
    }

    @Test("token changes when contentMaxWidth changes, QueuedPrompt unchanged")
    func tokenChangesOnContentMaxWidth() throws {
        let id = UUID()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        session.queue = [QueuedPrompt(id: id, blocks: [.text("hello")], status: .pending)]
        let narrow = makeHost(session: session, contentMaxWidth: 600, typography: .default)
        let wide = makeHost(session: session, contentMaxWidth: 900, typography: .default)

        let narrowToken = try #require(queueBubbleToken(host: narrow, id: id))
        let wideToken = try #require(queueBubbleToken(host: wide, id: id))
        #expect(!narrowToken.isEqual(to: wideToken))
    }

    @Test("token changes when typography changes, QueuedPrompt unchanged")
    func tokenChangesOnTypography() throws {
        let id = UUID()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        session.queue = [QueuedPrompt(id: id, blocks: [.text("hello")], status: .pending)]
        let hostA = makeHost(session: session, typography: .default)
        let hostB = makeHost(session: session, typography: ACPChatTypography(fontFamily: "Menlo", fontSize: 18))

        let tokenA = try #require(queueBubbleToken(host: hostA, id: id))
        let tokenB = try #require(queueBubbleToken(host: hostB, id: id))
        #expect(!tokenA.isEqual(to: tokenB))
    }

    @Test("token changes when the item's queue position changes, QueuedPrompt unchanged")
    func tokenChangesOnIndex() throws {
        let movedId = UUID()
        let movedItem = QueuedPrompt(id: movedId, blocks: [.text("hello")], status: .pending)
        let otherItem = QueuedPrompt(id: UUID(), blocks: [.text("other")], status: .pending)

        // `movedItem` sits at index 0 in the first session, index 1 in the
        // second — same QueuedPrompt value, different enumeration index.
        let sessionFirst = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        sessionFirst.queue = [movedItem, otherItem]
        let sessionSecond = ACPSession(id: "s2", agentId: "claude", worktreeId: "w", title: "t")
        sessionSecond.queue = [otherItem, movedItem]

        let hostFirst = makeHost(session: sessionFirst)
        let hostSecond = makeHost(session: sessionSecond)

        let tokenFirst = try #require(queueBubbleToken(host: hostFirst, id: movedId))
        let tokenSecond = try #require(queueBubbleToken(host: hostSecond, id: movedId))
        #expect(!tokenFirst.isEqual(to: tokenSecond))
    }
}

/// Regression coverage for the same finding, generalized: `wrapRow` applies
/// `.frame(maxWidth: host.contentMaxWidth, ...)` to EVERY row, synthetic
/// rows included, via the shared `token(_:host:)` helper. Picks one
/// representative synthetic spec (the top pagination sentinel) to confirm
/// the fix is systemic, not just applied to the queue bubble.
@MainActor
@Suite("ACPTranscriptScroller synthetic row tokens fold contentMaxWidth")
struct ACPTranscriptScrollerSyntheticTokenTests {
    @Test("top pagination sentinel token changes when contentMaxWidth changes")
    func topPaginationTokenChangesOnContentMaxWidth() throws {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        let messages = (0..<5).map { _ in ACPMessage.systemNotice(id: UUID(), text: "hello") }
        session.transcript.messages = messages
        session.transcript.visibleHead = 2
        session.transcript.visibleTail = nil

        let narrow = makeHost(session: session, contentMaxWidth: 600)
        let wide = makeHost(session: session, contentMaxWidth: 900)

        let narrowToken = try #require(
            ACPTranscriptScroller.Coordinator.rowSpecs(host: narrow).first { $0.id == "__top_pagination__" }?.equalityToken
        )
        let wideToken = try #require(
            ACPTranscriptScroller.Coordinator.rowSpecs(host: wide).first { $0.id == "__top_pagination__" }?.equalityToken
        )
        #expect(!narrowToken.isEqual(to: wideToken))
    }

    @Test("top pagination sentinel token unchanged when nothing relevant changed")
    func topPaginationTokenStable() throws {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        let messages = (0..<5).map { _ in ACPMessage.systemNotice(id: UUID(), text: "hello") }
        session.transcript.messages = messages
        session.transcript.visibleHead = 2
        session.transcript.visibleTail = nil

        let hostA = makeHost(session: session, contentMaxWidth: 800)
        let hostB = makeHost(session: session, contentMaxWidth: 800)

        let tokenA = try #require(
            ACPTranscriptScroller.Coordinator.rowSpecs(host: hostA).first { $0.id == "__top_pagination__" }?.equalityToken
        )
        let tokenB = try #require(
            ACPTranscriptScroller.Coordinator.rowSpecs(host: hostB).first { $0.id == "__top_pagination__" }?.equalityToken
        )
        #expect(tokenA.isEqual(to: tokenB))
    }
}

/// Regression coverage for the P2 finding (codex round 6, Finding 2): the
/// fork divider's `build` closure derives its displayed title by CALLING
/// `host.agentDisplayName(fork.sourceAgentID)` — a value computed from the
/// host, not present anywhere in the token itself (which only folded
/// `fork`, theme, and contentMaxWidth). A live rename of the source agent's
/// display name therefore left an already-mounted divider showing the OLD
/// name, because the token still compared equal and the pool never called
/// `build()` again.
@MainActor
@Suite("ACPTranscriptScroller fork divider equality token")
struct ACPTranscriptScrollerForkDividerTokenTests {
    private func hostWithFork(agentDisplayName: @escaping (String) -> String) -> ACPTranscriptScroller {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        session.forkRecord = ACPSessionForkRecord(
            targetSessionID: "target", sourceSessionID: "source", sourceAgentID: "agentA",
            sourceBoundarySequence: 0, inheritedMessageCount: 1,
            phase: .ready, mechanism: .transcriptTransfer, contextDeliveryPending: false
        )
        let host = ACPTranscriptScroller(
            session: session,
            transcript: session.transcript,
            contentMaxWidth: 800,
            typography: .default,
            trustedImageRoot: nil,
            onOpenDiff: { _ in },
            onLoadFullToolCallContent: { _ in nil },
            forkTargets: [],
            onFork: { _, _ in },
            rememberedScrollAnchor: { nil },
            onRememberScrollAnchor: { _, _, _ in },
            onOpenTranscriptLink: { _ in true },
            policy: nil,
            scopeKey: "scope",
            onUserInputResponse: { _, _ in },
            onPlanResponse: { _, _ in },
            onOpenElicitationURL: { _ in true },
            onDismissElicitationURLWait: { _ in },
            onQueueEdit: { _ in },
            onQueueForceSend: { _ in },
            onQueuePromote: { _ in },
            onQueueRemove: { _ in },
            onQueueRetry: { _ in },
            onQueueReorder: { _, _ in },
            onQueueClearAll: {},
            onRetryContextRecovery: {},
            onOpenForkSource: { _ in },
            agentDisplayName: agentDisplayName
        )
        host.transcript.messages = [.systemNotice(id: UUID(), text: "hello")]
        host.transcript.visibleHead = 0
        host.transcript.visibleTail = nil
        return host
    }

    private func forkDividerToken(host: ACPTranscriptScroller) -> ACPRowEqualityToken? {
        ACPTranscriptScroller.Coordinator.rowSpecs(host: host)
            .first { $0.id == "__fork_divider__" }?.equalityToken
    }

    @Test("token changes when the resolved agent display name changes, everything else identical")
    func tokenChangesOnResolvedDisplayName() throws {
        let hostA = hostWithFork(agentDisplayName: { _ in "Claude" })
        let hostB = hostWithFork(agentDisplayName: { _ in "Claude (renamed)" })

        let tokenA = try #require(forkDividerToken(host: hostA))
        let tokenB = try #require(forkDividerToken(host: hostB))
        #expect(!tokenA.isEqual(to: tokenB))
    }

    @Test("token is unchanged when nothing relevant changed, including the resolved display name")
    func tokenStableWhenNothingChanged() throws {
        let hostA = hostWithFork(agentDisplayName: { _ in "Claude" })
        let hostB = hostWithFork(agentDisplayName: { _ in "Claude" })

        let tokenA = try #require(forkDividerToken(host: hostA))
        let tokenB = try #require(forkDividerToken(host: hostB))
        #expect(tokenA.isEqual(to: tokenB))
    }
}

@MainActor
@Suite("ACPTranscriptScroller restore latch")
struct ACPTranscriptScrollerRestoreLatchTests {
    /// Regression test for the review's fix-round-2 finding: `attach()`
    /// (mirroring `makeNSView`, which builds the scroller at `frame: .zero`)
    /// always runs its first `update(host:)` at `contentWidth == 0`, where
    /// `reconciler.apply` defers and the tiling map stays empty even though
    /// `hasNonSyntheticRow` is already true from the spec list alone. A
    /// non-tail-following host with real messages and no remembered anchor
    /// must NOT latch `didRestoreInitialPosition` on that width-0 pass —
    /// otherwise the real restore, once actual rows exist, is skipped
    /// forever and the transcript opens at `scrollY == 0` instead of at the
    /// bottom (the correct fallback when there is nothing to restore).
    @Test("the restore latch waits for a positive-width apply before consuming itself")
    func restoreLatchWaitsForPositiveWidth() {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        session.followsTranscriptTail = false
        let host = makeHost(session: session)
        // Enough real content that the measured document is taller than the
        // eventual 400pt viewport, so `scrollToBottom()` is distinguishable
        // from "nothing happened, still at 0".
        let messages = (0..<40).map { _ in
            ACPMessage.systemNotice(id: UUID(), text: String(repeating: "line ", count: 20))
        }
        host.transcript.messages = messages
        host.transcript.visibleHead = 0
        host.transcript.visibleTail = nil
        // `makeHost`'s `rememberedScrollAnchor` always returns nil — no
        // anchor to restore, so the correct outcome is `scrollToBottom()`.

        // Mirrors `makeNSView`'s `ACPTranscriptScrollerView(frame: .zero)`.
        let scroller = ACPTranscriptScrollerView(frame: .zero)
        let coordinator = ACPTranscriptScroller.Coordinator()
        coordinator.attach(scroller: scroller, host: host)

        // Width-0 pass: `reconciler.apply` deferred, tiling map is empty.
        // Nothing should have latched or moved.
        #expect(scroller.scrollY == 0)

        // The view is laid out for real (as SwiftUI does once the
        // representable actually gets placed), and `update` runs again.
        scroller.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        scroller.layoutSubtreeIfNeeded()
        coordinator.update(host: host)

        // The restore must actually run on this first positive-width pass —
        // if the latch had been consumed prematurely, this would still be 0.
        #expect(scroller.distanceFromBottom < 1)
    }

    /// Regression test for the P1 finding (codex round 5): `attach()`'s
    /// first `update(host:)` always runs against `frame: .zero`, where
    /// `reconciler.apply` defers. Nothing besides a later SwiftUI-driven
    /// `updateNSView` used to re-run `update(host:)`, so a real width
    /// arriving purely through the scroller's own AppKit layout pass — with
    /// no accompanying model mutation — left a fully hydrated transcript
    /// empty. Unlike `restoreLatchWaitsForPositiveWidth` above, this test
    /// deliberately does NOT call `coordinator.update(host:)` again after
    /// the layout pass: the scroller's own layout must drive reconciliation
    /// on its own.
    @Test("a real width arriving only through the scroller's own layout pass reconciles, with no further update(host:) call")
    func layoutAloneReconcilesAfterZeroWidthBootstrap() {
        let host = makeHost() // default session: followsTranscriptTail == true
        let messages = (0..<40).map { _ in
            ACPMessage.systemNotice(id: UUID(), text: String(repeating: "line ", count: 20))
        }
        host.transcript.messages = messages
        host.transcript.visibleHead = 0
        host.transcript.visibleTail = nil

        // Mirrors `makeNSView`'s `ACPTranscriptScrollerView(frame: .zero)`.
        let scroller = ACPTranscriptScrollerView(frame: .zero)
        let coordinator = ACPTranscriptScroller.Coordinator()
        coordinator.attach(scroller: scroller, host: host)

        // Width-0 bootstrap pass: `reconciler.apply` deferred. Nothing
        // measured or mounted yet.
        #expect(scroller.flippedDocumentView.frame.height == 0)
        #expect(scroller.flippedDocumentView.subviews.isEmpty)

        // The view receives its real size purely through AppKit's own
        // layout pass — exactly what happens once SwiftUI actually places
        // the representable — with NO further `update(host:)` call.
        scroller.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        scroller.layoutSubtreeIfNeeded()

        // The reconciler must have run against the real width on its own:
        // the document is measured and rows are mounted.
        #expect(scroller.flippedDocumentView.frame.height > 0)
        #expect(!scroller.flippedDocumentView.subviews.isEmpty)
    }

    /// A layout pass at an UNCHANGED width must not re-run the reconciler —
    /// only a genuine width change (or the deferred zero-width case above)
    /// should. Verified indirectly: the document is only ever set to a
    /// positive height once, from the single genuine width change: a
    /// second no-op layout pass at the same width must not perturb it.
    @Test("a layout pass at an unchanged width does not re-run the reconciler")
    func layoutAtUnchangedWidthDoesNotReapply() {
        let host = makeHost()
        let messages = (0..<10).map { _ in ACPMessage.systemNotice(id: UUID(), text: "hello") }
        host.transcript.messages = messages
        host.transcript.visibleHead = 0
        host.transcript.visibleTail = nil

        let scroller = ACPTranscriptScrollerView(frame: .zero)
        let coordinator = ACPTranscriptScroller.Coordinator()
        coordinator.attach(scroller: scroller, host: host)

        scroller.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        scroller.layoutSubtreeIfNeeded()
        let heightAfterFirstLayout = scroller.flippedDocumentView.frame.height
        #expect(heightAfterFirstLayout > 0)

        // Scroll away from the bottom so a spurious re-apply (which
        // re-pins to the bottom while `followsTranscriptTail` is true)
        // would be observable.
        scroller.setScrollY(0)
        #expect(scroller.scrollY == 0)

        // A second layout pass at the SAME width/frame must be a no-op:
        // the document height is unchanged and the viewport was not
        // re-pinned to the bottom.
        scroller.layoutSubtreeIfNeeded()
        #expect(scroller.flippedDocumentView.frame.height == heightAfterFirstLayout)
        #expect(scroller.scrollY == 0)
    }
}

/// Regression coverage for the P2 finding (codex round 6, Finding 1):
/// `ACPTranscriptScrollerView.layout()` used to notify the Coordinator only
/// when `contentView.bounds.width` changed, so a HEIGHT-only resize (window
/// dragged taller/shorter, width unchanged) never re-ran anything — not
/// `onContentWidthChange` (width didn't change) and not `onScroll`
/// (`reportScroll` only fires when the clip view's y-origin moves, which a
/// pure height change does not do). The mount band
/// (`ACPTranscriptScrollerReconciler.performLayoutPass`) is derived from
/// `scroller.viewportHeight`, so nothing recomputed it: growing the window
/// revealed space no newly-mounted row filled.
@MainActor
@Suite("ACPTranscriptScroller viewport height reconciliation")
struct ACPTranscriptScrollerViewportHeightReconciliationTests {
    /// Enough real message rows, positioned deep enough into the document,
    /// that the mount band (viewport ± 1200pt overscan) neither covers the
    /// whole document nor runs out of rows below the viewport when the
    /// height grows — so a change in mounted count is a genuine signal, not
    /// an artifact of hitting either end.
    private func tallHost() -> (host: ACPTranscriptScroller, scroller: ACPTranscriptScrollerView) {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        session.followsTranscriptTail = false
        let host = makeHost(session: session)
        host.transcript.messages = (0..<300).map { _ in
            ACPMessage.systemNotice(id: UUID(), text: String(repeating: "line ", count: 20))
        }
        host.transcript.visibleHead = 0
        host.transcript.visibleTail = nil

        let scroller = ACPTranscriptScrollerView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        return (host, scroller)
    }

    @Test("a height-only resize mounts more rows for a taller viewport, and fewer for a shorter one, with no accompanying model update")
    func heightOnlyResizeUpdatesMountedRowCount() {
        let (host, scroller) = tallHost()
        let coordinator = ACPTranscriptScroller.Coordinator()
        coordinator.attach(scroller: scroller, host: host)
        scroller.layoutSubtreeIfNeeded()

        // Scrolled to the middle of a document tall enough that growing or
        // shrinking the viewport extends/shrinks the mount band without
        // hitting either edge of the document.
        let midY = max(0, (scroller.contentHeight - scroller.viewportHeight) / 2)
        scroller.setScrollY(midY)
        #expect(scroller.contentHeight > 10_000, "test fixture is not tall enough")

        let mountedAtSmallHeight = scroller.flippedDocumentView.subviews.count
        #expect(mountedAtSmallHeight > 0)

        // Height-only resize: width is unchanged. Deliberately does NOT call
        // `coordinator.update(host:)` — the scroller's own layout pass must
        // drive this on its own, exactly like the existing width case.
        scroller.frame = NSRect(x: 0, y: 0, width: 600, height: 1600)
        scroller.layoutSubtreeIfNeeded()
        let mountedAtLargeHeight = scroller.flippedDocumentView.subviews.count
        #expect(mountedAtLargeHeight > mountedAtSmallHeight)

        // Shrinking back down releases rows again.
        scroller.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        scroller.layoutSubtreeIfNeeded()
        let mountedAfterShrink = scroller.flippedDocumentView.subviews.count
        #expect(mountedAfterShrink < mountedAtLargeHeight)
    }

    @Test("a height-only resize does not change any row's measured height or the document height")
    func heightOnlyResizeDoesNotRemeasure() {
        let (host, scroller) = tallHost()
        let coordinator = ACPTranscriptScroller.Coordinator()
        coordinator.attach(scroller: scroller, host: host)
        scroller.layoutSubtreeIfNeeded()
        scroller.setScrollY(max(0, (scroller.contentHeight - scroller.viewportHeight) / 2))

        let documentHeightBefore = scroller.contentHeight
        let widthBefore = scroller.contentView.bounds.width

        scroller.frame = NSRect(x: 0, y: 0, width: 600, height: 1600)
        scroller.layoutSubtreeIfNeeded()

        // No row reflows on a height-only change: the document's total
        // height (the sum of every row's height) and the pinned content
        // width are exactly unchanged — a full re-measure at an unchanged
        // width would coincidentally reproduce the same numbers, but a
        // remeasure is never even attempted; see the reconciler-level
        // build-count proof in `ACPTranscriptScrollerReconcilerApplyTests`.
        #expect(scroller.contentHeight == documentHeightBefore)
        #expect(scroller.contentView.bounds.width == widthBefore)
    }

    @Test("a height-only resize keeps a tail-following transcript pinned to the bottom")
    func heightOnlyResizeRepinsWhileFollowingTail() {
        // A height-only resize never changes `contentHeight`, but it does
        // move the maximum legal offset: a shorter viewport pushes the
        // bottom further down, leaving the unchanged `scrollY` legal yet no
        // longer at the end. Re-tiling alone would let the newest content
        // drift below the viewport while tail-follow still reports true.
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        session.followsTranscriptTail = true
        let host = makeHost(session: session)
        host.transcript.messages = (0..<300).map { _ in
            ACPMessage.systemNotice(id: UUID(), text: String(repeating: "line ", count: 20))
        }
        host.transcript.visibleHead = 0
        host.transcript.visibleTail = nil

        let scroller = ACPTranscriptScrollerView(frame: NSRect(x: 0, y: 0, width: 600, height: 1200))
        let coordinator = ACPTranscriptScroller.Coordinator()
        coordinator.attach(scroller: scroller, host: host)
        scroller.layoutSubtreeIfNeeded()
        #expect(scroller.distanceFromBottom < 1, "fixture should start pinned to the tail")

        // Shrink the viewport only. Width is untouched, so this drives the
        // height path rather than the width-settle reset.
        scroller.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        scroller.layoutSubtreeIfNeeded()

        #expect(scroller.distanceFromBottom < 1)
    }

    @Test("a height-only resize does not drag a browsing user back to the bottom")
    func heightOnlyResizeDoesNotRepinWhileBrowsing() {
        // The mirror of the above: re-pinning must be conditional on
        // tail-follow, not on the resize itself.
        let (host, scroller) = tallHost()   // followsTranscriptTail == false
        let coordinator = ACPTranscriptScroller.Coordinator()
        coordinator.attach(scroller: scroller, host: host)
        scroller.layoutSubtreeIfNeeded()
        scroller.setScrollY(max(0, (scroller.contentHeight - scroller.viewportHeight) / 2))
        let scrollYBefore = scroller.scrollY

        scroller.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        scroller.layoutSubtreeIfNeeded()

        #expect(abs(scroller.scrollY - scrollYBefore) < 0.5)
    }
}

@MainActor
@Suite("ACPTranscriptScroller logical navigation")
struct ACPTranscriptScrollerLogicalNavigationTests {
    @Test("Minimap drag mapping stays stable across differently sized messages")
    func minimapDragMapping() {
        let session = ACPSession(id: "mixed-minimap", agentId: "claude", worktreeId: "w", title: "t")
        let short = ACPMessage.systemNotice(id: UUID(), text: "Short message")
        let tall = ACPMessage.agent(id: UUID(), StreamingText(String(repeating: "A long response.\n\n", count: 100)))
        session.replaceTranscriptMessages([short, tall, .systemNotice(id: UUID(), text: "End")])
        session.followsTranscriptTail = true
        var host = makeHost(session: session)
        host.showMinimap = true
        let scroller = ACPTranscriptScrollerView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        let coordinator = ACPTranscriptScroller.Coordinator()
        coordinator.attach(scroller: scroller, host: host)
        scroller.layoutSubtreeIfNeeded()
        scroller.minimap.onNavigate?(0)
        let initialProportion = scroller.minimap.proportion
        let destination = Double(0.5 / (1 - initialProportion))
        #expect(destination < 1)
        scroller.minimap.onNavigationStart?()
        scroller.minimap.onNavigate?(destination)
        let position = scroller.scrollY
        #expect(coordinator.topVisibleMessageIdForTesting == tall.stableId)
        #expect(abs(scroller.minimap.proportion - initialProportion) > 0.01)
        session.transcript.messages.append(.user(id: UUID(), text: "new prompt during drag", attachments: []))
        coordinator.update(host: host)
        scroller.minimap.onNavigate?(destination)
        #expect(abs(scroller.scrollY - position) < 1)
        scroller.minimap.onNavigationEnd?()
    }

    @Test("Minimap drag mapping stays stable while earlier history is loaded")
    func minimapDragDuringBackfill() {
        let session = ACPSession(id: "backfill-minimap", agentId: "claude", worktreeId: "w", title: "t")
        let tall = ACPMessage.agent(id: UUID(), StreamingText(String(repeating: "Long reply.\n\n", count: 100)))
        session.replaceTranscriptMessages([
            .user(id: UUID(), text: "prompt", attachments: []), tall,
            .user(id: UUID(), text: "next", attachments: [])
        ], messageIndexOffset: 100)
        session.followsTranscriptTail = true
        var host = makeHost(session: session)
        host.showMinimap = true
        let scroller = ACPTranscriptScrollerView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        let coordinator = ACPTranscriptScroller.Coordinator()
        coordinator.attach(scroller: scroller, host: host)
        scroller.layoutSubtreeIfNeeded()
        let layout = ACPTranscriptMinimapLayout(messages: session.transcript.messages, offset: 100)
        let destination = Double(layout.fraction(at: 101.5) / (1 - scroller.minimap.proportion))
        #expect(destination < 1)
        scroller.minimap.onNavigationStart?()
        scroller.minimap.onNavigate?(destination)
        #expect(coordinator.topVisibleMessageIdForTesting == tall.stableId)
        session.transcript.prependMessages((0..<100).map { _ in
            .user(id: UUID(), text: "older prompt", attachments: [])
        })
        coordinator.update(host: host)
        scroller.minimap.onNavigate?(destination)
        #expect(coordinator.topVisibleMessageIdForTesting == tall.stableId)
        let position = scroller.scrollY
        scroller.minimap.onNavigationEnd?()
        #expect(abs(scroller.scrollY - position) < 1)
        #expect(!session.followsTranscriptTail)
    }

    @Test("Minimap targets skip plan entries that have no transcript row")
    func minimapSkipsHiddenPlans() {
        let session = ACPSession(id: "plan-minimap", agentId: "claude", worktreeId: "w", title: "t")
        let first = ACPMessage.agent(id: UUID(), StreamingText(String(repeating: "First response.\n\n", count: 80)))
        let last = ACPMessage.agent(id: UUID(), StreamingText(String(repeating: "Last response.\n\n", count: 80)))
        session.replaceTranscriptMessages([first, .plan(id: UUID(), []), last])
        session.followsTranscriptTail = true
        var host = makeHost(session: session)
        host.showMinimap = true
        let scroller = ACPTranscriptScrollerView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        let coordinator = ACPTranscriptScroller.Coordinator()
        coordinator.attach(scroller: scroller, host: host)
        scroller.layoutSubtreeIfNeeded()
        scroller.minimap.onNavigate?(0)
        #expect(coordinator.topVisibleMessageIdForTesting == first.stableId)
        scroller.minimap.onNavigate?(0.5)
        #expect(coordinator.topVisibleMessageIdForTesting == last.stableId)
        #expect(!session.followsTranscriptTail)
    }

    @Test("Minimap navigation leaves tail-follow paused while new messages arrive")
    func minimapNavigationDuringStreaming() throws {
        let session = ACPSession(id: "minimap", agentId: "claude", worktreeId: "w", title: "t")
        let allMessages = messages(200)
        session.replaceTranscriptMessages(allMessages)
        session.transcript.resetWindowToTail()
        session.followsTranscriptTail = true
        var host = makeHost(session: session)
        host.showMinimap = true
        let scroller = ACPTranscriptScrollerView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        let coordinator = ACPTranscriptScroller.Coordinator()
        coordinator.attach(scroller: scroller, host: host)
        scroller.layoutSubtreeIfNeeded()
        scroller.minimap.onNavigate?(0.5)
        #expect(!session.followsTranscriptTail)
        let anchor = coordinator.topVisibleMessageIdForTesting
        #expect(anchor != nil && anchor != allMessages.last?.stableId)
        let position = scroller.scrollY
        session.transcript.messages.append(.systemNotice(id: UUID(), text: "new message"))
        coordinator.update(host: host)
        #expect(!session.followsTranscriptTail)
        #expect(abs(scroller.scrollY - position) < 1)
        #expect(coordinator.topVisibleMessageIdForTesting == anchor)
        scroller.minimap.onNavigate?(1)
        #expect(session.followsTranscriptTail)
        #expect(scroller.distanceFromBottom < 1)
    }

    @Test("Minimap can navigate inside a single response taller than the viewport")
    func minimapNavigatesWithinResponse() {
        let session = ACPSession(id: "long-minimap", agentId: "claude", worktreeId: "w", title: "t")
        session.replaceTranscriptMessages([.agent(id: UUID(), StreamingText(String(repeating: "A paragraph of a long response.\n\n", count: 100)))])
        session.followsTranscriptTail = true
        var host = makeHost(session: session)
        host.showMinimap = true
        let scroller = ACPTranscriptScrollerView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        let coordinator = ACPTranscriptScroller.Coordinator()
        coordinator.attach(scroller: scroller, host: host)
        scroller.layoutSubtreeIfNeeded()
        #expect(scroller.contentHeight > scroller.viewportHeight * 3)
        #expect(scroller.minimap.proportion < 1)
        scroller.minimap.onNavigate?(0.5)
        #expect(!session.followsTranscriptTail)
        #expect(scroller.scrollY > scroller.viewportHeight)
        #expect(scroller.distanceFromBottom > scroller.viewportHeight)
    }

    private func messages(_ count: Int) -> [ACPMessage] {
        (0..<count).map { index in
            .systemNotice(id: UUID(), text: "message \(index)")
        }
    }

    /// Regression test for the Codex findings about compaction inside an
    /// expanded bundle. While the whole bundle was one tiled row, the row
    /// under the viewport could only be mapped back to a message by scaling
    /// a fraction of the row's height across its member count — so a single
    /// tall card threw the estimate off, the window recentered on the wrong
    /// index, and the card being read was trimmed away underneath the
    /// reader. Now each member is its own row with its own single-message
    /// span, so the mapping is exact and the assertion can be exact too:
    /// the very card at the top of the viewport is still there afterwards.
    @Test("settling deep inside an expanded bundle keeps the exact card under the viewport")
    func settlingInsideExpandedGroupKeepsVisibleMemberInWindow() throws {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        let leading = messages(10)
        let toolCalls: [ACPMessage] = (0..<150).map { index in
            .toolCall(.init(
                toolCallId: "tc-\(index)", title: "Read file \(index)", kind: "read", status: "completed"
            ))
        }
        let trailing = messages(40)
        session.replaceTranscriptMessages(leading + toolCalls + trailing)
        // A window spanning the whole transcript unconditionally satisfies
        // `settleUserScroll`'s "window has grown past maxVisibleRows" gate,
        // regardless of how a real fling would have grown it. The total
        // message count must comfortably exceed `maxVisibleRows` by more
        // than `tailWindow`, or `setVisibleWindow(around:)`'s own
        // `latestHead` cap (`messages.count - maxVisibleRows`) clamps
        // `visibleHead` near 0 regardless of the target index, making the
        // old bug and the fix indistinguishable.
        session.transcript.visibleHead = 0
        session.transcript.visibleTail = leading.count + toolCalls.count + trailing.count
        session.followsTranscriptTail = false
        var host = makeHost(session: session)
        host.collapsesFinishedToolCalls = true
        let scroller = ACPTranscriptScrollerView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let coordinator = ACPTranscriptScroller.Coordinator()
        coordinator.setToolCallGroupExpandedForTesting(true, memberStableIds: toolCalls.map(\.stableId))
        coordinator.attach(scroller: scroller, host: host)
        scroller.layoutSubtreeIfNeeded()

        // Park the viewport exactly on one deep member's own row. Its local
        // index (10 leading + 100) is comfortably past
        // `ACPTranscript.tailWindow`, so recentering on it is
        // distinguishable from recentering on the bundle's start.
        let target = toolCalls[100]
        let targetFrame = try #require(coordinator.rowFrameForTesting(id: target.stableId))
        scroller.contentView.setBoundsOrigin(NSPoint(x: 0, y: targetFrame.minY))
        scroller.reflectScrolledClipView(scroller.contentView)
        #expect(coordinator.topVisibleMessageIdForTesting == target.stableId)

        coordinator.settleUserScrollForTesting()

        // The window recentered on the card actually being read — it is
        // still in the window, and still the row under the viewport.
        let targetIndex = leading.count + 100
        #expect(session.transcript.visibleHead <= targetIndex)
        #expect(session.transcript.visibleTailBound > targetIndex)
        #expect(session.transcript.visibleHead > ACPTranscript.tailWindow)
        #expect(coordinator.topVisibleMessageIdForTesting == target.stableId)
    }

    @Test("logical position never moves backward when scrolling across an expanded bundle's header")
    func logicalPositionIsMonotonicAcrossExpandedHeader() throws {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        let leading = messages(3)
        let toolCalls: [ACPMessage] = (0..<6).map { index in
            .toolCall(.init(
                toolCallId: "tc-\(index)",
                title: "Read file \(index)",
                kind: "read",
                status: "completed",
                content: String(repeating: "output line \(index)\n", count: 12)
            ))
        }
        session.replaceTranscriptMessages(leading + toolCalls)
        session.transcript.visibleHead = 0
        session.transcript.visibleTail = nil
        session.followsTranscriptTail = false
        var host = makeHost(session: session)
        host.collapsesFinishedToolCalls = true
        let scroller = ACPTranscriptScrollerView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let coordinator = ACPTranscriptScroller.Coordinator()
        coordinator.setToolCallGroupExpandedForTesting(true, memberStableIds: toolCalls.map(\.stableId))
        coordinator.attach(scroller: scroller, host: host)
        scroller.layoutSubtreeIfNeeded()

        // Sweep from just above the header down through the first member.
        let headerFrame = try #require(coordinator.rowFrameForTesting(id: "tcg-" + toolCalls[0].stableId))
        let firstMemberFrame = try #require(coordinator.rowFrameForTesting(id: toolCalls[0].stableId))
        #expect(firstMemberFrame.minY > headerFrame.minY)

        var positions: [CGFloat] = []
        var y = max(0, headerFrame.minY - 10)
        let end = firstMemberFrame.minY + firstMemberFrame.height
        while y <= end {
            positions.append(try #require(coordinator.globalMessagePositionForTesting(at: y)))
            y += 4
        }

        // The header stands for no message, so the position may hold
        // steady across it, but it must never run ahead and then come back.
        for (previous, next) in zip(positions, positions.dropFirst()) {
            #expect(next >= previous - 0.0001, "logical position went backward: \(previous) -> \(next)")
        }
    }

    @Test("toggling a mounted bundle mounts its member rows without a model update")
    func togglingExpansionRetilesMountedRow() throws {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        let toolCalls: [ACPMessage] = (0..<5).map { index in
            .toolCall(.init(
                toolCallId: "tc-\(index)", title: "Read file \(index)", kind: "read", status: "completed"
            ))
        }
        session.replaceTranscriptMessages(toolCalls)
        session.transcript.visibleHead = 0
        session.transcript.visibleTail = nil
        var host = makeHost(session: session)
        host.collapsesFinishedToolCalls = true
        let scroller = ACPTranscriptScrollerView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let coordinator = ACPTranscriptScroller.Coordinator()
        coordinator.attach(scroller: scroller, host: host)
        scroller.layoutSubtreeIfNeeded()

        let groupId = "tcg-" + toolCalls[0].stableId
        let collapsedHeaderHeight = try #require(coordinator.rowFrameForTesting(id: groupId)).height
        // Collapsed, the members are not tiled at all.
        #expect(coordinator.rowFrameForTesting(id: toolCalls[3].stableId) == nil)

        // Flip the store after mount, exactly as the row's own disclosure
        // button does. Expansion decides the row LIST, so the store must
        // drive a fresh fold on its own — nothing else (no message change,
        // no width change) calls `update(host:)` here.
        coordinator.setToolCallGroupExpandedForTesting(true, memberStableIds: toolCalls.map(\.stableId))
        scroller.layoutSubtreeIfNeeded()

        // Each member is now its own tiled row, and the header stayed put
        // at the same id and the same size.
        for toolCall in toolCalls {
            #expect(coordinator.rowFrameForTesting(id: toolCall.stableId) != nil)
        }
        #expect(try #require(coordinator.rowFrameForTesting(id: groupId)).height == collapsedHeaderHeight)
    }

    private func attach(
        session: ACPSession,
        size: NSSize = NSSize(width: 600, height: 400)
    ) throws -> (ACPTranscriptScroller.Coordinator, ACPTranscriptScrollerView, NSScroller) {
        let host = makeHost(session: session)
        let scroller = ACPTranscriptScrollerView(frame: NSRect(origin: .zero, size: size))
        let coordinator = ACPTranscriptScroller.Coordinator()
        coordinator.attach(scroller: scroller, host: host)
        scroller.layoutSubtreeIfNeeded()
        return (coordinator, scroller, try #require(scroller.verticalScroller))
    }

    private func commit(_ value: Double, through scroller: NSScroller) {
        scroller.doubleValue = value
        _ = scroller.sendAction(scroller.action, to: scroller.target)
    }

    @Test("a released historical position swaps a bounded window and aligns its target")
    func loadedHistoricalJump() throws {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        let allMessages = messages(200)
        session.replaceTranscriptMessages(allMessages)
        session.transcript.resetWindowToTail()
        session.followsTranscriptTail = true
        let (coordinator, _, nativeScroller) = try attach(session: session)

        commit(0.5, through: nativeScroller)

        // 400pt / 96pt leaves a maximum logical top of 195.833; halfway
        // rounds to global/local message 98. One 30-row page is preloaded.
        #expect(!session.followsTranscriptTail)
        #expect(session.transcript.visibleHead == 68)
        #expect(session.transcript.visibleTail == 158)
        #expect(coordinator.pendingLogicalTargetGlobalIndexForTesting == nil)
        #expect(coordinator.topVisibleMessageIdForTesting == allMessages[98].stableId)
    }

    @Test("a release into the unmaterialized prefix waits for backfill")
    func queuedHydrationJump() async throws {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        let allMessages = messages(200)
        session.replaceTranscriptMessages(Array(allMessages.suffix(30)), messageIndexOffset: 170)
        session.transcript.visibleHead = 0
        session.transcript.visibleTail = nil
        session.followsTranscriptTail = true
        let (coordinator, _, nativeScroller) = try attach(session: session)

        commit(0.25, through: nativeScroller)

        #expect(!session.followsTranscriptTail)
        #expect(coordinator.pendingLogicalTargetGlobalIndexForTesting == 49)

        session.prependTranscriptMessages(Array(allMessages.prefix(170)))
        coordinator.update(host: makeHost(session: session))

        // `update(host:)` is the NSViewRepresentable update boundary in
        // production. Resolving must defer its published window mutation
        // until that synchronous update has returned.
        #expect(coordinator.pendingLogicalTargetGlobalIndexForTesting == 49)
        await Task.yield()

        #expect(coordinator.pendingLogicalTargetGlobalIndexForTesting == nil)
        #expect(session.transcript.visibleHead == 19)
        #expect(session.transcript.visibleTail == 109)
        #expect(coordinator.topVisibleMessageIdForTesting == allMessages[49].stableId)
    }

    @Test("a later user scroll cancels a queued hydration jump")
    func userScrollCancelsQueuedHydrationJump() async throws {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        let allMessages = messages(200)
        session.replaceTranscriptMessages(Array(allMessages.suffix(30)), messageIndexOffset: 170)
        session.transcript.visibleHead = 0
        session.transcript.visibleTail = nil
        session.followsTranscriptTail = true
        let (coordinator, scroller, nativeScroller) = try attach(session: session)

        commit(0.25, through: nativeScroller)
        #expect(coordinator.pendingLogicalTargetGlobalIndexForTesting == 49)

        // A wheel/trackpad scroll in the materialized tail is newer user
        // intent than the queued release into unhydrated history.
        NotificationCenter.default.post(
            name: NSScrollView.willStartLiveScrollNotification, object: scroller
        )
        scroller.contentView.setBoundsOrigin(NSPoint(x: 0, y: 0))
        scroller.reflectScrolledClipView(scroller.contentView)
        #expect(coordinator.pendingLogicalTargetGlobalIndexForTesting == nil)

        session.prependTranscriptMessages(Array(allMessages.prefix(170)))
        coordinator.update(host: makeHost(session: session))
        await Task.yield()

        // Backfill keeps the currently viewed tail window instead of
        // reviving the stale jump to message 49.
        #expect(session.transcript.visibleHead == 170)
        #expect(session.transcript.visibleTailBound == 200)
    }

    @Test("tail-only scrolling remembers a global anchor index")
    func tailOnlyScrollRemembersGlobalAnchorIndex() throws {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        let allMessages = messages(200)
        session.replaceTranscriptMessages(Array(allMessages.suffix(30)), messageIndexOffset: 170)
        session.transcript.visibleHead = 0
        session.transcript.visibleTail = nil
        session.followsTranscriptTail = false
        var remembered: (id: String?, index: Int?, followsTail: Bool)?
        let host = makeHost(session: session) { id, index, followsTail in
            remembered = (id, index, followsTail)
        }
        let scroller = ACPTranscriptScrollerView(
            frame: NSRect(x: 0, y: 0, width: 600, height: 400)
        )
        let coordinator = ACPTranscriptScroller.Coordinator()
        coordinator.attach(scroller: scroller, host: host)
        scroller.layoutSubtreeIfNeeded()

        NotificationCenter.default.post(
            name: NSScrollView.willStartLiveScrollNotification, object: scroller
        )
        scroller.contentView.setBoundsOrigin(NSPoint(x: 0, y: 0))
        scroller.reflectScrolledClipView(scroller.contentView)

        let anchor = try #require(remembered)
        let anchorId = try #require(anchor.id)
        let anchorIndex = try #require(anchor.index)
        let localIndex = try #require(
            session.transcript.messages.firstIndex { $0.stableId == anchorId }
        )
        #expect(anchorIndex == 170 + localIndex)
        #expect(!anchor.followsTail)
    }

    @Test("releasing at the logical end resumes the live tail")
    func tailJump() throws {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        session.replaceTranscriptMessages(messages(200))
        session.transcript.setVisibleWindow(containing: 40)
        session.followsTranscriptTail = false
        let (coordinator, scroller, nativeScroller) = try attach(session: session)

        commit(1, through: nativeScroller)

        _ = coordinator // Retain the weak callback owner through the action.
        #expect(session.followsTranscriptTail)
        #expect(session.transcript.visibleHead == 170)
        #expect(session.transcript.visibleTail == nil)
        #expect(scroller.distanceFromBottom < 1)
    }

    @Test("AppKit head pagination keeps the opposite edge during a fling")
    func headPaginationGrowsWithoutResettingTheWindow() throws {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        session.replaceTranscriptMessages(messages(200))
        session.transcript.setVisibleWindow(containing: 70)
        session.followsTranscriptTail = false
        let (coordinator, scroller, _) = try attach(session: session)

        NotificationCenter.default.post(
            name: NSScrollView.willStartLiveScrollNotification, object: scroller
        )
        scroller.contentView.setBoundsOrigin(NSPoint(x: 0, y: 0))
        scroller.reflectScrolledClipView(scroller.contentView)

        _ = coordinator // Retain the weak callback owner through the scroll.
        #expect(session.transcript.visibleHead == 40)
        #expect(session.transcript.visibleTail == 160)
        #expect(
            session.transcript.visibleTailBound - session.transcript.visibleHead
                == ACPTranscript.maxVisibleRows + ACPTranscript.tailWindow
        )
    }

    @Test("AppKit tail pagination keeps the opposite edge during a fling")
    func tailPaginationGrowsWithoutResettingTheWindow() throws {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        session.replaceTranscriptMessages(messages(200))
        session.transcript.setVisibleWindow(containing: 40)
        session.followsTranscriptTail = false
        let (coordinator, scroller, _) = try attach(session: session)

        NotificationCenter.default.post(
            name: NSScrollView.willStartLiveScrollNotification, object: scroller
        )
        let bottom = max(0, scroller.contentHeight - scroller.viewportHeight)
        scroller.contentView.setBoundsOrigin(NSPoint(x: 0, y: bottom - 1))
        scroller.reflectScrolledClipView(scroller.contentView)
        scroller.contentView.setBoundsOrigin(NSPoint(x: 0, y: bottom))
        scroller.reflectScrolledClipView(scroller.contentView)

        _ = coordinator // Retain the weak callback owner through the scroll.
        #expect(session.transcript.visibleHead == 40)
        #expect(session.transcript.visibleTail == 160)
        #expect(
            session.transcript.visibleTailBound - session.transcript.visibleHead
                == ACPTranscript.maxVisibleRows + ACPTranscript.tailWindow
        )
    }

    @Test("reaching the live tail does not issue a programmatic scroll during rebound")
    func reachingLiveTailDoesNotScrollProgrammatically() throws {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "w", title: "t")
        session.replaceTranscriptMessages(messages(200))
        session.transcript.resetWindowToTail()
        session.transcript.freezeVisibleTail()
        session.followsTranscriptTail = false
        let (coordinator, scroller, _) = try attach(session: session)

        NotificationCenter.default.post(
            name: NSScrollView.willStartLiveScrollNotification, object: scroller
        )
        let bottom = max(0, scroller.contentHeight - scroller.viewportHeight)
        let callsBefore = scroller.scrollToBottomCallCountForTesting
        scroller.contentView.setBoundsOrigin(NSPoint(x: 0, y: bottom - 1))
        scroller.reflectScrolledClipView(scroller.contentView)
        scroller.contentView.setBoundsOrigin(NSPoint(x: 0, y: bottom))
        scroller.reflectScrolledClipView(scroller.contentView)

        #expect(session.followsTranscriptTail)
        #expect(scroller.scrollToBottomCallCountForTesting == callsBefore)
        _ = coordinator // Retain the weak callback owner through the scroll.
    }
}

@Suite("ACPTranscriptScroller policies")
struct ACPTranscriptScrollerPolicyTests {
    @Test("head step fires near the top when older rows exist")
    func headStep() {
        #expect(ACPTranscriptScroller.shouldStepHeadBack(
            visibleHead: 30, scrollY: 800, threshold: 1500))
        #expect(!ACPTranscriptScroller.shouldStepHeadBack(
            visibleHead: 0, scrollY: 800, threshold: 1500))
        #expect(!ACPTranscriptScroller.shouldStepHeadBack(
            visibleHead: 30, scrollY: 2000, threshold: 1500))
    }

    /// Pagination is geometric, not event-gated. `NSApp.currentEvent` is only
    /// the scroll event while the bounds change happens inside event
    /// dispatch, and under `NSScrollView`'s responsive scrolling it usually
    /// does not: 97% of scroll ticks measured in the running app classified
    /// as not user-driven, which left the user parked at the top of the
    /// render window waiting seconds for a tick to coincide with a
    /// recognizable event before older messages loaded at all.
    @Test("head step does not wait for a recognizable user event")
    func headStepIsNotEventGated() {
        // The exact state a trackpad fling leaves behind: at the top of the
        // window, older rows available, and no fresh event to be found.
        #expect(ACPTranscriptScroller.shouldStepHeadBack(
            visibleHead: 30, scrollY: 0, threshold: 1500))
        #expect(!ACPUserScrollEvent.isUserDriven(nil))
    }

    @Test("a head step already awaiting its compensating update does not queue another")
    func headStepIsLatchedUntilTheNextUpdate() {
        // `stepHeadBack` mutates `visibleHead` synchronously, but the
        // compensating prepend only lands on the NEXT SwiftUI update. Every
        // intervening scroll tick still sees a positive `visibleHead` and a
        // `scrollY` under threshold, so without a latch a single flick near
        // the head queues several steps that arrive as one 60-150 row
        // insertion measured in a single synchronous pass.
        #expect(!ACPTranscriptScroller.shouldStepHeadBack(
            visibleHead: 30, scrollY: 800, threshold: 1500,
            hasPendingHeadStep: true))
        #expect(ACPTranscriptScroller.shouldStepHeadBack(
            visibleHead: 30, scrollY: 800, threshold: 1500,
            hasPendingHeadStep: false))
    }

    @Test("tail step fires near the bottom when newer rows are hidden and the user is scrolling down")
    func tailStep() {
        #expect(ACPTranscriptScroller.shouldStepTailForward(
            visibleTail: 100, messageCount: 200, distanceFromBottom: 900,
            threshold: 1500,
            previousScrollY: 1000, newScrollY: 1050))
        #expect(!ACPTranscriptScroller.shouldStepTailForward(
            visibleTail: 200, messageCount: 200, distanceFromBottom: 900,
            threshold: 1500,
            previousScrollY: 1000, newScrollY: 1050))
        #expect(!ACPTranscriptScroller.shouldStepTailForward(
            visibleTail: 100, messageCount: 200, distanceFromBottom: 5000,
            threshold: 1500,
            previousScrollY: 1000, newScrollY: 1050))
    }

    @Test("tail step does not fire while the user is scrolling up, even within threshold")
    func tailStepWithholdsOnUpwardScroll() {
        // Same visibleTail/messageCount/distanceFromBottom/isUserDriven/threshold
        // as the passing case in `tailStep`, but the offset moved UP
        // (newScrollY < previousScrollY) — browsing older content should not
        // page in hidden newer messages.
        #expect(!ACPTranscriptScroller.shouldStepTailForward(
            visibleTail: 100, messageCount: 200, distanceFromBottom: 900,
            threshold: 1500,
            previousScrollY: 1050, newScrollY: 1000))
    }

    @Test("tail step withholds when direction is unknown (no previous offset yet)")
    func tailStepWithholdsWithoutPreviousOffset() {
        #expect(!ACPTranscriptScroller.shouldStepTailForward(
            visibleTail: 100, messageCount: 200, distanceFromBottom: 900,
            threshold: 1500,
            previousScrollY: nil, newScrollY: 1050))
    }

    @Test("tail step ignores sub-epsilon jitter as downward movement")
    func tailStepWithholdsOnJitter() {
        // A change smaller than `ACPScrollDirectionClassifier.upwardEpsilon`
        // (0.5pt) must not be treated as a deliberate downward scroll.
        #expect(!ACPTranscriptScroller.shouldStepTailForward(
            visibleTail: 100, messageCount: 200, distanceFromBottom: 900,
            threshold: 1500,
            previousScrollY: 1000, newScrollY: 1000.2))
    }

    @Test("head step threshold scales with viewport but has a floor")
    func threshold() {
        #expect(ACPTranscriptScroller.headStepThreshold(viewportHeight: 500) == 1500)
        #expect(ACPTranscriptScroller.headStepThreshold(viewportHeight: 900) == 1800)
    }
}

/// Scrollbar track clicks arrive as plain `.leftMouseDown` events, which
/// `ACPUserScrollEvent.isUserDriven` rejects. `handleScroll` therefore uses a
/// general input gate for verified track hits, while its separate
/// `isHeadPaginationDriven` classification only accepts upward track movement
/// when deciding whether to pause tail-follow.
///
/// Once a track interaction passes the gate, pagination follows geometry:
/// downward movement can expose newer messages and upward movement can expose
/// older messages, independent of whether AppKit delivered a scroll event.
///
/// `handleScroll` itself is a private, `NSApp.currentEvent`-driven method
/// that needs a real `NSEvent` routed through an actual window's view
/// hierarchy (for `isScrollbarTrackMouseDown`'s hit-test) to exercise for
/// real — not something a headless unit test can synthesize. These tests
/// instead exercise the pure `nonisolated static` predicates directly
/// (`ACPUserScrollEvent.isScrollInput`, `isHeadPaginationDriven`,
/// `ACPScrollDirectionClassifier.decide`, `ACPTranscriptScroller.shouldStepHeadBack`/
/// `shouldStepTailForward`), composed exactly the way `handleScroll` composes
/// them, which is why those predicates are `nonisolated static` in the first
/// place.
@Suite("ACPTranscriptScroller scrollbar-track click classification")
struct ACPTranscriptScrollerScrollbarTrackClickTests {
    private static let threshold: CGFloat = 1500

    @Test("an upward scrollbar-track click pauses tail-follow, same as a live scroll gesture")
    func scrollbarTrackClickPausesTailFollow() {
        // A track click landing above the current position: previousMinY
        // 2000 -> newMinY 100, a genuine scrollbar hit.
        let isHeadPaginationDriven = ACPUserScrollEvent.isHeadPaginationDriven(
            .leftMouseDown, previousMinY: 2000, newMinY: 100, isScrollbarTrackHit: true
        )
        #expect(isHeadPaginationDriven)

        let decision = ACPScrollDirectionClassifier.decide(
            previousOffsetY: 2000, newOffsetY: 100,
            viewportHeight: 400, contentHeight: 5000,
            isRestoring: false, isUserDriven: isHeadPaginationDriven
        )
        #expect(decision == .userScrolledUp)
    }

    @Test("a scrollbar-track click away from the track does not pause tail-follow")
    func nonScrollbarClickDoesNotPauseTailFollow() {
        // Same geometry as the passing case above, but the click did not
        // land on the scrollbar (e.g. a transcript control).
        let isHeadPaginationDriven = ACPUserScrollEvent.isHeadPaginationDriven(
            .leftMouseDown, previousMinY: 2000, newMinY: 100, isScrollbarTrackHit: false
        )
        #expect(!ACPUserScrollEvent.isScrollInput(.leftMouseDown, isScrollbarTrackHit: false))
        #expect(!isHeadPaginationDriven)

        let decision = ACPScrollDirectionClassifier.decide(
            previousOffsetY: 2000, newOffsetY: 100,
            viewportHeight: 400, contentHeight: 5000,
            isRestoring: false, isUserDriven: isHeadPaginationDriven
        )
        #expect(decision == .noChange)
    }

    @Test("a scrollbar-track click that does not move the geometry upward does not pause tail-follow")
    func scrollbarClickWithoutUpwardMovementDoesNotPauseTailFollow() {
        // Downward or no-op track click: geometry did not move up.
        let isHeadPaginationDriven = ACPUserScrollEvent.isHeadPaginationDriven(
            .leftMouseDown, previousMinY: 100, newMinY: 2000, isScrollbarTrackHit: true
        )
        #expect(ACPUserScrollEvent.isScrollInput(.leftMouseDown, isScrollbarTrackHit: true))
        #expect(!isHeadPaginationDriven)
        #expect(ACPTranscriptScroller.shouldStepTailForward(
            visibleTail: 100, messageCount: 200, distanceFromBottom: 900,
            threshold: Self.threshold,
            previousScrollY: 1000, newScrollY: 1050
        ))

        let decision = ACPScrollDirectionClassifier.decide(
            previousOffsetY: 100, newOffsetY: 2000,
            viewportHeight: 400, contentHeight: 5000,
            isRestoring: false, isUserDriven: isHeadPaginationDriven
        )
        #expect(decision == .noChange)
    }

    /// However the viewport got near the top of the render window — a track
    /// click, a trackpad fling whose events were never seen, a restored
    /// anchor — older rows load. The event classification that decides
    /// whether to PAUSE tail-follow does not decide this.
    @Test("head pagination follows the geometry, whatever the click was")
    func headPaginationIsGeometricNotEventClassified() {
        for isScrollbarTrackHit in [true, false] {
            let isHeadPaginationDriven = ACPUserScrollEvent.isHeadPaginationDriven(
                .leftMouseDown, previousMinY: 2000, newMinY: 100,
                isScrollbarTrackHit: isScrollbarTrackHit
            )
            #expect(isHeadPaginationDriven == isScrollbarTrackHit)
            // Same answer either way: the viewport is near the top and older
            // rows exist.
            #expect(ACPTranscriptScroller.shouldStepHeadBack(
                visibleHead: 30, scrollY: 100, threshold: Self.threshold
            ))
        }
    }

    /// Tail pagination's intent signal is the direction the viewport moved,
    /// not the event that moved it: a click that jumps DOWN the document
    /// pages in newer messages, one that jumps up does not.
    @Test("tail pagination follows the direction of travel, not the event")
    func tailPaginationFollowsDirectionOfTravel() {
        #expect(ACPTranscriptScroller.shouldStepTailForward(
            visibleTail: 100, messageCount: 200, distanceFromBottom: 900,
            threshold: Self.threshold,
            previousScrollY: 2000, newScrollY: 2050
        ))
        #expect(!ACPTranscriptScroller.shouldStepTailForward(
            visibleTail: 100, messageCount: 200, distanceFromBottom: 900,
            threshold: Self.threshold,
            previousScrollY: 2050, newScrollY: 2000
        ))
    }
}
