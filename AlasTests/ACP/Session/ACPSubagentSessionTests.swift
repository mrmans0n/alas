import Foundation
import Testing
@testable import Alas

@MainActor
@Suite("ACP subagent sessions")
struct ACPSubagentSessionTests {
    // MARK: - Parent row

    @Test("a spawn appends one subagent row to the parent transcript")
    func spawnAppendsRow() {
        let session = makeSession()
        let dirty = session.apply(.subagentSpawned(.init(
            subagentSessionId: "child-1",
            name: "Explore",
            task: "Find the router",
            capabilities: .cancellable)))

        #expect(dirty == [0])
        #expect(session.transcript.messages.count == 1)
        let descriptor = try? #require(subagentRowDescriptor(in: session, at: 0))
        #expect(descriptor?.subagentSessionId == "child-1")
        #expect(descriptor?.name == "Explore")
        #expect(descriptor?.task == "Find the router")
        #expect(descriptor?.state == .running)
        #expect(descriptor?.capabilities.supportsCancel == true)
        #expect(session.subagentRun("child-1")?.isRunning == true)
    }

    @Test("a repeated spawn neither duplicates the row nor resets the child")
    func repeatedSpawnIsIdempotent() {
        let session = makeSession()
        session.apply(.subagentSpawned(.init(subagentSessionId: "child-1", name: "Explore")))
        session.apply(.subagentStateUpdate(.init(subagentSessionId: "child-1", state: .completed)))
        let dirty = session.apply(.subagentSpawned(.init(subagentSessionId: "child-1", name: "Explore")))

        #expect(dirty.isEmpty)
        #expect(session.transcript.messages.count == 1)
        #expect(session.subagentRun("child-1")?.state == .completed)
    }

    @Test("a terminal state marks the row and stops the child")
    func terminalStateUpdatesRow() {
        let session = makeSession()
        session.apply(.subagentSpawned(.init(subagentSessionId: "child-1", name: "Explore")))
        let dirty = session.apply(.subagentStateUpdate(.init(
            subagentSessionId: "child-1", state: .failed)))

        #expect(dirty == [0])
        #expect(session.subagentRun("child-1")?.isRunning == false)
        let descriptor = try? #require(subagentRowDescriptor(in: session, at: 0))
        #expect(descriptor?.state == .failed)
        #expect(ACPSubagentRowPolicy.showsSpinner(state: .failed) == false)
        guard case .toolCall(let row) = session.transcript.messages[0] else {
            Issue.record("expected a tool-call row")
            return
        }
        #expect(row.status == "failed")
        #expect(row.executionFinishedAt != nil)
    }

    @Test("a failure's diagnostic text is preserved and survives a persist round trip")
    func failureDiagnosticIsPreservedAndPersisted() throws {
        let session = makeSession()
        session.apply(.subagentSpawned(.init(subagentSessionId: "child-1", name: "Explore")))
        session.apply(.subagentStateUpdate(.init(
            subagentSessionId: "child-1", state: .failed, error: "rate limited")))

        #expect(session.subagentRun("child-1")?.lastError == "rate limited")
        let descriptor = try #require(subagentRowDescriptor(in: session, at: 0))
        #expect(descriptor.lastError == "rate limited")

        // Round-trips through the same metadata encode/decode the row
        // itself already relies on for name/task/state.
        let toolCall = descriptor.toolCall(executionStartedAt: nil, executionFinishedAt: nil)
        let encoded = try JSONEncoder().encode(toolCall)
        let decoded = try JSONDecoder().decode(ACPMessage.ToolCall.self, from: encoded)
        #expect(ACPSubagentRowDescriptor(toolCall: decoded)?.lastError == "rate limited")
    }

    @Test("a later update without its own error keeps the earlier diagnostic")
    func failureDiagnosticIsSticky() {
        let session = makeSession()
        session.apply(.subagentSpawned(.init(subagentSessionId: "child-1")))
        session.apply(.subagentStateUpdate(.init(
            subagentSessionId: "child-1", state: .failed, error: "network error")))
        // A housekeeping update for the SAME terminal state, carrying no
        // error of its own (the standard shape, not OpenCode's).
        session.apply(.subagentStateUpdate(.init(subagentSessionId: "child-1", state: .failed)))

        #expect(session.subagentRun("child-1")?.lastError == "network error")
    }

    @Test("a resumed child's next failure does not show the previous failure's reason")
    func resumeClearsFailureDiagnostic() {
        let session = makeSession()
        session.apply(.subagentSpawned(.init(subagentSessionId: "child-1")))
        session.apply(.subagentStateUpdate(.init(
            subagentSessionId: "child-1", state: .failed, error: "network error")))
        session.apply(.subagentStateUpdate(.init(subagentSessionId: "child-1", state: .running)))
        session.apply(.subagentStateUpdate(.init(subagentSessionId: "child-1", state: .failed)))

        #expect(session.subagentRun("child-1")?.lastError == nil)
    }

    @Test("a state update for an unknown child changes nothing")
    func unknownChildStateIsIgnored() {
        let session = makeSession()
        let dirty = session.apply(.subagentStateUpdate(.init(
            subagentSessionId: "ghost", state: .completed)))
        #expect(dirty.isEmpty)
        #expect(session.transcript.messages.isEmpty)
    }

    @Test("a permission decision for a registered child updates its own transcript, not the parent's")
    func permissionDecisionRoutesToChildTranscript() throws {
        let session = makeSession()
        session.apply(.subagentSpawned(.init(subagentSessionId: "child-1", name: "Explore")))

        let index = session.mergePermissionDecision(
            toolCall: .init(toolCallId: "tc-1", title: "Run command", kind: "execute", status: "pending"),
            presentation: nil,
            chosenOption: nil,
            mcpServerName: nil,
            wasCancelled: true,
            subagentSessionId: "child-1")

        #expect(index != nil)
        // The parent transcript still holds only the one synthetic
        // subagent row — no duplicate, no orphaned parent-level card.
        #expect(session.transcript.messages.count == 1)
        guard case .toolCall(let parentRow) = session.transcript.messages[0] else {
            Issue.record("expected the parent's row to stay the synthetic subagent row")
            return
        }
        #expect(ACPSubagentRowDescriptor(toolCall: parentRow)?.subagentSessionId == "child-1")

        let run = try #require(session.subagentRun("child-1"))
        #expect(run.messages.count == 1)
        guard case .toolCall(let childRow) = run.messages[0] else {
            Issue.record("expected the permission decision's row in the child's own transcript")
            return
        }
        #expect(childRow.toolCallId == "tc-1")
        #expect(childRow.status == "canceled")
    }

    enum ChildRow: Sendable { case existingRow, noRow }

    @Test("a child's approval patch becomes its row's proposed diff", arguments: [ChildRow.existingRow, .noRow])
    func childPermissionPreviewBecomesProposedDiff(_ childRow: ChildRow) throws {
        let session = makeSession()
        session.apply(.subagentSpawned(.init(subagentSessionId: "child-1", name: "Explore")))
        if childRow == .existingRow {
            session.applySubagentUpdate(
                .toolCall(.init(toolCallId: "tc-1", title: "Edit", kind: "edit", status: "pending")),
                subagentSessionId: "child-1")
        }
        let parentBefore = session.transcript.messages
        let patch = ACPSessionTests.gitPatch()

        let index = session.mergePermissionDecision(
            toolCall: .init(toolCallId: "tc-1", title: "Edit", kind: "edit",
                            content: [ACPSessionTests.patchItem(patch)]),
            presentation: nil,
            chosenOption: .init(optionId: "allow", name: "Allow", kind: "allow_once"),
            mcpServerName: nil,
            wasCancelled: false,
            subagentSessionId: "child-1")

        #expect(index == 0)
        #expect(session.transcript.messages == parentBefore)
        let row = try #require(session.toolCall(id: "tc-1", sessionId: "child-1"))
        #expect(row.diffs.map(\.source) == [.permissionRequest])
        #expect(row.diffs.first?.patch == patch)
    }

    @Test("a replayed child tool call without a patch keeps the row's stored diffs",
          arguments: [ACPToolCallDiff.Source.toolCall, .permissionRequest])
    func replayedChildToolCallKeepsDiffs(_ source: ACPToolCallDiff.Source) throws {
        let session = makeSession()
        session.apply(.subagentSpawned(.init(subagentSessionId: "child-1", name: "Explore")))
        let patchContent = [ACPSessionTests.patchItem(ACPSessionTests.gitPatch())]
        if source == .toolCall {
            session.applySubagentUpdate(
                .toolCall(.init(toolCallId: "tc-1", title: "Edit", kind: "edit", status: "in_progress",
                                content: patchContent)),
                subagentSessionId: "child-1")
        } else {
            _ = session.mergePermissionDecision(
                toolCall: .init(toolCallId: "tc-1", title: "Edit", kind: "edit", content: patchContent),
                presentation: nil, chosenOption: nil, mcpServerName: nil, wasCancelled: false,
                subagentSessionId: "child-1")
        }
        let before = try #require(session.toolCall(id: "tc-1", sessionId: "child-1"))
        #expect(before.diffs.map(\.source) == [source])

        session.beginSuppressedReplaySideEffects()
        _ = session.applySubagentReplayedUpdate(
            .toolCall(.init(toolCallId: "tc-1", title: "Edit", kind: "edit", status: "in_progress")),
            subagentSessionId: "child-1")
        session.endSuppressedReplaySideEffects()

        #expect(session.toolCall(id: "tc-1", sessionId: "child-1")?.diffs == before.diffs)
    }

    @Test("a live tool-call creation merges into a child's own permission placeholder instead of duplicating it")
    func liveToolCallMergesIntoChildPermissionPlaceholder() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.mergePermissionDecision(
            toolCall: .init(toolCallId: "tc-1", title: "Run command", kind: "execute", status: "pending"),
            facts: AnyCodable(["permission": AnyCodable(true)]),
            wasCancelled: false)
        #expect(run.messages.count == 1)

        // The normal `.toolCall` creation event for the SAME id follows —
        // it must merge into the placeholder, not append a second row.
        run.apply(.toolCall(.init(
            toolCallId: "tc-1", title: "Run command", kind: "execute", status: "in_progress")))

        #expect(run.messages.count == 1)
        guard case .toolCall(let toolCall) = run.messages[0] else {
            Issue.record("expected the row to be merged in place")
            return
        }
        #expect(toolCall.status == "in_progress")
        #expect(toolCall.executionStartedAt != nil)
    }

    // MARK: - Child transcript

    @Test("child output lands in the child transcript, never the parent's")
    func childOutputStaysInTheChild() {
        let session = makeSession()
        session.apply(.subagentSpawned(.init(subagentSessionId: "child-1")))
        session.applySubagentUpdate(.agentMessageChunk(.text("hello ")), subagentSessionId: "child-1")
        session.applySubagentUpdate(.agentMessageChunk(.text("world")), subagentSessionId: "child-1")
        session.applySubagentUpdate(
            .toolCall(.init(toolCallId: "t1", title: "Read", kind: "read", status: "in_progress")),
            subagentSessionId: "child-1")
        session.applySubagentUpdate(
            .toolCallUpdate(.init(toolCallId: "t1", status: "completed")),
            subagentSessionId: "child-1")

        // The parent still holds exactly the one subagent row.
        #expect(session.transcript.messages.count == 1)

        let run = try? #require(session.subagentRun("child-1"))
        #expect(run?.messages.count == 2)
        guard case .agent(_, _, let buffer) = run?.messages.first else {
            Issue.record("expected the child's prose row")
            return
        }
        #expect(buffer.value == "hello world")
        guard case .toolCall(let toolCall) = run?.messages.last else {
            Issue.record("expected the child's tool call")
            return
        }
        #expect(toolCall.status == "completed")
        #expect(toolCall.executionFinishedAt != nil)
    }

    @Test("a tool call closes the child's prose run, as in the parent transcript")
    func toolCallClosesChildProseRun() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.apply(.agentMessageChunk(.text("before")))
        run.apply(.toolCall(.init(toolCallId: "t1", title: "Read", kind: "read", status: "completed")))
        run.apply(.agentMessageChunk(.text("after")))

        #expect(run.messages.count == 3)
        guard case .agent(_, _, let first) = run.messages[0],
              case .agent(_, _, let last) = run.messages[2] else {
            Issue.record("expected two separate prose rows around the tool call")
            return
        }
        #expect(first.value == "before")
        #expect(last.value == "after")
    }

    @Test("interleaved message ids extend their own child row")
    func interleavedMessageIdsExtendTheirOwnRow() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.apply(.agentMessageChunk(.init(messageId: "A", content: .text("a1"))))
        run.apply(.agentMessageChunk(.init(messageId: "B", content: .text("b1"))))
        run.apply(.agentMessageChunk(.init(messageId: "A", content: .text(" a2"))))

        #expect(run.messages.count == 2)
        guard case .agent(_, "A", let a) = run.messages[0],
              case .agent(_, "B", let b) = run.messages[1] else {
            Issue.record("expected one row per message id")
            return
        }
        #expect(a.value == "a1 a2")
        #expect(b.value == "b1")
        // Same fix as the parent transcript's `lastContentTouchIndex`: the
        // third chunk resumed row A (index 0), not the trailing row B, so
        // narration liveness must follow index 0.
        #expect(run.lastContentTouchIndex == 0)
    }

    @Test("a tool call moves lastContentTouchIndex off the prior narration row")
    func toolCallMovesChildContentTouch() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.apply(.agentThoughtChunk(.text("thinking")))
        #expect(run.lastContentTouchIndex == 0)
        run.apply(.toolCall(.init(toolCallId: "t1", title: "Read", kind: "read", status: "in_progress")))
        #expect(run.lastContentTouchIndex == 1)
    }

    @Test("a plan update does not move the child's lastContentTouchIndex", arguments: [
        ACPSessionUpdate.plan([.init(content: "Step 1", priority: nil, status: "pending")]),
        .markdownPlan("m", "# Plan"),
    ])
    func planUpdateDoesNotMoveChildContentTouch(update: ACPSessionUpdate) {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.apply(.toolCall(.init(toolCallId: "t1", title: "Read", kind: "read", status: "in_progress")))
        #expect(run.lastContentTouchIndex == 0)
        // Twice: the first appends the plan row, the second rewrites it.
        run.apply(update)
        run.apply(update)
        #expect(run.messages.count == 2)
        #expect(run.lastContentTouchIndex == 0)
    }

    @Test("a child's Markdown plan and checklist keep separate rows")
    func childMarkdownAndChecklistCoexist() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.apply(.userMessageChunk(.text("Go")))
        run.apply(.markdownPlan("m", "v1"))
        run.apply(.plan([.init(content: "a", priority: nil, status: "pending")]))
        run.apply(.markdownPlan("m", "v2"))
        run.apply(.plan([.init(content: "a", priority: nil, status: "completed")]))

        #expect(run.messages.planDocuments == [.markdown("m", "v2")])
        let checklists = run.messages.compactMap { if case .plan(_, let items) = $0 { items } else { nil } }
        #expect(checklists == [[.init(content: "a", status: "completed")]])
    }

    @Test("a child's replayed Markdown plan rewrites its row by id and never adds one", arguments: [
        (ACPSessionUpdate.markdownPlan("m", "new"), ACPPlanDocument.markdown("m", "new")),
        (.markdownPlan("other", "new"), .markdown("m", "old")),
        (.planRemoved(planId: "m"), .markdown("m", "old", hidden: true)),
    ])
    func childReplayReconcilesPlanById(update: ACPSessionUpdate, expected: ACPPlanDocument) {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.restore(messages: [
            .user(id: UUID(), text: "Plan it", attachments: []),
            .planDocument(id: UUID(), .markdown("m", "old")),
            .agent(id: UUID(), StreamingText("Done")),
        ], createdAts: Array(repeating: Date(), count: 3))
        run.beginReplayReconciliation()
        run.applyReplayed(update)

        #expect(run.messages.count == 3)
        #expect(run.messages.planDocuments == [expected])
    }

    @Test("replay reconciles a historical prompt, not only the newest one")
    func replayReconcilesHistoricalPrompt() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        // Two hydrated prompts — "p1" is no longer the newest `.user` row.
        run.restore(
            messages: [
                .user(id: UUID(), messageId: "p1", text: "first", attachments: []),
                .agent(id: UUID(), StreamingText("reply")),
                .user(id: UUID(), messageId: "p2", text: "second", attachments: [])
            ],
            createdAts: [Date(), Date(), Date()])

        // `session/load` replays the FULL history chronologically — the
        // reply included, since a real replay never skips a row (the
        // reused-id candidate lookup is now cursor-gated and treats a
        // skipped row as evidence of a missing one).
        run.applyReplayed(.userMessageChunk(.init(messageId: "p1", content: .text("first"))))
        run.applyReplayed(.agentMessageChunk(.text("reply")))
        run.applyReplayed(.userMessageChunk(.init(messageId: "p2", content: .text("second"))))

        #expect(run.messages.count == 3)
        guard case .user(_, _, let firstText, _, _, _) = run.messages[0],
              case .user(_, _, let secondText, _, _, _) = run.messages[2] else {
            Issue.record("expected both prompts to be reconciled in place")
            return
        }
        #expect(firstText == "first")
        #expect(secondText == "second")
    }

    @Test("replay does not duplicate an id-less prompt that already persisted")
    func replayDoesNotDuplicateIdLessPrompt() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        // An adapter that omits `messageId` on its prompt chunks — the
        // whole prompt already made it to SQLite before reattachment.
        run.restore(
            messages: [.user(id: UUID(), messageId: nil, text: "review this", attachments: [])],
            createdAts: [Date()])

        run.applyReplayed(.userMessageChunk(.text("review this")))

        #expect(run.messages.count == 1)
        guard case .user(_, nil, let text, _, _, _) = run.messages[0] else {
            Issue.record("expected the single id-less prompt to be reconciled in place")
            return
        }
        #expect(text == "review this")
    }

    @Test("replay reconciles two separate id-less text runs of the same kind without corrupting either")
    func replayReconcilesMultipleIdLessTextRuns() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        // Two id-less agent rows separated by a tool call — e.g. the
        // agent narrates, invokes a tool, then narrates again.
        run.restore(
            messages: [
                .agent(id: UUID(), StreamingText("first")),
                .toolCall(.init(toolCallId: "t1", title: "Read", status: "completed")),
                .agent(id: UUID(), StreamingText("second"))
            ],
            createdAts: [Date(), Date(), Date()])

        // `session/load` resends every row chronologically.
        run.applyReplayed(.agentMessageChunk(.text("first")))
        run.applyReplayed(.toolCall(.init(toolCallId: "t1", title: "Read", kind: nil, status: "completed")))
        run.applyReplayed(.agentMessageChunk(.text("second")))

        #expect(run.messages.count == 3)
        guard case .agent(_, nil, let first) = run.messages[0],
              case .toolCall = run.messages[1],
              case .agent(_, nil, let second) = run.messages[2] else {
            Issue.record("expected both id-less runs to stay separate and in place")
            return
        }
        #expect(first.value == "first")
        #expect(second.value == "second")
    }

    @Test("replay recovers a missing id-less row without corrupting a later one of the same kind")
    func replayRecoversMissingIdLessRowBeforeLaterOne() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        // Only the SECOND id-less agent row made it to SQLite — the first
        // one, before the tool call, never persisted.
        run.restore(
            messages: [
                .toolCall(.init(toolCallId: "t1", title: "Read", status: "completed")),
                .agent(id: UUID(), StreamingText("second"))
            ],
            createdAts: [Date(), Date()])

        // `session/load` resends the full chronological history: the
        // missing first row, then the tool call, then the row that DID
        // persist.
        run.applyReplayed(.agentMessageChunk(.text("first")))
        run.applyReplayed(.toolCall(.init(toolCallId: "t1", title: "Read", kind: nil, status: "completed")))
        run.applyReplayed(.agentMessageChunk(.text("second")))

        #expect(run.messages.count == 3)
        guard case .agent(_, nil, let first) = run.messages[0],
              case .toolCall = run.messages[1],
              case .agent(_, nil, let second) = run.messages[2] else {
            Issue.record("expected the recovered row before the tool call and the persisted row after it")
            return
        }
        #expect(first.value == "first")
        #expect(second.value == "second")
    }

    @Test("a message's stable identity survives being shifted by a mid-array insertion")
    func stableIdentitySurvivesArrayShift() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.restore(
            messages: [
                .toolCall(.init(toolCallId: "t1", title: "Read", status: "completed")),
                .agent(id: UUID(), StreamingText("second"))
            ],
            createdAts: [Date(), Date()])
        let keyBeforeShift = run.messages[1].stableIdentityKey

        // Recovering a missing id-less row ahead of "second" shifts its
        // array position from 1 to 2.
        run.applyReplayed(.agentMessageChunk(.text("first")))

        #expect(run.messages.count == 3)
        // The key itself is unchanged despite the array shift — this is
        // what lets `ACPSubagentRowView`'s `ForEach` key rows by identity
        // instead of by (mutable) array offset, so an already-expanded
        // tool call's local view state doesn't jump to the wrong row
        // after a recovery.
        #expect(run.messages[2].stableIdentityKey == keyBeforeShift)
    }

    @Test("two prompt rows reusing the same message id collide on stableIdentityKey")
    func reusedMessageIdCollidesOnStableIdentityKey() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        // Two SEPARATE turns replaying the same reused `messageId` — a case
        // `applyReplayedUserChunk` explicitly keeps as two distinct rows
        // (see `identifiedUserCandidates`/`replayIdentifiedUserOrdinal`).
        run.restore(
            messages: [
                .user(id: UUID(), messageId: "p1", text: "first task", attachments: []),
                .agent(id: UUID(), StreamingText("reply")),
                .user(id: UUID(), messageId: "p1", text: "second task", attachments: [])
            ],
            createdAts: [Date(), Date(), Date()])

        // `stableIdentityKey` is intentionally content-addressed (keyed by
        // `messageId`), so both rows collapse to the SAME key here — this
        // is exactly why `ACPSubagentRowView`'s `ForEach` must not use it
        // directly as SwiftUI row identity, and uses each row's own
        // per-instance identity instead.
        #expect(run.messages[0].stableIdentityKey == run.messages[2].stableIdentityKey)
    }

    @Test("replay of a bare tool-call update, with no creation event of its own, still advances the cursor past its row")
    func replayToolCallUpdateAdvancesCursorPastMaterializedPlaceholder() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        // The tool call was originally materialized ONLY via a permission
        // decision (see `mergePermissionDecision`) — no `.toolCall`
        // creation event was ever sent for it, only its update. Both rows
        // already persisted, in this order.
        run.restore(
            messages: [
                .toolCall(.init(toolCallId: "t1", title: "Run command", status: "completed")),
                .agent(id: UUID(), StreamingText("only"))
            ],
            createdAts: [Date(), Date()])

        // `session/load` resends the full chronological history: the tool
        // call's own (and only) update, then the row already persisted
        // right after it.
        run.applyReplayed(.toolCallUpdate(.init(toolCallId: "t1", status: "completed")))
        run.applyReplayed(.agentMessageChunk(.text("only")))

        // Before the fix, the cursor stayed at 0 after the toolCallUpdate
        // (it fell through to the generic default with no bespoke replay
        // handling), so the already-persisted "only" row — stored at
        // index 1, strictly ahead of the stuck cursor — looked like it
        // belonged to a LATER, not-yet-reached touch, and was duplicated
        // via `insertRecovered` instead of matched in place.
        #expect(run.messages.count == 2)
        guard case .toolCall = run.messages[0],
              case .agent(_, nil, let only) = run.messages[1] else {
            Issue.record("expected the tool call followed by the single reconciled row")
            return
        }
        #expect(only.value == "only")
    }

    @Test("a child prompt's blocks reassemble into one bubble with its attachments")
    func childPromptBlocksReassemble() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.apply(.userMessageChunk(.init(messageId: "p1", content: .text("Review "))))
        run.apply(.userMessageChunk(.init(
            messageId: "p1",
            content: .resourceLink(uri: "file:///tmp/a.swift", name: "a.swift"))))
        run.apply(.userMessageChunk(.init(messageId: "p1", content: .text("this file"))))

        #expect(run.messages.count == 1)
        guard case .user(_, "p1", let text, let attachments, _, _) = run.messages[0] else {
            Issue.record("expected one prompt bubble")
            return
        }
        #expect(text == "Review this file")
        #expect(attachments.count == 1)
        #expect(attachments.first?.uri == "file:///tmp/a.swift")
    }

    @Test("a live id-less child prompt's blocks reassemble into one bubble, like an identified prompt does")
    func liveIdLessChildPromptBlocksReassemble() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.apply(.userMessageChunk(.init(content: .text("Review "))))
        run.apply(.userMessageChunk(.init(
            content: .resourceLink(uri: "file:///tmp/a.swift", name: "a.swift"))))
        run.apply(.userMessageChunk(.init(content: .text("this file"))))

        #expect(run.messages.count == 1)
        guard case .user(_, nil, let text, let attachments, _, _) = run.messages[0] else {
            Issue.record("expected one prompt bubble")
            return
        }
        #expect(text == "Review this file")
        #expect(attachments.count == 1)
        #expect(attachments.first?.uri == "file:///tmp/a.swift")
    }

    @Test("a tool call between id-less child prompt blocks starts a new bubble instead of merging")
    func liveIdLessChildPromptClosedByToolCall() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.apply(.userMessageChunk(.init(content: .text("first"))))
        run.apply(.toolCall(.init(toolCallId: "t1", title: "Read", kind: "read", status: "completed")))
        run.apply(.userMessageChunk(.init(content: .text("second"))))

        #expect(run.messages.count == 3)
        guard case .user(_, nil, let first, _, _, _) = run.messages[0],
              case .toolCall = run.messages[1],
              case .user(_, nil, let second, _, _, _) = run.messages[2] else {
            Issue.record("expected two separate prompt bubbles around the tool call")
            return
        }
        #expect(first == "first")
        #expect(second == "second")
    }

    @Test("live child agent chunks split at a sentence boundary get a separator, like the parent's own stream")
    func liveChildAgentChunksSplitAtSentenceGetSeparator() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.apply(.agentMessageChunk(.text("Compacting completed.")))
        run.apply(.agentMessageChunk(.text("Running the pull tests.")))

        #expect(run.messages.count == 1)
        guard case .agent(_, _, let buffer) = run.messages[0] else {
            Issue.record("expected one agent message")
            return
        }
        #expect(buffer.value == "Compacting completed.\nRunning the pull tests.")
    }

    @Test("replayed child agent chunks split at a sentence boundary get a separator too")
    func replayedChildAgentChunksSplitAtSentenceGetSeparator() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.applyReplayed(.agentMessageChunk(.text("Compacting completed.")))
        run.applyReplayed(.agentMessageChunk(.text("Running the pull tests.")))

        #expect(run.messages.count == 1)
        guard case .agent(_, _, let buffer) = run.messages[0] else {
            Issue.record("expected one agent message")
            return
        }
        #expect(buffer.value == "Compacting completed.\nRunning the pull tests.")
    }

    @Test("a child prompt's id-less blocks split at a sentence boundary get a separator")
    func liveIdLessChildPromptSplitAtSentenceGetsSeparator() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.apply(.userMessageChunk(.init(content: .text("Compacting completed."))))
        run.apply(.userMessageChunk(.init(content: .text("Running the pull tests."))))

        #expect(run.messages.count == 1)
        guard case .user(_, nil, let text, _, _, _) = run.messages[0] else {
            Issue.record("expected one prompt bubble")
            return
        }
        #expect(text == "Compacting completed.\nRunning the pull tests.")
    }

    @Test("replay revives a locally-synthesized disconnected child back to its real reported state")
    func replayRevivesLocallyDisconnectedChild() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        // Alas synthesizes `.disconnected` locally when the connection to
        // the agent drops (`markSubagentsDisconnected`) — the agent
        // itself never reports this state, so it must not be treated as
        // authoritative once replay resumes and reports the truth.
        run.apply(state: .disconnected)
        #expect(run.state == .disconnected)

        run.apply(state: .running, replaying: true)

        #expect(run.state == .running)
    }

    @Test("replay does not regress a genuinely terminal state the agent already reported")
    func replayDoesNotReviveGenuinelyTerminalChild() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.apply(state: .completed)
        #expect(run.state == .completed)

        // An earlier, nonterminal frame from the same replayed history
        // must not regress an already-known-complete child — unlike
        // `.disconnected`, `.completed` is an outcome the agent itself
        // reported, so it stays authoritative.
        run.apply(state: .running, replaying: true)

        #expect(run.state == .completed)
    }

    @Test("a live prompt closed by agent output does not reopen when its id is reused")
    func liveReusedMessageIdDoesNotReopenClosedPrompt() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.apply(.userMessageChunk(.init(messageId: "p1", content: .text("first task"))))
        run.apply(.agentMessageChunk(.text("reply")))
        // A second turn reusing the SAME id as the first — `userIndex` must
        // not skip past the agent's reply and reopen the closed bubble.
        run.apply(.userMessageChunk(.init(messageId: "p1", content: .text("second task"))))

        #expect(run.messages.count == 3)
        guard case .user(_, "p1", let firstText, _, _, _) = run.messages[0],
              case .user(_, "p1", let secondText, _, _, _) = run.messages[2] else {
            Issue.record("expected two separate prompt bubbles, not one concatenated row")
            return
        }
        #expect(firstText == "first task")
        #expect(secondText == "second task")
    }

    @Test("a second turn's plan starts a new row instead of overwriting the first turn's")
    func planStartsNewRowAfterNextTurn() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.apply(.userMessageChunk(.text("first task")))
        run.apply(.plan([.init(content: "step one", priority: nil, status: "pending")]))
        run.apply(.userMessageChunk(.text("second task")))
        run.apply(.plan([.init(content: "step two", priority: nil, status: "pending")]))

        #expect(run.messages.count == 4)
        guard case .plan(_, let firstPlan) = run.messages[1],
              case .plan(_, let secondPlan) = run.messages[3] else {
            Issue.record("expected a separate plan row after each turn's prompt")
            return
        }
        #expect(firstPlan.map(\.content) == ["step one"])
        #expect(secondPlan.map(\.content) == ["step two"])

        // A follow-up plan update for the CURRENT (second) turn still
        // refines that turn's row in place rather than starting a third.
        run.apply(.plan([.init(content: "step two", priority: nil, status: "completed")]))
        #expect(run.messages.count == 4)
        guard case .plan(_, let refinedPlan) = run.messages[3] else {
            Issue.record("expected the second turn's plan to be refined in place")
            return
        }
        #expect(refinedPlan.first?.status == "completed")
    }

    @Test("a replayed historical plan reconciles its own turn, not the newest one")
    func replayedPlanTargetsItsOwnTurn() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        // Hydrated with two turns already persisted correctly.
        run.restore(
            messages: [
                .user(id: UUID(), messageId: "p1", text: "first task", attachments: []),
                .plan(id: UUID(), [.init(content: "step one", status: "pending")]),
                .user(id: UUID(), messageId: "p2", text: "second task", attachments: []),
                .plan(id: UUID(), [.init(content: "step two", status: "pending")])
            ],
            createdAts: [Date(), Date(), Date(), Date()])

        // `session/load` resends the FIRST turn's prompt, then its plan,
        // chronologically — a plan has no stable identity to reconcile
        // against, only a turn-boundary position, so it must land on ITS
        // OWN turn's row and not clobber the newest (second turn's) one.
        run.applyReplayed(.userMessageChunk(.init(messageId: "p1", content: .text("first task"))))
        let dirty = run.applyReplayed(.plan([.init(content: "step one", priority: nil, status: "completed")]))

        #expect(dirty == [1])
        #expect(run.messages.count == 4)
        guard case .plan(_, let firstPlan) = run.messages[1],
              case .plan(_, let secondPlan) = run.messages[3] else {
            Issue.record("expected both turns' plan rows to still be in place")
            return
        }
        #expect(firstPlan.map(\.status) == ["completed"])
        #expect(secondPlan.map(\.content) == ["step two"])
    }

    @Test("replay recovers a plan that never reached storage")
    func replayRecoversMissingPlan() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        // Only the prompt made it to SQLite before the crash — its plan
        // update never flushed.
        run.restore(
            messages: [.user(id: UUID(), messageId: "p1", text: "first task", attachments: [])],
            createdAts: [Date()])

        run.applyReplayed(.userMessageChunk(.init(messageId: "p1", content: .text("first task"))))
        let dirty = run.applyReplayed(.plan([.init(content: "step one", priority: nil, status: "pending")]))

        #expect(dirty == [1])
        #expect(run.messages.count == 2)
        guard case .plan(_, let plan) = run.messages[1] else {
            Issue.record("expected the missing plan to be recovered right after its prompt")
            return
        }
        #expect(plan.map(\.content) == ["step one"])
    }

    @Test("replaying a plan closes the open identified prompt run so a later reuse of its id starts a new bubble",
          arguments: [false, true])
    func replayedPlanClosesOpenIdentifiedPromptRun(markdown: Bool) {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        // Two turns already persisted correctly, reusing the same
        // `messageId` — prompt, plan, second prompt.
        run.restore(
            messages: [
                .user(id: UUID(), messageId: "p1", text: "first task", attachments: []),
                Self.replayPlanRow(markdown: markdown),
                .user(id: UUID(), messageId: "p1", text: "second task", attachments: [])
            ],
            createdAts: [Date(), Date(), Date()])

        // `session/load` resends chronologically: the first prompt, its
        // plan, then the second prompt (reusing "p1").
        run.applyReplayed(.userMessageChunk(.init(messageId: "p1", content: .text("first task"))))
        run.applyReplayed(Self.replayPlanUpdate(markdown: markdown))
        run.applyReplayed(.userMessageChunk(.init(messageId: "p1", content: .text("second task"))))

        // Before the fix, the plan replay left `openIdentifiedUserRun`
        // pointed at the first prompt, so the second occurrence of "p1"
        // matched it as a continuation and appended to row 0 instead of
        // reconciling row 2 — losing "second task" as its own row.
        #expect(run.messages.count == 3)
        guard case .user(_, _, let first, _, _, _) = run.messages[0],
              case .user(_, _, let second, _, _, _) = run.messages[2] else {
            Issue.record("expected the plan to close the first prompt so the second stays separate")
            return
        }
        #expect(first == "first task")
        #expect(second == "second task")
    }

    @Test("replaying a plan closes an open id-less prompt run too", arguments: [false, true])
    func replayedPlanClosesOpenIdLessPromptRun(markdown: Bool) {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.restore(
            messages: [
                .user(id: UUID(), text: "first task", attachments: []),
                Self.replayPlanRow(markdown: markdown),
                .user(id: UUID(), text: "second task", attachments: [])
            ],
            createdAts: [Date(), Date(), Date()])

        run.applyReplayed(.userMessageChunk(.init(content: .text("first task"))))
        run.applyReplayed(Self.replayPlanUpdate(markdown: markdown))
        run.applyReplayed(.userMessageChunk(.init(content: .text("second task"))))

        #expect(run.messages.count == 3)
        guard case .user(_, nil, let first, _, _, _) = run.messages[0],
              case .user(_, nil, let second, _, _, _) = run.messages[2] else {
            Issue.record("expected the plan to close the first id-less prompt so the second stays separate")
            return
        }
        #expect(first == "first task")
        #expect(second == "second task")
    }

    @Test("a child's replayed shared plan id in two turns gives each turn's own row its last snapshot",
          arguments: [1, 2])
    func childReplayedSharedPlanIdFollowsTheCursor(snapshotsPerTurn: Int) {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.restore(messages: [
            .user(id: UUID(), text: "First", attachments: []),
            .planDocument(id: UUID(), .markdown("plan-mode", "old 1")),
            .user(id: UUID(), text: "Second", attachments: []),
            .planDocument(id: UUID(), .markdown("plan-mode", "old 2")),
        ], createdAts: Array(repeating: Date(), count: 4))
        run.beginReplayReconciliation()

        run.applyReplayed(.userMessageChunk(.text("First")))
        for n in 1...snapshotsPerTurn { run.applyReplayed(.markdownPlan("plan-mode", "first \(n)")) }
        run.applyReplayed(.userMessageChunk(.text("Second")))
        for n in 1...snapshotsPerTurn { run.applyReplayed(.markdownPlan("plan-mode", "second \(n)")) }

        #expect(run.messages.count == 4)
        #expect(run.messages.planDocuments == [
            .markdown("plan-mode", "first \(snapshotsPerTurn)"), .markdown("plan-mode", "second \(snapshotsPerTurn)"),
        ])
    }

    @Test("a child's checklists with different ids in one turn keep their own rows, live or replayed",
          arguments: [false, true])
    func childChecklistsKeepTheirOwnRows(replayed: Bool) {
        func checklist(_ id: String, _ status: String = "pending") -> ACPSessionUpdate {
            .planUpdate(.init(planId: id, content: .items([.init(content: id, priority: nil, status: status)])))
        }
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        if replayed {
            run.restore(messages: [
                .user(id: UUID(), text: "Go", attachments: []),
                .plan(id: UUID(), [.init(content: "a", status: "pending")]),
                .plan(id: UUID(), [.init(content: "b", status: "pending")]),
            ], createdAts: Array(repeating: Date(), count: 3))
            run.beginReplayReconciliation()
            for update in [.userMessageChunk(.text("Go")), checklist("a"), checklist("a"), checklist("b")] {
                run.applyReplayed(update)
            }
            run.endReplayReconciliation()
        } else {
            for update in [.userMessageChunk(.text("Go")), checklist("a"), checklist("b")] { run.apply(update) }
        }
        func checklists() -> [[ACPMessage.PlanItem]] {
            run.messages.compactMap { if case .plan(_, let items) = $0 { items } else { nil } }
        }
        let b = [ACPMessage.PlanItem(content: "b", status: "pending")]

        run.apply(checklist("a", "completed"))
        #expect(checklists() == [[.init(content: "a", status: "completed")], b])
        run.apply(.planRemoved(planId: "a"))
        #expect(checklists() == [[], b])
    }

    /// A checklist or a Markdown plan between two persisted prompts.
    private static func replayPlanRow(markdown: Bool) -> ACPMessage {
        markdown ? .planDocument(id: UUID(), .markdown("m", "# Plan"))
            : .plan(id: UUID(), [.init(content: "step one", status: "pending")])
    }

    private static func replayPlanUpdate(markdown: Bool) -> ACPSessionUpdate {
        markdown ? .markdownPlan("m", "# Plan") : .plan([.init(content: "step one", priority: nil, status: "pending")])
    }

    @Test("replay of a reused prompt id matches the turn at the replay cursor, not the newest one")
    func replayMatchesReusedMessageIdByPosition() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        // Two turns that happen to reuse the same `messageId`, with the
        // first turn's reply between them — as in real usage, where a
        // reused id is only ever separated by the PREVIOUS turn's agent
        // activity, never immediately adjacent to its own reuse.
        run.restore(
            messages: [
                .user(id: UUID(), messageId: "p1", text: "first task", attachments: []),
                .agent(id: UUID(), StreamingText("reply")),
                .user(id: UUID(), messageId: "p1", text: "second task", attachments: [])
            ],
            createdAts: [Date(), Date(), Date()])

        // `session/load` resends everything chronologically. The FIRST
        // replayed occurrence must resolve to the FIRST (oldest) row, not
        // a backward search's globally-newest match — otherwise it would
        // reset and extend row 2, then the second occurrence would find
        // that same now-cached row and append to it too, combining both
        // turns' text into one row while row 0 goes stale.
        let firstDirty = run.applyReplayed(.userMessageChunk(.init(messageId: "p1", content: .text("first task"))))
        run.applyReplayed(.agentMessageChunk(.text("reply")))
        let secondDirty = run.applyReplayed(.userMessageChunk(.init(messageId: "p1", content: .text("second task"))))

        #expect(firstDirty == [0])
        #expect(secondDirty == [2])
        #expect(run.messages.count == 3)
        guard case .user(_, _, let firstText, _, _, _) = run.messages[0],
              case .user(_, _, let secondText, _, _, _) = run.messages[2] else {
            Issue.record("expected both reused-id prompts to stay in their own rows")
            return
        }
        #expect(firstText == "first task")
        #expect(secondText == "second task")
    }

    @Test("replay recovers a missing reused-id prompt before a later occurrence that persisted")
    func replayRecoversMissingReusedIdPromptBeforeLaterOne() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        // Only the SECOND turn's prompt made it to SQLite — the first
        // turn's, reusing the same id, never persisted.
        run.restore(
            messages: [
                .agent(id: UUID(), StreamingText("reply")),
                .user(id: UUID(), messageId: "p1", text: "second task", attachments: [])
            ],
            createdAts: [Date(), Date()])

        // `session/load` resends the full chronological history: the
        // missing first prompt, the first turn's reply, then the prompt
        // that DID persist.
        let firstDirty = run.applyReplayed(.userMessageChunk(.init(messageId: "p1", content: .text("first task"))))
        run.applyReplayed(.agentMessageChunk(.text("reply")))
        let secondDirty = run.applyReplayed(.userMessageChunk(.init(messageId: "p1", content: .text("second task"))))

        #expect(firstDirty == [0])
        #expect(secondDirty == [2])
        #expect(run.messages.count == 3)
        guard case .user(_, _, let recoveredText, _, _, _) = run.messages[0],
              case .agent = run.messages[1],
              case .user(_, _, let persistedText, _, _, _) = run.messages[2] else {
            Issue.record("expected the recovered prompt before the reply and the persisted prompt after it")
            return
        }
        #expect(recoveredText == "first task")
        #expect(persistedText == "second task")
    }

    @Test("a data-only inline image is preserved in a child prompt")
    func childPromptPreservesDataOnlyImage() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        let payload = "aGVsbG8=" // "hello", arbitrary base64 payload
        run.apply(.userMessageChunk(.init(
            messageId: "p1",
            content: .image(data: payload, uri: nil, mimeType: "image/png"))))

        #expect(run.messages.count == 1)
        guard case .user(_, "p1", let text, let attachments, _, _) = run.messages[0] else {
            Issue.record("expected one prompt bubble, not a dropped update")
            return
        }
        #expect(text.isEmpty)
        #expect(attachments.count == 1)
        #expect(attachments.first?.uri == "data:image/png;base64,\(payload)")
        #expect(attachments.first?.mimeType == "image/png")
    }

    @Test("an id-less chunk still extends only the trailing row of its kind")
    func idLessChunkExtendsTrailingRow() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.apply(.agentThoughtChunk(.text("thinking")))
        run.apply(.agentMessageChunk(.text("answer ")))
        run.apply(.agentMessageChunk(.text("continues")))

        #expect(run.messages.count == 2)
        guard case .thought(_, _, let thought) = run.messages[0],
              case .agent(_, _, let answer) = run.messages[1] else {
            Issue.record("expected a thought row followed by one prose row")
            return
        }
        #expect(thought.value == "thinking")
        #expect(answer.value == "answer continues")
    }

    @Test("replaying an already-complete row is a visual no-op")
    func replayOfCompleteRowIsNoOp() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.restore(
            messages: [.agent(id: UUID(), messageId: "m1", StreamingText("hello world"))],
            createdAts: [Date()])

        for chunk in ["hello", " world"] {
            run.applyReplayed(.agentMessageChunk(.init(messageId: "m1", content: .text(chunk))))
        }

        #expect(run.messages.count == 1)
        guard case .agent(_, _, let buffer) = run.messages[0] else {
            Issue.record("expected the single agent row")
            return
        }
        #expect(buffer.value == "hello world")
    }

    @Test("replay recovers a message that never reached storage")
    func replayRecoversMissingMessage() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        // Nothing was hydrated — the row never made it to SQLite.
        for chunk in ["hello", " world"] {
            run.applyReplayed(.agentMessageChunk(.init(messageId: "m1", content: .text(chunk))))
        }

        #expect(run.messages.count == 1)
        guard case .agent(_, "m1", let buffer) = run.messages[0] else {
            Issue.record("expected a recovered agent row")
            return
        }
        #expect(buffer.value == "hello world")
    }

    @Test("replay recovers multiple consecutive missing prefix rows in order")
    func replayRecoversMultipleMissingPrefixRowsInOrder() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        // Only seq 2 made it to SQLite — seq 0 and 1 never did.
        run.restore(
            messages: [.agent(id: UUID(), messageId: "m2", StreamingText("third"))],
            createdAts: [Date()],
            seqs: [2])

        // `session/load` resends the full chronological history: the two
        // missing rows, then the one that did persist.
        run.applyReplayed(.agentMessageChunk(.init(messageId: "m0", content: .text("first"))))
        run.applyReplayed(.agentMessageChunk(.init(messageId: "m1", content: .text("second"))))
        run.applyReplayed(.agentMessageChunk(.init(messageId: "m2", content: .text("third"))))

        #expect(run.messages.count == 3)
        guard case .agent(_, "m0", let first) = run.messages[0],
              case .agent(_, "m1", let second) = run.messages[1],
              case .agent(_, "m2", let third) = run.messages[2] else {
            Issue.record("expected all three rows in chronological order")
            return
        }
        #expect(first.value == "first")
        #expect(second.value == "second")
        #expect(third.value == "third")
        // The seq assigned to each recovered row must stay STRICTLY
        // increasing in array order — SQLite reloads by `ORDER BY seq`,
        // so an out-of-order seq would resurface these rows in the wrong
        // order on the next reattach even though this session's in-memory
        // array is correct right now.
        #expect(run.seq(at: 0) < run.seq(at: 1))
        #expect(run.seq(at: 1) < run.seq(at: 2))
    }

    @Test("replay recovers a lost tail without duplicating what was persisted")
    func replayRecoversLostTailWithoutDuplication() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        // Only the first chunk made it to SQLite before the crash.
        run.restore(
            messages: [.agent(id: UUID(), messageId: "m1", StreamingText("hello "))],
            createdAts: [Date()])

        // The agent's own history is authoritative and resends the WHOLE
        // message from scratch, not just the missing suffix.
        for chunk in ["hello", " world"] {
            run.applyReplayed(.agentMessageChunk(.init(messageId: "m1", content: .text(chunk))))
        }

        #expect(run.messages.count == 1)
        guard case .agent(_, _, let buffer) = run.messages[0] else {
            Issue.record("expected the row to be rebuilt in place")
            return
        }
        #expect(buffer.value == "hello world")
    }

    @Test("replay recovers a lost tail on an id-less row without duplicating it")
    func replayRecoversIdLessLostTailWithoutDuplication() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        // An agent that omits `messageId` entirely — only the first chunk
        // made it to SQLite before the crash.
        run.restore(
            messages: [.agent(id: UUID(), StreamingText("hello "))],
            createdAts: [Date()])

        for chunk in ["hello", " world"] {
            run.applyReplayed(.agentMessageChunk(.text(chunk)))
        }

        #expect(run.messages.count == 1)
        guard case .agent(_, _, let buffer) = run.messages[0] else {
            Issue.record("expected the id-less row to be rebuilt in place")
            return
        }
        #expect(buffer.value == "hello world")
    }

    @Test("replaying a tool call preserves the persisted row's execution timing")
    func replayPreservesToolCallTiming() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        let started = Date(timeIntervalSince1970: 1_000)
        let finished = Date(timeIntervalSince1970: 1_010)
        run.restore(
            messages: [.toolCall(.init(
                toolCallId: "t1", title: "Read", status: "completed",
                executionStartedAt: started, executionFinishedAt: finished))],
            createdAts: [started])

        // Replayed far later than the original run — if timing weren't
        // preserved, the row would show a fresh start at THIS time.
        run.applyReplayed(
            .toolCall(.init(toolCallId: "t1", title: "Read", kind: nil, status: "completed")),
            at: Date(timeIntervalSince1970: 5_000))

        guard case .toolCall(let toolCall) = run.messages[0] else {
            Issue.record("expected the tool call row")
            return
        }
        #expect(toolCall.executionStartedAt == started)
        #expect(toolCall.executionFinishedAt == finished)
    }

    @Test("a replayed tool call upserts an existing row instead of duplicating it")
    func replayUpsertsExistingToolCall() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.restore(
            messages: [.toolCall(.init(toolCallId: "t1", title: "Read", status: "completed"))],
            createdAts: [Date()])

        run.applyReplayed(.toolCall(.init(
            toolCallId: "t1", title: "Read", kind: nil, status: "completed",
            content: [.content(.text("file contents"))])))

        #expect(run.messages.count == 1)
        guard case .toolCall(let toolCall) = run.messages[0] else {
            Issue.record("expected the tool call to be replaced in place")
            return
        }
        #expect(toolCall.content == "file contents")
    }

    @Test("a replayed tool call recovers a row that never reached storage")
    func replayRecoversMissingToolCall() {
        let run = ACPSubagentRun(subagentSessionId: "child-1")
        run.applyReplayed(.toolCall(.init(toolCallId: "t1", title: "Read", kind: nil, status: "completed")))

        #expect(run.messages.count == 1)
        guard case .toolCall(let toolCall) = run.messages[0] else {
            Issue.record("expected a recovered tool call")
            return
        }
        #expect(toolCall.toolCallId == "t1")
    }

    @Test("a child's session-level updates never touch the parent's chrome")
    func childStateUpdatesAreIgnored() throws {
        let session = makeSession()
        session.apply(.subagentSpawned(.init(subagentSessionId: "child-1")))
        session.applySubagentUpdate(.currentModelUpdate(modelId: "child-model"), subagentSessionId: "child-1")
        session.applySubagentUpdate(
            .usageUpdate(.init(used: 10, size: 100, cost: nil)),
            subagentSessionId: "child-1")
        session.applySubagentSessionFacts(
            .sessionConfigOptionsUpdate([modelOption("child")]), subagentSessionId: "child-1", live: true)

        #expect(session.currentModel == nil)
        #expect(session.availableConfigOptions.isEmpty)
        #expect(session.contextUsage == nil)

        session.apply(.sessionConfigOptionsUpdate([modelOption("parent")]))

        let run = try #require(session.subagentRun("child-1"))
        #expect(session.availableConfigOptions.map(\.currentStringValue) == ["parent"])
        #expect(run.configOptions.map(\.currentStringValue) == ["child"])
        #expect(run.messages.isEmpty)
    }

    @Test("directory patches replace, keep, then clear the child's directories")
    func directoryPatchesApplyToRun() throws {
        let session = makeSession()
        session.apply(.subagentSpawned(.init(
            subagentSessionId: "child-1", cwd: "/w/pkg",
            additionalDirectories: ["/w/shared"], replacesAdditionalDirectories: true)))
        let run = try #require(session.subagentRun("child-1"))
        #expect(run.cwd == "/w/pkg")
        #expect(run.additionalDirectories == ["/w/shared"])

        session.apply(.subagentSpawned(.init(subagentSessionId: "child-1", name: "Explore")))
        #expect(run.cwd == "/w/pkg")
        #expect(run.additionalDirectories == ["/w/shared"])

        session.apply(.subagentSpawned(.init(
            subagentSessionId: "child-1", clearsCwd: true, replacesAdditionalDirectories: true)))
        #expect(run.cwd == nil)
        #expect(run.additionalDirectories.isEmpty)
    }

    enum ObservedFact: CaseIterable, Sendable {
        case config, directories
    }

    @Test("only a live observation confirms a child's facts; replay and disconnect leave them historical",
          arguments: ObservedFact.allCases)
    func observationConfirmationLifecycle(fact: ObservedFact) throws {
        let session = makeSession()
        session.apply(.subagentSpawned(.init(subagentSessionId: "child-1")))
        let run = try #require(session.subagentRun("child-1"))
        func observe(_ value: String, live: Bool) {
            switch (fact, live) {
            case (.config, _):
                session.applySubagentSessionFacts(
                    .sessionConfigOptionsUpdate([modelOption(value)]), subagentSessionId: "child-1", live: live)
            case (.directories, true):
                session.apply(.subagentSpawned(.init(subagentSessionId: "child-1", cwd: value)))
            case (.directories, false):
                _ = session.applySuppressedReplaySideEffects(.subagentSpawned(.init(subagentSessionId: "child-1", cwd: value)))
            }
        }
        func observed() -> (value: String?, confirmed: Bool) {
            switch fact {
            case .config: (run.configOptions.first?.currentStringValue, run.isConfigConfirmed)
            case .directories: (run.cwd, run.areDirectoriesConfirmed)
            }
        }

        observe("live", live: true)
        #expect(observed() == ("live", true))

        // A replayed snapshot is older than what this connection reported.
        observe("older", live: false)
        #expect(observed() == ("live", true))

        session.markSubagentsDisconnected()
        #expect(observed() == ("live", false))

        session.beginSuppressedReplaySideEffects()
        observe("replayed", live: false)
        #expect(observed() == ("replayed", false))

        observe("replayed", live: true)
        #expect(observed() == ("replayed", true))
    }

    enum LinkedViewOrder: CaseIterable, Sendable {
        case outgoingFirst, incomingFirst, outgoingBeforeAnnounce
    }

    @Test("both views of a delegation merge into one link in any order, even before the child is announced",
          arguments: LinkedViewOrder.allCases)
    func linkedViewsMergeInAnyOrder(order: LinkedViewOrder) throws {
        let session = makeSession()
        session.remoteSessionId = "root"
        let announce = { session.apply(.subagentSpawned(.init(subagentSessionId: "c1", name: "Explore"))) }
        let outgoing = {
            session.apply(.userMessageChunk(.init(messageId: "toolu_1", content: .text("Fix the build"), directed: .init(
                senderSessionId: "root", recipientSessionId: "c1", replacesContent: true,
                recipientMessageId: "toolu_1", isOutgoing: true))))
        }
        let incoming = {
            session.applySubagentSessionFacts(.userMessageChunk(.init(messageId: "toolu_1", content: .text("Fix the build"),
                directed: .init(senderSessionId: "root", recipientSessionId: "c1", replacesContent: true,
                                senderMessageId: "toolu_1"))), subagentSessionId: "c1", live: true)
        }
        switch order {
        case .outgoingFirst: _ = announce()
        _ = outgoing()
        _ = incoming()
        case .incomingFirst: _ = announce()
        _ = incoming()
        _ = outgoing()
        case .outgoingBeforeAnnounce: _ = outgoing()
        _ = announce()
        _ = incoming()
        }

        let expected = ACPDelegationLink(messageId: "toolu_1", senderSessionId: "root", recipientSessionId: "c1",
                                         senderMessageId: "toolu_1", recipientMessageId: "toolu_1")
        #expect(session.delegationLink(messageId: "toolu_1") == expected)
        let run = try #require(session.subagentRun("c1"))
        #expect(run.delegationLinks == [expected])
        #expect(session.transcript.messages.count == 1)
        #expect(subagentRowDescriptor(in: session, at: 0)?.links == [expected])
    }

    @Test("a link waits only for a child not announced yet, never for a root id lost to context recovery")
    func linksWaitOnlyForUnannouncedChildren() throws {
        let session = makeSession()
        session.remoteSessionId = "root-new"
        session.apply(.subagentSpawned(.init(subagentSessionId: "c1")))
        let fromOldRoot = ACPDelegationLink(messageId: "toolu_old", senderSessionId: "root-old", recipientSessionId: "c1")
        let toLaterSibling = ACPDelegationLink(messageId: "toolu_late", senderSessionId: "c1", recipientSessionId: "c2")
        let toUnannounced = ACPDelegationLink(messageId: "toolu_c3", senderSessionId: "root-new", recipientSessionId: "c3")
        for link in [fromOldRoot, toLaterSibling, toUnannounced] { session.recordDelegationLink(link) }

        session.apply(.subagentSpawned(.init(subagentSessionId: "c2")))
        #expect(try #require(session.subagentRun("c2")).delegationLinks == [toLaterSibling])

        // Persisted rows are authoritative for links a child carries; only
        // a link still waiting for its child is held in memory.
        session.restoreSubagents(rows: [], messages: [:])
        #expect(session.delegationLink(messageId: "toolu_old") == nil)
        #expect(session.delegationLink(messageId: "toolu_c3") == toUnannounced)
    }

    @Test("a child's handback, continuation chunks included, becomes one agent row in the child; a reply without link ids links nothing",
          arguments: [(false, false), (true, false), (false, true)])
    func childHandbackBecomesChildRow(replaying: Bool, announcedEmpty: Bool) throws {
        let session = makeSession()
        session.remoteSessionId = "root"
        session.apply(.subagentSpawned(.init(subagentSessionId: "c1", name: "Explore")))
        let applyToChild = { (update: ACPSessionUpdate) in
            session.applySubagentSessionFacts(update, subagentSessionId: "c1", live: !replaying)
            _ = replaying
                ? session.applySubagentReplayedUpdate(update, subagentSessionId: "c1")
                : session.applySubagentUpdate(update, subagentSessionId: "c1")
        }
        let handback = ACPDirectedMessage(senderSessionId: "c1", recipientSessionId: "root", replacesContent: true,
                                          recipientMessageId: "toolu_h", isOutgoing: true)
        if announcedEmpty {
            // Announced with no text yet, it streams in through chunks.
            applyToChild(.userMessageChunk(.init(messageId: "toolu_h", content: .text(""), directed: handback)))
            applyToChild(.userMessageChunk(.init(messageId: "toolu_h", content: .text("Build fixed"), directed: .init(
                senderSessionId: nil, recipientSessionId: nil, replacesContent: false))))
        } else {
            applyToChild(.userMessageChunk(.init(messageId: "toolu_h", content: .text("Build fixed"), directed: handback)))
        }
        // A `session_message_chunk` names neither side, so it reads as incoming.
        applyToChild(.userMessageChunk(.init(messageId: "toolu_h", content: .text(" and tests pass"), directed: .init(
            senderSessionId: nil, recipientSessionId: nil, replacesContent: false))))
        let dirty = session.apply(.userMessageChunk(.init(messageId: "toolu_h", content: .text("Build fixed"),
            directed: .init(senderSessionId: "c1", recipientSessionId: "root", replacesContent: true,
                            senderMessageId: "toolu_h"))))

        let run = try #require(session.subagentRun("c1"))
        #expect(run.messages.count == 1)
        guard case .agent(_, let messageId, let buffer) = run.messages.first else {
            Issue.record("expected the handback as an agent row")
            return
        }
        #expect(messageId == "toolu_h")
        #expect(buffer.value == "Build fixed and tests pass")
        #expect(dirty == [0])
        #expect(session.transcript.messages.count == 1)
        #expect(session.delegationLink(messageId: "toolu_h")?.senderMessageId == "toolu_h")

        session.apply(.userMessageChunk(.init(messageId: "toolu_1:reply", content: .text("ok"), directed: .init(
            senderSessionId: "c1", recipientSessionId: "root", replacesContent: true))))
        #expect(session.delegationLink(messageId: "toolu_1:reply") == nil)
        #expect(session.transcript.messages.count == 1)
    }

    @Test("a replayed terminal state reconciles a child left running by a crash")
    func replayReconcilesTerminalState() {
        let session = makeSession()
        session.apply(.subagentSpawned(.init(subagentSessionId: "child-1", name: "Explore")))

        // `session/load` replays the state the previous process never
        // committed. Replay side effects are the only path that runs here.
        let dirty = session.applySuppressedReplaySideEffects(
            .subagentStateUpdate(.init(subagentSessionId: "child-1", state: .completed)))

        #expect(dirty == [0])
        #expect(session.subagentRun("child-1")?.state == .completed)
    }

    @Test("replayed lifecycle history does not resurrect or re-timestamp an already-terminal child")
    func replayDoesNotResurrectOrRetimestampTerminalChild() {
        let session = makeSession()
        session.apply(.subagentSpawned(.init(subagentSessionId: "child-1", name: "Explore")))
        session.applySuppressedReplaySideEffects(
            .subagentStateUpdate(.init(subagentSessionId: "child-1", state: .completed)))
        let originalFinish = try? #require(session.subagentRun("child-1")?.finishedAt)

        // `session/load` resends the child's FULL lifecycle history
        // chronologically: the older "running" frame, then "completed"
        // again — exactly the sequence that used to resurrect the child
        // and then stamp a fresh (reattach-time) finish over the real one.
        session.applySuppressedReplaySideEffects(
            .subagentStateUpdate(.init(subagentSessionId: "child-1", state: .running)))
        session.applySuppressedReplaySideEffects(
            .subagentStateUpdate(.init(subagentSessionId: "child-1", state: .completed)))

        #expect(session.subagentRun("child-1")?.state == .completed)
        #expect(session.subagentRun("child-1")?.isRunning == false)
        #expect(session.subagentRun("child-1")?.finishedAt == originalFinish)
    }

    @Test("a replayed spawn re-registers a child whose row never reached disk")
    func replayRegistersMissingChild() {
        let session = makeSession()
        let dirty = session.applySuppressedReplaySideEffects(
            .subagentSpawned(.init(subagentSessionId: "child-1", name: "Explore")))

        #expect(dirty == [0])
        #expect(session.subagentRun("child-1")?.name == "Explore")

        // Replaying it again merges instead of duplicating the row.
        #expect(session.applySuppressedReplaySideEffects(
            .subagentSpawned(.init(subagentSessionId: "child-1", name: "Explore"))).isEmpty)
        #expect(session.transcript.messages.count == 1)
    }

    @Test("a replayed spawn recovers at the chronological position, not the tail, when later parent messages already persisted")
    func replayRecoversSpawnAtChronologicalPosition() {
        let session = makeSession()
        // Hydration restored a message that chronologically FOLLOWED the
        // spawn, even though the spawn's own row never reached SQLite.
        session.transcript.appendMessage(.agent(id: UUID(), StreamingText("later reply")))
        session.beginSuppressedReplaySideEffects()

        let dirty = session.applySuppressedReplaySideEffects(
            .subagentSpawned(.init(subagentSessionId: "child-1", name: "Explore")))

        // The insertion shifts the later message's own array position, so
        // it must be re-persisted too — not just the recovered row — or
        // its stored row is left under its now-stale seq. See
        // `registerSubagent`.
        #expect(dirty == [0, 1])
        #expect(session.transcript.messages.count == 2)
        guard case .toolCall(let spawnRow) = session.transcript.messages[0],
              case .agent = session.transcript.messages[1] else {
            Issue.record("expected the recovered spawn row before the already-persisted later message")
            return
        }
        #expect(ACPSubagentRowDescriptor(toolCall: spawnRow)?.subagentSessionId == "child-1")
    }

    @Test("a replayed /goal confirmation resolves to its notice, so a recovered spawn lands after it")
    func replayedGoalConfirmationKeepsRecoveryPosition() {
        let session = makeSession()
        session.transcript.appendMessage(.systemNotice(id: UUID(), text: "Goal set: Ship it"))
        session.beginSuppressedReplaySideEffects()

        _ = session.applySuppressedReplaySideEffects(.agentMessageChunk(.text("Goal set: Ship it")))
        _ = session.applySuppressedReplaySideEffects(
            .subagentSpawned(.init(subagentSessionId: "child-1", name: "Explore")))

        guard case .systemNotice = session.transcript.messages[0],
              case .toolCall = session.transcript.messages[1] else {
            Issue.record("expected the recovered spawn row after the goal notice")
            return
        }
    }

    @Test("a replayed restart continuation echo resolves to its notice, fragment by fragment, without claiming the next user turn",
          arguments: [false, true])
    func replayedContinuationEchoKeepsRecoveryPosition(promptReplayedBeforeSpawn: Bool) {
        let session = makeSession()
        session.transcript.appendMessage(.systemNotice(id: UUID(), text: QueuedPrompt.interruptedTurnContinueNotice))
        // A real prompt whose text also occurs inside the continuation.
        session.transcript.appendMessage(.user(id: UUID(), text: "Continue", attachments: []))
        session.beginSuppressedReplaySideEffects()
        let text = QueuedPrompt.interruptedTurnContinueText
        let split = text.index(text.startIndex, offsetBy: 20)

        for fragment in [String(text[..<split]), " ", String(text[split...]), "\n"] {
            _ = session.applySuppressedReplaySideEffects(.userMessageChunk(.text(fragment)))
        }
        if promptReplayedBeforeSpawn {
            _ = session.applySuppressedReplaySideEffects(.userMessageChunk(.text("Continue")))
        }
        _ = session.applySuppressedReplaySideEffects(
            .subagentSpawned(.init(subagentSessionId: "child-1", name: "Explore")))

        let shape = session.transcript.messages.map { message -> String in
            switch message {
            case .systemNotice: "notice"
            case .user: "user"
            case .toolCall: "spawn"
            default: "other"
            }
        }
        #expect(shape == (promptReplayedBeforeSpawn ? ["notice", "user", "spawn"] : ["notice", "spawn", "user"]))
    }

    // MARK: - Row projection

    @Test("a subagent row is never folded into a tool-call bundle")
    func subagentRowIsNotCollapsible() {
        let descriptor = ACPSubagentRowDescriptor(
            subagentSessionId: "child-1",
            name: "Explore",
            task: nil,
            state: .completed,
            capabilities: .init())
        let row = ACPMessage.toolCall(descriptor.toolCall(
            executionStartedAt: nil, executionFinishedAt: nil))

        #expect(ACPToolCallGrouping.isCollapsible(row) == false)
        // An ordinary finished tool call still is — the exclusion is
        // specific to subagent rows.
        #expect(ACPToolCallGrouping.isCollapsible(.toolCall(.init(
            toolCallId: "t1", title: "Read", status: "completed"))))
    }

    @Test("the row descriptor survives an encode/decode round trip", arguments: [false, true])
    func descriptorRoundTrips(withObservations: Bool) throws {
        let descriptor = ACPSubagentRowDescriptor(
            subagentSessionId: "child-1",
            name: "Explore",
            task: "Find the router",
            state: .cancelled,
            capabilities: .cancellable,
            configOptions: withObservations ? [modelOption("gpt-5")] : [],
            cwd: withObservations ? "/w/pkg" : nil,
            additionalDirectories: withObservations ? ["/w/shared"] : [],
            links: withObservations
                ? [.init(messageId: "toolu_1", senderSessionId: "root", recipientSessionId: "child-1",
                         senderMessageId: "toolu_1")]
                : [])
        let toolCall = descriptor.toolCall(executionStartedAt: nil, executionFinishedAt: nil)
        let encoded = try JSONEncoder().encode(toolCall)
        let decoded = try JSONDecoder().decode(ACPMessage.ToolCall.self, from: encoded)

        let restored = try #require(ACPSubagentRowDescriptor(toolCall: decoded))
        #expect(restored == descriptor)
    }

    @Test("an ordinary tool call is not mistaken for a subagent row")
    func ordinaryToolCallHasNoDescriptor() {
        #expect(ACPSubagentRowDescriptor(toolCall: .init(
            toolCallId: "t1", title: "Read", status: "completed")) == nil)
    }

    @Test("losing the connection stops every running child, leaving finished ones alone")
    func disconnectStopsRunningChildren() {
        let session = makeSession()
        session.apply(.subagentSpawned(.init(subagentSessionId: "live")))
        session.apply(.subagentSpawned(.init(subagentSessionId: "done")))
        session.apply(.subagentStateUpdate(.init(subagentSessionId: "done", state: .completed)))

        let dirty = session.markSubagentsDisconnected()

        #expect(dirty == [0])
        #expect(session.subagentRun("live")?.state == .disconnected)
        #expect(session.subagentRun("done")?.state == .completed)
    }

    @Test("stopping the parent leaves a running child's row to the child's own lifecycle")
    func parentCancelDoesNotStopChildren() {
        let session = makeSession()
        session.apply(.subagentSpawned(.init(subagentSessionId: "background", capabilities: .cancellable)))

        let changed = session.cancelInFlightToolCalls()

        // A background child can outlive its parent's cancel; only the
        // agent's own state update may end it.
        #expect(changed.isEmpty)
        #expect(session.subagentRun("background")?.state == .running)
        guard case .toolCall(let row) = session.transcript.messages[0] else {
            Issue.record("expected the subagent row")
            return
        }
        #expect(row.status == "in_progress")
    }

    // MARK: - Restore

    @Test("restoring rebuilds each child with its persisted transcript")
    func restoreRebuildsChildren() {
        let session = makeSession()
        let descriptor = ACPSubagentRowDescriptor(
            subagentSessionId: "child-1",
            name: "Explore",
            task: "Find the router",
            state: .completed,
            capabilities: .cancellable)
        let created = Date(timeIntervalSince1970: 1_000)
        let finished = Date(timeIntervalSince1970: 1_090)

        session.restoreSubagents(
            rows: [descriptor.toolCall(executionStartedAt: created, executionFinishedAt: finished)],
            messages: ["child-1": [
                (.agent(id: UUID(), StreamingText("restored")), created, 0)
            ]])

        let run = try? #require(session.subagentRun("child-1"))
        #expect(run?.name == "Explore")
        #expect(run?.task == "Find the router")
        #expect(run?.state == .completed)
        // Without it a finished child reads as still running after relaunch.
        #expect(run?.finishedAt == finished)
        #expect(run?.capabilities.supportsCancel == true)
        #expect(run?.messages.count == 1)
        #expect(run?.createdAt(at: 0) == created)
    }

    @Test("re-restoring keeps the same run object so an expanded row stays open")
    func restoreReusesExistingRuns() {
        let session = makeSession()
        session.apply(.subagentSpawned(.init(subagentSessionId: "child-1", name: "Explore")))
        let original = try? #require(session.subagentRun("child-1"))

        guard case .toolCall(let row) = session.transcript.messages[0] else {
            Issue.record("expected a subagent row")
            return
        }
        session.restoreSubagents(rows: [row], messages: [:])

        #expect(session.subagentRun("child-1") === original)
    }

    @Test("restoring drops children whose rows are gone")
    func restoreDropsStaleChildren() {
        let session = makeSession()
        session.apply(.subagentSpawned(.init(subagentSessionId: "child-1")))
        session.restoreSubagents(rows: [], messages: [:])
        #expect(session.subagents.isEmpty)
    }

    // MARK: - Helpers

    private func makeSession() -> ACPSession {
        ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
    }

    private func modelOption(_ current: String) -> ACPConfigOption {
        ACPConfigOption(
            id: "model", name: "Model", category: "model", currentValue: .string(current),
            options: [.init(id: current, name: current)])
    }

    private func subagentRowDescriptor(in session: ACPSession, at index: Int) -> ACPSubagentRowDescriptor? {
        guard case .toolCall(let toolCall) = session.transcript.messages[index] else { return nil }
        return ACPSubagentRowDescriptor(toolCall: toolCall)
    }
}

@Suite("Subagent row policy")
struct ACPSubagentRowPolicyTests {
    @Test("peer children get one menu per Mac, newest first, ended ones last, capped")
    func peerChildMenus() {
        func child(_ id: String, _ phase: ACPDelegationPhase, mac: String = "srv-1") -> ACPPeerChildPolicy.Child {
            .init(childSessionId: id, serverId: mac, macName: mac == "srv-1" ? "mini" : "studio", agentId: "codex", phase: phase)
        }
        let menus = ACPPeerChildPolicy.menus(for: [
            child("aaaaaaaa-1", .failed), child("bbbbbbbb-2", .ready), child("cccccccc-3", .closed),
            child("dddddddd-4", .starting), child("eeeeeeee-5", .ready, mac: "srv-2"),
        ])
        #expect(menus.map(\.title) == ["on mini (4)", "on studio"])
        #expect(menus[0].items.map(\.childSessionId) == ["dddddddd-4", "bbbbbbbb-2", "cccccccc-3", "aaaaaaaa-1"])
        #expect(menus[0].items[0].title == "codex dddddddd · Starting")
        let many = ACPPeerChildPolicy.menus(for: (1...14).map { child("id\($0)xxxxxx", $0 <= 2 ? .failed : .ready) })
        #expect(many[0].items.count == 10)
        #expect(many[0].items.first?.childSessionId == "id14xxxxxx")
        #expect(many[0].items.allSatisfy { !$0.title.contains("Failed") })
    }

    @Test(
        "a peer child row opens only when its Mac is connected and lists it",
        arguments: [
            (false, false, false), (false, true, false), (true, false, false), (true, true, true),
        ] as [(Bool, Bool, Bool)]
    )
    func peerChildDestination(connected: Bool, listed: Bool, opens: Bool) {
        let destination = ACPPeerChildPolicy.destination(
            macName: "mini", serverId: "srv", childSessionId: "kid",
            macIsConnected: connected, sessionIsListed: listed)
        if opens {
            #expect(destination == .open(federatedSessionID: RemoteFederatedSessionID.compose(serverId: "srv", sessionId: "kid")))
        } else {
            guard case .explain(let message) = destination else { Issue.record("expected an explanation")
            return }
            #expect(message.contains("mini"))
        }
    }

    @Test("cancel is offered only for a running child that advertises it")
    func cancelVisibility() {
        #expect(ACPSubagentRowPolicy.showsCancel(state: .running, capabilities: .cancellable))
        #expect(ACPSubagentRowPolicy.showsCancel(state: .completed, capabilities: .cancellable) == false)
        #expect(ACPSubagentRowPolicy.showsCancel(state: .running, capabilities: .init()) == false)
    }

    @Test("the spinner stops on a terminal state or while the child waits for the user")
    func spinnerVisibility() {
        #expect(ACPSubagentRowPolicy.showsSpinner(state: .running))
        #expect(ACPSubagentRowPolicy.showsSpinner(state: .other("thinking")))
        // Waiting for input is still live, so it stays cancellable.
        #expect(ACPSubagentRowPolicy.showsCancel(state: .requiresAction, capabilities: .cancellable))
        for state in [ACPSubagentState.requiresAction, .unconfirmed, .completed, .failed, .cancelled, .disconnected] {
            #expect(ACPSubagentRowPolicy.showsSpinner(state: state) == false)
        }
    }

    @Test("the summary prefers the task and falls back to a row count")
    func summary() {
        #expect(ACPSubagentRowPolicy.summary(task: "Find the router", messageCount: 3)
            == "Find the router")
        #expect(ACPSubagentRowPolicy.summary(task: "  ", messageCount: 3) == "3 messages")
        #expect(ACPSubagentRowPolicy.summary(task: nil, messageCount: 1) == "1 message")
        #expect(ACPSubagentRowPolicy.summary(task: nil, messageCount: 0) == nil)
    }

    @Test("state labels are human readable, including unknown states")
    func stateLabels() {
        #expect(ACPSubagentRowPolicy.stateLabel(for: .running) == "Working")
        #expect(ACPSubagentRowPolicy.stateLabel(for: .completed) == "Done")
        #expect(ACPSubagentRowPolicy.stateLabel(for: .disconnected) == "Disconnected")
        #expect(ACPSubagentRowPolicy.stateLabel(for: .other("awaiting_permission"))
            == "Awaiting Permission")
    }

    struct ObservationCase: Sendable, CustomTestStringConvertible {
        let label: String
        let config: ACPSubagentConfigSummary?
        let cwd: String?
        let directoriesConfirmed: Bool
        var worktreeRoot = "/repo"
        let expected: String?
        var testDescription: String { label }
    }

    static let observationCases: [ObservationCase] = {
        let live = ACPSubagentConfigSummary(model: "GPT-5", effort: "High", parameters: [], isConfirmed: true)
        let lastSeen = ACPSubagentConfigSummary(model: "GPT-5", effort: "High", parameters: [], isConfirmed: false)
        return [
            .init(label: "live config, inherited cwd", config: live, cwd: nil, directoriesConfirmed: true,
                  expected: "GPT-5 · High"),
            .init(label: "historical config", config: lastSeen, cwd: nil, directoriesConfirmed: true,
                  expected: "GPT-5 · High (last seen)"),
            .init(label: "cwd inside the worktree", config: live, cwd: "/repo/pkg", directoriesConfirmed: true,
                  expected: "GPT-5 · High · in pkg"),
            .init(label: "cwd outside the worktree", config: nil, cwd: "/repo2/tools", directoriesConfirmed: true,
                  expected: "in tools"),
            .init(label: "historical cwd", config: live, cwd: "/repo/a/b", directoriesConfirmed: false,
                  expected: "GPT-5 · High · in a/b (last seen)"),
            .init(label: "nothing observed", config: nil, cwd: nil, directoriesConfirmed: true, expected: nil),
            // A remote child reports its host path; the worktree root is virtual.
            .init(label: "remote cwd inside the worktree", config: nil, cwd: "/repo/a/b", directoriesConfirmed: true,
                  worktreeRoot: "/.alas-remote/mini/repo", expected: "in a/b"),
        ]
    }()

    @Test("the header caption shows what the child reported, marking history", arguments: observationCases)
    func observationCaptions(_ c: ObservationCase) {
        #expect(ACPSubagentRowPolicy.observationCaption(
            config: c.config, cwd: c.cwd, worktreeRoot: c.worktreeRoot,
            directoriesConfirmed: c.directoriesConfirmed) == c.expected)
    }

    struct DelegationCase: Sendable, CustomTestStringConvertible {
        let label: String
        let link: ACPDelegationLink
        var viewing = "c1"
        var renderedToolCalls: Set<String> = []
        let caption: String
        let action: String?
        var testDescription: String { label }
    }

    static let delegationCases: [DelegationCase] = {
        let launch = ACPDelegationLink(messageId: "m", senderSessionId: "root", recipientSessionId: "c1")
        return [
            .init(label: "launch, tool call rendered", link: launch, renderedToolCalls: ["m"],
                  caption: "From parent", action: "Show request"),
            // The child's own row is the one the user is inside.
            .init(label: "launch, tool call hidden", link: launch, caption: "From parent", action: nil),
            .init(label: "launch naming a recovered root",
                  link: .init(messageId: "m", senderSessionId: "root-old", recipientSessionId: "c1"),
                  caption: "From parent", action: nil),
            .init(label: "handback", link: .init(messageId: "m", senderSessionId: "c1", recipientSessionId: "root"),
                  caption: "Sent to parent", action: nil),
            .init(label: "from a sibling", link: .init(messageId: "m", senderSessionId: "c2", recipientSessionId: "c1"),
                  caption: "From Reviewer", action: "Show in Reviewer"),
            .init(label: "to a sibling", link: .init(messageId: "m", senderSessionId: "c1", recipientSessionId: "c2"),
                  caption: "Sent to Reviewer", action: "Show in Reviewer"),
            .init(label: "the root's own tool call", link: launch, viewing: "root",
                  caption: "Sent to Explore", action: "Show in Explore"),
        ]
    }()

    @Test("a tool call that acts on a child offers to show the first child Alas knows", arguments: [
        (["gone", "c2", "c1"], "Show Reviewer" as String?),
        (["gone"], nil),
        ([], nil),
    ])
    func childReferenceAction(childSessionIds: [String], label: String?) {
        let action = ACPSubagentRowPolicy.childReferenceAction(
            childSessionIds: childSessionIds, childNames: ["c1": "Explore", "c2": "Reviewer"])
        #expect(action?.label == label)
        #expect(action?.target == (label == nil ? nil : .subagentRow(subagentSessionId: "c2")))
    }

    @Test("a delegated row names the other side and where its button leads", arguments: delegationCases)
    func delegationCaptions(_ c: DelegationCase) {
        let names = ["c1": "Explore", "c2": "Reviewer"]
        #expect(ACPSubagentRowPolicy.delegationCaption(
            link: c.link, viewingSessionId: c.viewing, childNames: names) == c.caption)
        #expect(ACPSubagentRowPolicy.delegationAction(
            link: c.link, viewingSessionId: c.viewing, parentToolCallIds: c.renderedToolCalls,
            childNames: names)?.label == c.action)
    }
}
