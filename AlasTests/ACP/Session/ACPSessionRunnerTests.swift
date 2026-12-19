import Foundation
import Combine
import Testing
@testable import Alas
@testable import AlasCore
@testable import AlasSessions

private func agentChunk(_ text: String, id: String? = nil, phase: String? = nil) -> ACPSessionUpdate {
    let metadata = phase.map { AnyCodable(["codex": AnyCodable(["phase": AnyCodable($0)])]) }
    return .agentMessageChunk(.init(messageId: id, content: .text(text), metadata: metadata))
}

private let bufferedToolCall = ACPSessionUpdate.toolCall(.init(
    toolCallId: "tc", title: "Run", kind: "execute", status: "completed", content: nil, locations: nil, rawInput: nil, rawOutput: nil
))

@MainActor
@Suite("ACPSessionRunner")
struct ACPSessionRunnerTests {
    @Test(arguments: [
        (#"{"stopReason":"end_turn"}"#, ACPTurnCompletion.Result.completed),
        (#"{"stopReason":"cancelled"}"#, .cancelled),
        (#"{"stopReason":"max_tokens"}"#, .stopped(.init(rawValue: .string("max_tokens")))),
        (#"{"stopReason":"max_turn_requests"}"#, .stopped(.init(rawValue: .string("max_turn_requests")))),
        (#"{"stopReason":"refusal"}"#, .stopped(.init(rawValue: .string("refusal")))),
        (#"{"stopReason":"_future"}"#, .stopped(.init(rawValue: .string("_future")))),
        (#"{"stopReason":null}"#, .stopped(.init(rawValue: .null))),
        (#"{"stopReason":true}"#, .stopped(.init(rawValue: .bool(true)))),
        ("{}", .stopped(.init())),
    ])
    func promptStopOutcomeControlsCompletionAndSuggestions(json: String, expected: ACPTurnCompletion.Result) async throws {
        var completions: [ACPTurnCompletion] = []
        var turns: [NextPromptCompletedTurn] = []
        let (runner, mock) = try makeRunner(
            onSuccessfulTurn: { turns.append($0) }, onTurnCompleted: { completions.append($0) })
        runner.turnPublicationTasksForTesting = [:]
        let session = runner.session
        session.agentState = .ready
        mock.scriptAsync(method: "session/prompt") { _ in
            await MainActor.run { session.apply(.agentMessageChunk(.text("Answer"))) }
            return Data(json.utf8)
        }
        let delivered = await withCheckedContinuation { continuation in
            runner.send(text: "hello", attachments: []) { continuation.resume(returning: $0) }
        }
        await runner.waitForTurnPublicationForTesting(promptID: 0)
        #expect(delivered)
        #expect(completions.map(\.result) == [expected])
        #expect(turns.count == (expected == .completed ? 1 : 0))
        #expect(session.transcript.streamingState == .idle)
    }

    @Test("send reports failed completion, emits a failed turn, and clears retry status when session prompt fails")
    func sendReportsFailedCompletionWhenPromptFails() async throws {
        var completions: [ACPTurnCompletion] = []
        let (runner, _) = try makeRunner(onTurnCompleted: { completions.append($0) })
        let retry = AnyCodable(["codex": AnyCodable(["error": AnyCodable([
            "willRetry": AnyCodable(true), "message": AnyCodable("Retrying")
        ])])])
        runner.session.apply(.sessionInfoUpdate(.init(title: nil, metadata: retry)))

        let succeeded = await withCheckedContinuation { continuation in
            runner.send(text: "hello", attachments: []) { succeeded in
                continuation.resume(returning: succeeded)
            }
        }

        #expect(succeeded == false)
        #expect(runner.session.lastError?.contains("prompt failed") == true)
        #expect(runner.session.turnFailure != nil)
        #expect(runner.session.retryStatus == nil)
        #expect(runner.session.transcript.streamingState == .idle)
        #expect(completions.count == 1)
        guard case .failed = completions.first?.result else {
            Issue.record("Expected a failed completion, got \(String(describing: completions.first?.result))")
            return
        }
    }

    @Test("auth prompt failure enters needsAuth without duplicating the auth error")
    func authPromptFailureEntersNeedsAuth() async throws {
        let (runner, mock) = try makeRunner()
        let method = ACPInitializeResult.ACPAuthMethod(
            id: "claude-login",
            name: "Claude Login",
            kind: .terminal
        )
        runner.session.authMethods = [method]
        mock.script(method: "session/prompt") { _ in
            throw JSONRPCError(
                code: -32000,
                message: "Internal error: invalid authentication credentials",
                data: nil
            )
        }

        let succeeded = await withCheckedContinuation { continuation in
            runner.send(text: "hello", attachments: []) { succeeded in
                continuation.resume(returning: succeeded)
            }
        }

        #expect(succeeded == false)
        #expect(runner.session.setupState == .needsAuth(
            methods: [method],
            reason: "invalid authentication credentials"
        ))
        #expect(runner.session.agentState == .failed("invalid authentication credentials"))
        #expect(runner.session.lastError == nil)
        #expect(runner.session.transcript.streamingState == .idle)
    }

    /// The success clears the prompt error showing when it was sent, but
    /// not one raised while its turn ran.
    @Test("send reports successful completion, clears an earlier prompt error, and emits one completed turn when session prompt succeeds",
          arguments: [false, true])
    func sendReportsSuccessfulCompletionWhenPromptSucceeds(errorRaisedDuringTurn: Bool) async throws {
        var completions: [ACPTurnCompletion] = []
        let (runner, mock) = try makeRunner(onTurnCompleted: { completions.append($0) })
        let session = runner.session
        mock.scriptAsync(method: "session/prompt") { _ in
            if errorRaisedDuringTurn { await MainActor.run { session.lastError = "Checkpoint restore failed." } }
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }
        let retry = AnyCodable(["codex": AnyCodable(["error": AnyCodable([
            "willRetry": AnyCodable(true), "message": AnyCodable("Retrying")
        ])])])
        runner.session.apply(.sessionInfoUpdate(.init(title: nil, metadata: retry)))
        runner.session.turnFailure = "previous turn failed"
        runner.session.lastError = "prompt failed: previous turn failed"

        let succeeded = await withCheckedContinuation { continuation in
            runner.send(text: "hello", attachments: []) { succeeded in
                continuation.resume(returning: succeeded)
            }
        }

        #expect(succeeded == true)
        #expect(runner.session.turnFailure == nil)
        #expect(runner.session.lastError == (errorRaisedDuringTurn ? "Checkpoint restore failed." : nil))
        #expect(runner.session.retryStatus == nil)
        #expect(runner.session.transcript.streamingState == .idle)
        #expect(completions.count == 1)
        #expect(completions.first?.sessionId == "s")
        #expect(completions.first?.result == .completed)
        #expect(completions.first?.delegatedSource == nil)
        #expect((completions.first?.startedAt ?? 0) > 0)
    }

    enum TurnCostUpdate: CaseIterable, Sendable {
        case none
        /// Taken off the stream during the turn and still in the coalescing buffer at its result.
        case duringTurn
        /// Then a newer one without a cost.
        case duringTurnThenWithoutCost
        /// Still on the stream at the result.
        case notYetDequeued
        /// Still on the stream when the connection is replaced.
        case replacedBeforeDequeued
        /// Still on the stream when a later update with another cost is sent.
        case laterCostBeforeResolve
        /// Sent before the prompt started and still buffered during it.
        case bufferedBeforePrompt
    }

    /// A turn's cost is the newest cost-bearing `usage_update` sent after its prompt started and before its result,
    /// whether applied, buffered or still on the stream then; a newer one without a cost does not hide it, and one
    /// sent before the prompt or after the result never counts. The completion is delivered at once either way, and
    /// a connection replaced meanwhile leaves the cost unknown rather than losing the turn.
    @Test(arguments: TurnCostUpdate.allCases)
    func aTurnReportsOnlyACostSentDuringIt(update: TurnCostUpdate) async throws {
        var completions: [ACPTurnCompletion] = []
        var current = true
        let held = [.notYetDequeued, .replacedBeforeDequeued, .laterCostBeforeResolve].contains(update)
        // Long enough that a buffered update is still waiting when the turn ends.
        let (runner, mock) = try makeRunner(
            isConnectionCurrent: { current }, onTurnCompleted: { completions.append($0) },
            incomingUpdateCoalesceNanos: 30_000_000_000)
        let dequeue = AsyncGate()
        if held { runner.beforeDequeueForTesting = { await dequeue.wait() } }
        runner.start()
        defer { runner.stop() }
        func usage(_ cost: Double?) -> ACPSessionUpdateParams {
            .init(sessionId: "s", update: .usageUpdate(.init(used: 1, size: 10, cost: cost.map { .init(amount: $0, currency: "USD") })))
        }
        if update == .bufferedBeforePrompt {
            mock.emit(usage(0.3))
            #expect(await awaitCondition { runner.pendingIncomingUpdateCountForTesting == 1 })
        }
        mock.scriptAsync(method: "session/prompt") { _ in
            let sent: [Double?] = switch update {
            case .none, .bufferedBeforePrompt: []
            case .duringTurn, .notYetDequeued, .replacedBeforeDequeued, .laterCostBeforeResolve: [0.3]
            case .duringTurnThenWithoutCost: [0.3, nil]
            }
            for cost in sent { mock.emit(usage(cost)) }
            if !held, !sent.isEmpty {
                _ = await Task { @MainActor in
                    await awaitCondition { runner.pendingIncomingUpdateCountForTesting == sent.count }
                }.value
            }
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }
        // Delivered with the prompt result, before the send's own completion, even while an update is held.
        var completedFirst: Bool?
        runner.send(text: "hello", attachments: []) { _ in completedFirst = !completions.isEmpty }
        #expect(await awaitCondition { completedFirst != nil })
        #expect(completedFirst == true)
        if update == .replacedBeforeDequeued { current = false }
        if update == .laterCostBeforeResolve { mock.emit(usage(0.9)) }
        if update == .notYetDequeued || update == .laterCostBeforeResolve {
            await dequeue.open()
            #expect(await awaitCondition { runner.pendingIncomingUpdateCountForTesting == (update == .notYetDequeued ? 1 : 2) })
        }
        let cost = await completions.first?.cost?.resolve()
        await dequeue.open()
        let expected: ACPUsageInfo.Cost? = [.none, .replacedBeforeDequeued, .bufferedBeforePrompt].contains(update)
            ? nil : .init(amount: 0.3, currency: "USD")
        #expect(completions.count == 1)
        #expect(cost == expected)
    }

    /// A steered prompt's result is still usage: it is reported as a cancelled turn with its own tokens, before the
    /// steer's turn, while turn completions only ever hear of the steer's.
    @Test func aSteeredPromptsResultIsReportedAsCancelledUsage() async throws {
        var completions: [ACPTurnCompletion] = []
        var usage: [ACPTurnCompletion] = []
        let (runner, mock) = try makeRunner(
            onTurnCompleted: { completions.append($0) }, onTurnUsage: { usage.append($0) })
        runner.session.agentState = .ready
        let first = AsyncGate()
        let second = AsyncGate()
        var entered = 0
        mock.scriptAsync(method: "session/prompt") { _ in
            let call = await MainActor.run {
                entered += 1
                return entered
            }
            await (call == 1 ? first : second).wait()
            let quota = #"{"stopReason":"cancelled","_meta":{"quota":{"token_count":{"totalTokens":120,"outputTokens":40}}}}"#
            return Data((call == 1 ? quota : #"{"stopReason":"end_turn"}"#).utf8)
        }
        runner.send(text: "first", attachments: []) { _ in }
        #expect(await awaitCondition { entered == 1 })
        runner.steer(blocks: [.text("instead")])
        // The steer sends its prompt once the cancelled one's result is in.
        await first.open()
        #expect(await awaitCondition { usage.count == 1 && entered == 2 })
        await second.open()
        #expect(await awaitCondition { usage.count == 2 })
        #expect(usage.map(\.result) == [.cancelled, .completed])
        #expect(usage.first?.quota?.tokenCount?.totalTokens == 120)
        #expect(usage.allSatisfy { $0.sentAt != nil })
        #expect(completions.map(\.result) == [.completed])
    }

    /// A turn's usage starts when its prompt goes to the agent, after the work before sending (here a slow context
    /// provider), not when it was submitted, in time and on the stream: a cost sent meanwhile is not the turn's.
    @Test func usageStartsWhenThePromptIsSent() async throws {
        var completions: [ACPTurnCompletion] = []
        let context = AsyncGate()
        var contextEnteredAt: Int64?
        func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
        // Long enough that the cost update is still buffered when the turn ends.
        let (runner, mock) = try makeRunner(
            onTurnCompleted: { completions.append($0) },
            pluginContext: { _ in
                contextEnteredAt = now()
                await context.wait()
                return []
            },
            incomingUpdateCoalesceNanos: 30_000_000_000)
        runner.start()
        defer { runner.stop() }
        mock.script(method: "session/prompt") { _ in Data(#"{"stopReason":"end_turn"}"#.utf8) }
        runner.send(text: "hello", attachments: []) { _ in }
        #expect(await awaitCondition { contextEnteredAt != nil })
        mock.emit(.init(sessionId: "s", update: .usageUpdate(.init(used: 1, size: 10, cost: .init(amount: 0.5, currency: "USD")))))
        #expect(await awaitCondition { runner.pendingIncomingUpdateCountForTesting == 1 })
        // Released in a later millisecond than the turn's start, so the two can be told apart.
        let entered = try #require(contextEnteredAt)
        while now() <= entered { await Task.yield() }
        let released = now()
        await context.open()
        #expect(await awaitCondition { !completions.isEmpty })
        let completion = try #require(completions.first)
        #expect(completion.startedAt <= entered)
        let input = UsageTurnInput(
            completion: completion, agent: "claude", model: nil, cumulativeCost: nil, project: nil, worktree: nil,
            endedAt: now())
        #expect(input.startedAt >= released)
        #expect(await completion.cost?.resolve() == nil)
    }

    /// Stopped while still preparing (here, the lease is lost), the prompt never reached the agent: the turn ends,
    /// but no usage is recorded for it.
    @Test func aPromptStoppedBeforeItIsSentRecordsNoUsage() async throws {
        var completions: [ACPTurnCompletion] = []
        var usage: [ACPTurnCompletion] = []
        var contextGathered = false
        var sent = false
        // The lease is lost while context providers run, so the prompt stops just before it would go out.
        let (runner, mock) = try makeRunner(
            validateLease: { !contextGathered },
            onTurnCompleted: { completions.append($0) }, onTurnUsage: { usage.append($0) },
            pluginContext: { _ in
                contextGathered = true
                return []
            })
        mock.script(method: "session/prompt") { _ in
            sent = true
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }
        runner.send(text: "hello", attachments: []) { _ in }
        #expect(await awaitCondition { !completions.isEmpty })
        #expect(!sent)
        #expect(usage.isEmpty)
    }

    /// Symbol mentions resolve after the lease is first confirmed. A takeover while they resolve leaves the prompt
    /// unrecorded and unsent, and the submitter learns it failed.
    @Test func aLeaseLostWhileSymbolMentionsResolveRecordsNothing() async throws {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        var leaseChecks = 0
        var sent = false
        var finished: Bool?
        let (runner, mock) = try makeRunner(session: session, validateLease: {
            leaseChecks += 1
            return leaseChecks == 1
        })
        mock.script(method: "session/prompt") { _ in
            sent = true
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }
        let link = ACPSymbolReference.uri(for: .init(path: "A.swift", name: "run", kind: .function,
                                                     container: nil, lineRange: 0...0, includeCode: true))
        runner.send(text: "explain", attachments: [.init(uri: link, name: "run()")]) { finished = $0 }
        #expect(await awaitCondition { finished != nil })
        #expect(finished == false)
        #expect(!sent)
        #expect(!session.transcript.messages.contains {
            if case .user = $0 { return true }
            return false
        })
    }

    /// A sent symbol mention's echo is expected only until its turn ends: a later user chunk with the same text is
    /// a new prompt, not an echo.
    @Test func symbolExpansionEchoesAreNotExpectedAfterTheTurnEnds() async throws {
        let (runner, mock) = try makeRunner()
        mock.script(method: "session/prompt") { _ in Data(#"{"stopReason":"end_turn"}"#.utf8) }
        let link = ACPContentBlock.resourceLink(
            uri: ACPSymbolReference.uri(for: .init(path: "Missing\(UUID()).swift", name: "run", kind: .function,
                                                   container: nil, lineRange: 0...0, includeCode: true)),
            name: "run()")
        let sent = ACPSymbolReference.expansion(
            of: [link], sources: [:], worktreeRoot: FileManager.default.temporaryDirectory,
            embeddedContext: runner.session.promptCapabilities.embeddedContext).sentBlocks
        guard case .text(let reference) = sent.first, case .resourceLink(let uri, let name) = link else {
            Issue.record("expected a reference, got \(sent)")
            return
        }
        var finished: Bool?
        runner.send(text: "explain", attachments: [.init(uri: uri, name: name ?? "")]) { finished = $0 }
        #expect(await awaitCondition { finished != nil && runner.session.transcript.streamingState == .idle })
        #expect(finished == true)

        runner.session.apply(.userMessageChunk(.init(messageId: "later", content: .text(reference))))
        guard case .user(_, _, let text, _, _, _) = runner.session.transcript.messages.last else {
            Issue.record("expected the later prompt to be recorded")
            return
        }
        #expect(text == reference)
    }

    /// A prompt that fails is recorded only when the agent answered with the error: one the client could not send
    /// (the agent is not running) never reached it.
    @Test(arguments: [true, false])
    func aFailedPromptIsRecordedOnlyWhenTheAgentAnswered(agentAnswered: Bool) async throws {
        var completions: [ACPTurnCompletion] = []
        var usage: [ACPTurnCompletion] = []
        let (runner, mock) = try makeRunner(
            onTurnCompleted: { completions.append($0) }, onTurnUsage: { usage.append($0) })
        mock.script(method: "session/prompt") { _ in
            throw agentAnswered ? ACPClientError.jsonrpc(JSONRPCError(code: -32603, message: "boom", data: nil)) : ACPClientError.notRunning
        }
        runner.send(text: "hello", attachments: []) { _ in }
        #expect(await awaitCondition { !completions.isEmpty })
        #expect(await awaitCondition(within: .milliseconds(200)) { !usage.isEmpty } == agentAnswered)
    }

    /// A context-recovery prompt's spend is usage of its own, flagged as recovery, and never a turn completion.
    @Test func aRecoveryPromptIsReportedAsRecoveryUsage() async throws {
        var completions: [ACPTurnCompletion] = []
        var usage: [ACPTurnCompletion] = []
        let (runner, mock) = try makeRunner(
            onTurnCompleted: { completions.append($0) }, onTurnUsage: { usage.append($0) })
        mock.script(method: "session/prompt") { _ in
            Data(#"{"stopReason":"end_turn","_meta":{"quota":{"token_count":{"totalTokens":120}}}}"#.utf8)
        }
        #expect(runner.sendRecoveryContext("Here is the transcript."))
        #expect(await awaitCondition { !usage.isEmpty })
        #expect(usage.map(\.result) == [.completed])
        #expect(usage.first?.recovery == true)
        #expect(usage.first?.quota?.tokenCount?.totalTokens == 120)
        #expect(usage.first?.sentAt != nil)
        #expect(completions.isEmpty)
    }

    /// A stopped recovery prompt whose result never comes is still recorded, without tokens, once the wait is over.
    @Test func aStoppedRecoveryPromptIsRecordedWithoutItsResult() async throws {
        var completions: [ACPTurnCompletion] = []
        var usage: [ACPTurnCompletion] = []
        let never = AsyncGate()
        let (runner, mock) = try makeRunner(
            onTurnCompleted: { completions.append($0) }, onTurnUsage: { usage.append($0) }, usageWaitSleep: { _ in })
        var entered = false
        mock.scriptAsync(method: "session/prompt") { _ in
            await MainActor.run { entered = true }
            await never.wait()
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }
        #expect(runner.sendRecoveryContext("Here is the transcript."))
        #expect(await awaitCondition { entered })
        await runner.userCancel()
        #expect(await awaitCondition { !usage.isEmpty })
        #expect(usage.map(\.result) == [.cancelled])
        #expect(usage.first?.recovery == true && usage.first?.quota == nil)
        #expect(completions.isEmpty)
        await never.open()
    }

    /// Stopping a turn reports its completion at once, but its usage waits for the prompt's result, which carries its
    /// tokens; if none comes within the bound it is recorded without them. Either way, once, with the model it was
    /// sent with.
    @Test(arguments: [true, false])
    func aStoppedTurnsUsageWaitsForItsResult(settles: Bool) async throws {
        var completions: [ACPTurnCompletion] = []
        var usage: [ACPTurnCompletion] = []
        let waited = AsyncGate()
        var timedOut = false
        let (runner, mock) = try makeRunner(
            onTurnCompleted: { completions.append($0) }, onTurnUsage: { usage.append($0) },
            usageWaitSleep: { _ in
                await waited.wait()
                await MainActor.run { timedOut = true }
            })
        var responded = false
        runner.onPromptResponseProcessedForTesting = { _ in responded = true }
        let result = AsyncGate()
        var entered = false
        mock.scriptAsync(method: "session/prompt") { _ in
            await MainActor.run { entered = true }
            await result.wait()
            return Data(#"{"stopReason":"cancelled","_meta":{"quota":{"token_count":{"totalTokens":120}}}}"#.utf8)
        }
        runner.session.currentModel = "opus"
        runner.send(text: "hello", attachments: []) { _ in }
        #expect(await awaitCondition { entered })
        await runner.userCancel()
        // A model picked before the result comes is the next turn's.
        runner.session.currentModel = "sonnet"
        #expect(completions.map(\.result) == [.cancelled])
        #expect(usage.isEmpty)
        await (settles ? result : waited).open()
        #expect(await awaitCondition { usage.count == 1 })
        // The other path then finds it reported.
        await result.open()
        await waited.open()
        #expect(await awaitCondition { timedOut && responded })
        await Task.yield()
        #expect(usage.map(\.result) == [.cancelled])
        #expect(usage.first?.quota?.tokenCount?.totalTokens == (settles ? 120 : nil))
        #expect(usage.first?.model == "opus")
    }

    /// A stopped turn's result that comes while its successor is still preparing keeps the cost sent meanwhile:
    /// the successor's usage starts only when it is sent.
    @Test func aStoppedTurnKeepsTheCostSentWhileItsSuccessorPrepares() async throws {
        var usage: [ACPTurnCompletion] = []
        let never = AsyncGate()
        let context = AsyncGate()
        var contexts = 0
        let (runner, mock) = try makeRunner(
            onTurnUsage: { usage.append($0) },
            pluginContext: { _ in
                contexts += 1
                if contexts == 2 { await context.wait() }
                return []
            },
            usageWaitSleep: { _ in await never.wait() })
        runner.start()
        defer { runner.stop() }
        let result = AsyncGate()
        var entered = false
        mock.scriptAsync(method: "session/prompt") { _ in
            await MainActor.run { entered = true }
            await result.wait()
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }
        runner.send(text: "first", attachments: []) { _ in }
        #expect(await awaitCondition { entered })
        await runner.userCancel()
        runner.send(text: "second", attachments: []) { _ in }
        #expect(await awaitCondition { contexts == 2 })
        mock.emit(.init(sessionId: "s", update: .usageUpdate(.init(used: 1, size: 10, cost: .init(amount: 0.5, currency: "USD")))))
        await result.open()
        #expect(await awaitCondition { usage.count == 1 })
        #expect(await usage.first?.cost?.resolve()?.amount == 0.5)
        await context.open()
        await never.open()
    }

    /// A stopped turn whose result comes after later prompts were sent ends where the first of them was sent, even
    /// when that one has since failed without reaching the agent: a cost sent after it is not the stopped turn's.
    @Test(arguments: [false, true])
    func aStoppedTurnsCostEndsWhereTheNextPromptWasSent(nextFails: Bool) async throws {
        var completions: [ACPTurnCompletion] = []
        var usage: [ACPTurnCompletion] = []
        let never = AsyncGate()
        let (runner, mock) = try makeRunner(
            onTurnCompleted: { completions.append($0) }, onTurnUsage: { usage.append($0) },
            usageWaitSleep: { _ in await never.wait() })
        runner.start()
        defer { runner.stop() }
        let first = AsyncGate()
        var entered = 0
        mock.scriptAsync(method: "session/prompt") { _ in
            let call = await MainActor.run {
                entered += 1
                return entered
            }
            if call == 2, nextFails { throw ACPClientError.notRunning }
            await (call == 1 ? first : never).wait()
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }
        runner.send(text: "A", attachments: []) { _ in }
        #expect(await awaitCondition { entered == 1 })
        await runner.userCancel()
        runner.send(text: "B", attachments: []) { _ in }
        #expect(await awaitCondition { entered == 2 && completions.count == (nextFails ? 2 : 1) })
        mock.emit(.init(sessionId: "s", update: .usageUpdate(.init(used: 1, size: 10, cost: .init(amount: 0.3, currency: "USD")))))
        if !nextFails {
            await runner.userCancel()
            runner.send(text: "C", attachments: []) { _ in }
            #expect(await awaitCondition { entered == 3 })
        }
        await first.open()
        #expect(await awaitCondition { usage.count == 1 })
        #expect(await usage.first?.cost?.resolve() == nil)
        await never.open()
    }

    /// A stopped turn whose result comes only after the next turn finished is still recorded first, so the next turn's
    /// cost is measured from it: the next turn's usage waits for it, until its result comes or the wait is over.
    @Test(arguments: [true, false])
    func aStoppedTurnIsRecordedBeforeTheTurnAfterIt(settles: Bool) async throws {
        var completions: [ACPTurnCompletion] = []
        var usage: [ACPTurnCompletion] = []
        let waited = AsyncGate()
        let (runner, mock) = try makeRunner(
            onTurnCompleted: { completions.append($0) }, onTurnUsage: { usage.append($0) },
            usageWaitSleep: { _ in await waited.wait() })
        runner.start()
        defer { runner.stop() }
        let first = AsyncGate()
        let second = AsyncGate()
        var entered = 0
        mock.scriptAsync(method: "session/prompt") { _ in
            let call = await MainActor.run {
                entered += 1
                return entered
            }
            await (call == 1 ? first : second).wait()
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }
        func cost(_ amount: Double) -> ACPSessionUpdateParams {
            .init(sessionId: "s", update: .usageUpdate(.init(used: 1, size: 10, cost: .init(amount: amount, currency: "USD"))))
        }
        runner.send(text: "A", attachments: []) { _ in }
        #expect(await awaitCondition { entered == 1 })
        mock.emit(cost(0.5))
        await runner.userCancel()
        runner.send(text: "B", attachments: []) { _ in }
        #expect(await awaitCondition { entered == 2 })
        mock.emit(cost(0.8))
        await second.open()
        #expect(await awaitCondition { completions.count == 2 })
        #expect(usage.isEmpty)
        await (settles ? first : waited).open()
        #expect(await awaitCondition { usage.count == 2 })
        #expect(usage.map(\.result) == [.cancelled, .completed])
        #expect(await usage.first?.cost?.resolve()?.amount == 0.5)
        #expect(await usage.last?.cost?.resolve()?.amount == 0.8)
        // B ended when it finished, not when A let its usage go.
        #expect(try #require(usage.last?.endedAt) <= #require(usage.first?.endedAt))
        await first.open()
        await waited.open()
    }

    /// A stopped turn keeps its own cost however many the next turn sends before its result arrives.
    @Test func aStoppedTurnKeepsItsCostThroughManyOfTheNextTurns() async throws {
        var usage: [ACPTurnCompletion] = []
        let never = AsyncGate()
        let (runner, mock) = try makeRunner(onTurnUsage: { usage.append($0) }, usageWaitSleep: { _ in await never.wait() })
        var dequeued = 0
        runner.beforeDequeueForTesting = { dequeued += 1 }
        runner.start()
        defer { runner.stop() }
        let first = AsyncGate()
        var entered = 0
        mock.scriptAsync(method: "session/prompt") { _ in
            let call = await MainActor.run {
                entered += 1
                return entered
            }
            await (call == 1 ? first : never).wait()
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }
        func cost(_ amount: Double?) -> ACPSessionUpdateParams {
            .init(sessionId: "s", update: .usageUpdate(.init(used: 1, size: 10, cost: amount.map { .init(amount: $0, currency: "USD") })))
        }
        runner.send(text: "A", attachments: []) { _ in }
        #expect(await awaitCondition { entered == 1 })
        mock.emit(cost(0.5))
        await runner.userCancel()
        runner.send(text: "B", attachments: []) { _ in }
        #expect(await awaitCondition { entered == 2 })
        for step in 1...40 { mock.emit(cost(0.5 + Double(step) / 100)) }
        // Reaching the one after them means all of them were taken off the stream.
        mock.emit(cost(nil))
        #expect(await awaitCondition { dequeued == 42 })
        await first.open()
        #expect(await awaitCondition { usage.count == 1 })
        #expect(await usage.first?.cost?.resolve()?.amount == 0.5)
        await never.open()
    }

    /// More stopped turns waiting on their results than the runner keeps: the oldest is still recorded, without
    /// tokens, when it makes room.
    @Test func aStoppedTurnPastTheKeptOnesIsStillRecorded() async throws {
        var usage: [ACPTurnCompletion] = []
        let never = AsyncGate()
        let (runner, mock) = try makeRunner(onTurnUsage: { usage.append($0) }, usageWaitSleep: { _ in await never.wait() })
        var entered = 0
        mock.scriptAsync(method: "session/prompt") { _ in
            await MainActor.run { entered += 1 }
            await never.wait()
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }
        for sent in 1...9 {
            runner.send(text: "hello \(sent)", attachments: []) { _ in }
            #expect(await awaitCondition { entered == sent })
            await runner.userCancel()
        }
        #expect(await awaitCondition { usage.count == 1 })
        #expect(usage.first?.result == .cancelled && usage.first?.quota == nil)
        await never.open()
    }

    /// A transport reports a handoff even for a request it failed to send, before or after the failure resumes: a
    /// failed send stays unsent either way, so a retired runner never records it.
    @Test func aFailedSendStaysUnsentWhicheverOrderItsHandoffIsReported() {
        let handoffs = PromptHandoffs()
        handoffs.markUnsent(1)
        handoffs.mark(1)
        handoffs.mark(2)
        handoffs.markUnsent(2)
        handoffs.mark(3)
        #expect(!handoffs.contains(1) && !handoffs.contains(2) && handoffs.contains(3))
    }

    @Test("send attaches its checkpoint before dispatch", arguments: [false, true])
    func sendAttachesCheckpointBeforePrompt(nativeSteering: Bool) async throws {
        let checkpointID = UUID()
        var capturedPrompt: String?
        var capturedHasAttachments: Bool?
        let (runner, mock) = try makeRunner(onCheckpointCapture: { prompt, hasAttachments in
            capturedPrompt = prompt
            capturedHasAttachments = hasAttachments
            return checkpointID
        })
        if nativeSteering {
            runner.session.agentState = .ready
            runner.session.supportsSteering = true
            runner.session.transcript.streamingState = .streaming
        }
        mock.script(method: nativeSteering ? "_session/steering" : "session/prompt") { _ in
            guard case .user(_, _, _, let attachments, _, _) = runner.session.transcript.messages.last,
                  attachments.map(\.checkpointID) == [checkpointID] else {
                throw JSONRPCError(code: -32000, message: "checkpoint missing", data: nil)
            }
            return nativeSteering ? Data(#"{"outcome":"injected"}"#.utf8) : Data(#"{"stopReason":"end_turn"}"#.utf8)
        }

        let succeeded = await withCheckedContinuation { continuation in
            runner.send(text: "hello", attachments: [], intent: nativeSteering ? .steer : .auto) { continuation.resume(returning: $0) }
        }

        #expect(succeeded)
        #expect(capturedPrompt == "hello")
        #expect(capturedHasAttachments == false)
    }

    @Test("user cancellation clears retryable Codex status")
    func userCancellationClearsRetryStatus() async throws {
        let (runner, _) = try makeRunner()
        let retry = AnyCodable(["codex": AnyCodable(["error": AnyCodable([
            "willRetry": AnyCodable(true), "message": AnyCodable("Retrying")
        ])])])
        runner.session.apply(.sessionInfoUpdate(.init(title: nil, metadata: retry)))

        await runner.userCancel()

        #expect(runner.session.retryStatus == nil)
    }

    @Test("user cancellation reports whether the cancel reached the agent", arguments: [true, false])
    func userCancellationReportsWhetherItWasSent(leaseConfirmed: Bool) async throws {
        let (runner, _) = try makeRunner(validateLease: { leaseConfirmed })

        #expect(await runner.userCancel() == leaseConfirmed)
    }

    @Test("recording a submitted prompt keeps the suspended composer draft until prompt completion")
    func recordingPromptKeepsSuspendedDraftUntilPromptCompletion() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-recorded-draft-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let submitted = ACPComposerDraft(segments: [.text("hello")])
        try store.upsertComposerDraft(
            sessionId: "s",
            draft: submitted,
            updatedAt: 1,
            submittedRecovery: true
        )
        let client = StreamingBatchACPClient()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: client),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path
        )

        var completion: Bool?
        runner.send(
            text: "hello",
            attachments: [],
            intent: .auto,
            draft: submitted
        ) { succeeded in
            completion = succeeded
        }

        try await waitUntil {
            session.transcript.messages.contains(where: {
                if case .user(_, _, "hello", _, _, _) = $0 { return true }
                return false
            })
        }
        #expect(try store.loadComposerDraft(sessionId: "s") == submitted)
        #expect(completion == nil)

        await client.finishPrompt()
        try await waitUntil { completion == true }
        #expect(try store.loadComposerDraft(sessionId: "s") == submitted)
    }

    @Test("prompt completion waits for yielded updates before marking output boundary")
    func promptCompletionWaitsForYieldedUpdatesBeforeBoundary() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-runner-boundary-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "codex", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let client = BoundaryRaceClient()
        let session = ACPSession(id: "s", agentId: "codex", worktreeId: "wt", title: "t")
        session.agentState = .ready
        var turns: [NextPromptCompletedTurn] = []
        var observedQueueWasEmpty = false
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: client),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            onSuccessfulTurn: {
                turns.append($0)
                observedQueueWasEmpty = session.queue.isEmpty
                    && session.transcript.streamingState == .idle
            }
        )
        runner.start()

        var completion: Bool?
        runner.send(text: "hello", attachments: []) { succeeded in
            completion = succeeded
        }

        try await waitUntil { completion == true }
        #expect(session.transcript.completedOutputBoundaryMessageIds.isEmpty)
        #expect(turns.isEmpty)

        client.emitReserved(.agentMessageChunk(.text(" second")))
        try await waitUntil {
            guard session.transcript.messages.count == 2,
                  case .agent(_, _, let buffer) = session.transcript.messages[1]
            else { return false }
            return buffer.value == "first second"
                && session.transcript.completedOutputBoundaryMessageIds == [session.transcript.messages[1].stableId]
        }
        try await waitUntil { turns.count == 1 }
        #expect(observedQueueWasEmpty)
        if case .user(let userID, _, _, _, _, _) = session.transcript.messages[0] {
            #expect(turns[0].sessionID == "s")
            #expect(turns[0].incarnation == session.incarnation)
            #expect(turns[0].promptID == 0)
            #expect(turns[0].userMessageID == userID)
            #expect(turns[0].transcriptRevision == session.transcript.conversationRevision)
        } else {
            Issue.record("expected recorded user row")
        }

        client.emitFresh(.agentMessageChunk(.text("next task")))
        try await waitUntil { session.transcript.messages.count == 3 }
        if case .agent(_, _, let first) = session.transcript.messages[1],
           case .agent(_, _, let second) = session.transcript.messages[2] {
            #expect(first.value == "first second")
            #expect(second.value == "next task")
        } else {
            Issue.record("expected completed output and next output in separate agent messages")
        }
    }

    @Test("failed and recovery prompts do not publish successful user turns")
    func failedAndRecoveryPromptsDoNotPublishTurns() async throws {
        var turns: [NextPromptCompletedTurn] = []
        let (runner, mock) = try makeRunner(onSuccessfulTurn: { turns.append($0) })
        runner.turnPublicationTasksForTesting = [:]
        runner.session.agentState = .ready
        let recoveryProcessed = AsyncGate()
        runner.onPromptResponseProcessedForTesting = { promptID in
            if promptID == 1 { Task { await recoveryProcessed.open() } }
        }
        runner.send(text: "fails", attachments: [])
        try await waitUntil { runner.session.lastError != nil }
        #expect(turns.isEmpty)

        mock.script(method: "session/prompt") { _ in Data(#"{"stopReason":"end_turn"}"#.utf8) }
        let accepted = runner.sendRecoveryContext("restore")
        #expect(accepted)
        await recoveryProcessed.wait()
        await runner.waitForTurnPublicationForTesting(promptID: 1)
        #expect(turns.isEmpty)

        runner.send(text: "ordinary", attachments: [])
        try await waitUntil { turns.count == 1 }
        #expect(turns.map(\.promptID) == [2])
    }

    @Test("automated and delegated prompt success do not publish a normal user turn", arguments: [false, true])
    func nonUserPromptDoesNotPublishTurn(delegated: Bool) async throws {
        var turns: [NextPromptCompletedTurn] = []
        let (runner, mock) = try makeRunner(onSuccessfulTurn: { turns.append($0) })
        runner.turnPublicationTasksForTesting = [:]
        runner.session.agentState = .ready
        mock.script(method: "session/prompt") { _ in Data(#"{"stopReason":"end_turn"}"#.utf8) }
        let promptProcessed = AsyncGate()
        runner.onPromptResponseProcessedForTesting = { promptID in
            if promptID == 0 { Task { await promptProcessed.open() } }
        }
        var promptFinished: Bool?
        if delegated {
            runner.sendNow(
                blocks: [.text("delegated")],
                queuedItemId: nil,
                delegatedSource: ACPDelegatedPromptSource(sessionId: "parent", messageId: "message"),
                onPromptFinished: { promptFinished = $0 }
            )
        } else {
            runner.sendNow(blocks: [.text("automation")], queuedItemId: nil,
                normalUserTurn: false, onPromptFinished: { promptFinished = $0 })
        }
        await promptProcessed.wait()
        #expect(promptFinished == true)
        await runner.waitForTurnPublicationForTesting(promptID: 0)
        #expect(turns.isEmpty)
        runner.send(text: "ordinary", attachments: [])
        try await waitUntil { turns.count == 1 }
        #expect(turns.map(\.promptID) == [1])
    }

    @Test("prompt IDs continue across runner reattach for the same session incarnation")
    func promptIDsContinueAcrossRunnerReattach() async throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-runner-turn-id-\(UUID().uuidString).sqlite").path
        let store = try ACPSessionStore(path: path)
        try store.upsertSession(.init(id: "s", agentId: "codex", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let session = ACPSession(id: "s", agentId: "codex", worktreeId: "wt", title: "t")
        session.agentState = .ready
        var turns: [NextPromptCompletedTurn] = []
        let firstClient = ACPMockClient()
        firstClient.script(method: "session/prompt") { _ in Data(#"{"stopReason":"end_turn"}"#.utf8) }
        let first = ACPSessionRunner(session: session, connection: ACPConnection(client: firstClient),
            store: store, sessionId: "s", worktreePath: FileManager.default.temporaryDirectory.path,
            onSuccessfulTurn: { turns.append($0) })
        first.send(text: "first", attachments: [])
        try await waitUntil { turns.count == 1 }
        first.stop()

        let secondClient = ACPMockClient()
        secondClient.script(method: "session/prompt") { _ in Data(#"{"stopReason":"end_turn"}"#.utf8) }
        let second = ACPSessionRunner(session: session, connection: ACPConnection(client: secondClient),
            store: store, sessionId: "s", worktreePath: FileManager.default.temporaryDirectory.path,
            onSuccessfulTurn: { turns.append($0) })
        second.send(text: "second", attachments: [])
        try await waitUntil { turns.count == 2 }
        #expect(turns.map(\.promptID) == [0, 1])
        #expect(turns[0].incarnation == turns[1].incarnation)
    }

    @Test("submits queue while completed output boundary is waiting for updates")
    func submitQueuesWhileCompletedBoundaryWaitsForUpdates() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-runner-boundary-submit-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "codex", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let client = BoundaryRaceClient()
        let session = ACPSession(id: "s", agentId: "codex", worktreeId: "wt", title: "t")
        session.agentState = .ready
        var turns: [NextPromptCompletedTurn] = []
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: client),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            onSuccessfulTurn: { turns.append($0) }
        )
        runner.start()

        var firstCompletion: Bool?
        runner.send(text: "hello", attachments: []) { succeeded in
            firstCompletion = succeeded
        }
        try await waitUntil { firstCompletion == true }
        #expect(session.transcript.streamingState == .streaming)
        #expect(turns.isEmpty)

        var secondAccepted: Bool?
        runner.send(blocks: [.text("next")], intent: .auto) { succeeded in
            secondAccepted = succeeded
        }
        try await waitUntil { secondAccepted == true }
        #expect(session.queue.count == 1)
        #expect(client.sent.filter { $0.method == "session/prompt" }.count == 1)

        client.emitReserved(.agentMessageChunk(.text(" second")))
        try await waitUntil {
            client.sent.filter { $0.method == "session/prompt" }.count == 2
                && session.transcript.messages.count >= 3
        }
        #expect(turns.isEmpty)

        if case .user(_, _, let firstUser, _, _, _) = session.transcript.messages[0],
           case .agent(_, _, let firstAnswer) = session.transcript.messages[1],
           case .user(_, _, let secondUser, _, _, _) = session.transcript.messages[2] {
            #expect(firstUser == "hello")
            #expect(firstAnswer.value == "first second")
            #expect(secondUser == "next")
        } else {
            Issue.record("expected delayed chunk to land before the queued next prompt")
        }
    }

    @Test("update stream end flush leaves queued prompt for next attach")
    func updateStreamEndFlushLeavesQueuedPromptForNextAttach() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-runner-boundary-disconnect-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "codex", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let client = BoundaryRaceClient()
        let session = ACPSession(id: "s", agentId: "codex", worktreeId: "wt", title: "t")
        session.agentState = .ready
        var turns: [NextPromptCompletedTurn] = []
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: client),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            onSuccessfulTurn: { turns.append($0) },
            incomingUpdateCoalesceNanos: 500_000_000
        )
        runner.start()
        defer { runner.stop() }

        var firstCompletion: Bool?
        runner.send(text: "hello", attachments: []) { succeeded in
            firstCompletion = succeeded
        }
        try await waitUntil { firstCompletion == true }
        #expect(session.transcript.streamingState == .streaming)

        var secondAccepted: Bool?
        runner.send(blocks: [.text("next")], intent: .auto) { succeeded in
            secondAccepted = succeeded
        }
        try await waitUntil { secondAccepted == true }
        #expect(session.queue.count == 1)
        #expect(client.sent.filter { $0.method == "session/prompt" }.count == 1)

        client.emitReserved(.agentMessageChunk(.text(" second")))
        await client.shutdown()

        try await waitUntil {
            session.agentState == .disconnected
                && session.transcript.messages.count >= 3
        }

        #expect(client.sent.filter { $0.method == "session/prompt" }.count == 1)
        #expect(session.queue.count == 1)
        #expect(session.queue.first?.status == .pending)
        #expect(turns.isEmpty)
        if case .agent(_, _, let answer) = session.transcript.messages[1],
           case .systemNotice(_, let text) = session.transcript.messages[2] {
            #expect(answer.value == "first second")
            #expect(text == "Agent disconnected.")
        } else {
            Issue.record("expected completed answer and disconnect notice without draining queue")
        }
    }

    @Test("stop flush leaves queued prompt for next attach")
    func stopFlushLeavesQueuedPromptForNextAttach() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-runner-boundary-stop-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "codex", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let client = BoundaryRaceClient()
        let session = ACPSession(id: "s", agentId: "codex", worktreeId: "wt", title: "t")
        session.agentState = .ready
        var turns: [NextPromptCompletedTurn] = []
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: client),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            onSuccessfulTurn: { turns.append($0) },
            incomingUpdateCoalesceNanos: 500_000_000
        )
        runner.start()

        var firstCompletion: Bool?
        runner.send(text: "hello", attachments: []) { succeeded in
            firstCompletion = succeeded
        }
        try await waitUntil { firstCompletion == true }

        var secondAccepted: Bool?
        runner.send(blocks: [.text("next")], intent: .auto) { succeeded in
            secondAccepted = succeeded
        }
        try await waitUntil { secondAccepted == true }
        #expect(session.queue.count == 1)
        #expect(client.sent.filter { $0.method == "session/prompt" }.count == 1)

        client.emitReserved(.agentMessageChunk(.text(" second")))
        try await Task.sleep(nanoseconds: 50_000_000)
        runner.stop()
        await client.shutdown()

        #expect(client.sent.filter { $0.method == "session/prompt" }.count == 1)
        #expect(session.queue.count == 1)
        #expect(session.queue.first?.status == .pending)
        #expect(turns.isEmpty)
        if case .agent(_, _, let answer) = session.transcript.messages[1] {
            #expect(answer.value == "first second")
        } else {
            Issue.record("expected completed answer without draining queue")
        }
    }

    @Test("stale completed boundary does not idle active steer replacement")
    func staleCompletedBoundaryDoesNotIdleActiveSteerReplacement() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-runner-boundary-steer-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "codex", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let client = BoundaryRaceClient()
        let replacementGate = AsyncGate()
        client.holdSecondPrompt(until: replacementGate)
        let session = ACPSession(id: "s", agentId: "codex", worktreeId: "wt", title: "t")
        session.agentState = .ready
        var turns: [NextPromptCompletedTurn] = []
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: client),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            onSuccessfulTurn: { turns.append($0) }
        )
        runner.start()

        var firstCompletion: Bool?
        runner.send(text: "hello", attachments: []) { succeeded in
            firstCompletion = succeeded
        }
        try await waitUntil { firstCompletion == true }
        #expect(session.transcript.streamingState == .streaming)
        #expect(turns.isEmpty)

        var replacementCompletion: Bool?
        runner.send(blocks: [.text("replacement")], intent: .steer) { succeeded in
            replacementCompletion = succeeded
        }
        try await waitUntil {
            client.sent.filter { $0.method == "session/prompt" }.count == 2
                && session.transcript.streamingState == .streaming
        }

        client.emitReserved(.agentMessageChunk(.text(" old-tail")))
        try await waitUntil {
            session.transcript.messages.contains {
                if case .agent(_, _, let buffer) = $0 { return buffer.value.contains("old-tail") }
                return false
            }
        }
        #expect(session.transcript.streamingState == .streaming)
        #expect(turns.isEmpty)

        await replacementGate.open()
        try await waitUntil { replacementCompletion == true }
        #expect(turns.isEmpty)
        client.emitReserved(.agentMessageChunk(.text(" replacement-tail")))
        try await waitUntil { turns.count == 1 }
        #expect(turns.map(\.promptID) == [1])
    }

    @Test("send treats user-cancelled prompt errors as accepted completion")
    func sendTreatsCancelledPromptErrorsAsAcceptedCompletion() async throws {
        let (runner, mock) = try makeRunner()
        let promptStarted = AsyncGate()
        let finishPrompt = AsyncGate()
        mock.scriptAsync(method: "session/prompt") { _ in
            await promptStarted.open()
            await finishPrompt.wait()
            throw ACPClientError.noScript(method: "session/prompt")
        }

        var completion: Bool?
        runner.send(text: "hello", attachments: []) { succeeded in
            completion = succeeded
        }
        await promptStarted.wait()

        await runner.userCancel()
        await finishPrompt.open()

        for _ in 0..<20 where completion == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(completion == true)
        #expect(runner.session.lastError == nil)
        #expect(runner.session.transcript.streamingState == .idle)
        #expect(mock.sent.contains { $0.method == "session/cancel" })
    }

    @Test("user cancel completion does not depend on the prompt response's stopReason")
    func userCancelCompletionIgnoresStopReason() async throws {
        // Copilot 1.0.85+ returns stopReason "end_turn" instead of
        // "cancelled" on a user-initiated stop (github/copilot-cli#4561).
        // ACPConnection.prompt(...) never decodes stopReason at all — the
        // completion callback and transcript state must settle the same
        // way no matter what the field says.
        var turns: [NextPromptCompletedTurn] = []
        let (runner, mock) = try makeRunner(onSuccessfulTurn: { turns.append($0) })
        runner.turnPublicationTasksForTesting = [:]
        runner.session.agentState = .ready
        let cancelledProcessed = AsyncGate()
        runner.onPromptResponseProcessedForTesting = { promptID in
            if promptID == 0 { Task { await cancelledProcessed.open() } }
        }
        let promptStarted = AsyncGate()
        let finishPrompt = AsyncGate()
        mock.scriptAsync(method: "session/prompt") { _ in
            await promptStarted.open()
            await finishPrompt.wait()
            return try JSONEncoder().encode(["stopReason": "end_turn"])
        }

        var completion: Bool?
        runner.send(text: "hello", attachments: []) { succeeded in
            completion = succeeded
        }
        await promptStarted.wait()
        await runner.userCancel()
        await finishPrompt.open()
        await cancelledProcessed.wait()
        await runner.waitForTurnPublicationForTesting(promptID: 0)
        #expect(completion == true)
        #expect(runner.session.lastError == nil)
        #expect(runner.session.transcript.streamingState == .idle)
        #expect(turns.isEmpty)
        mock.script(method: "session/prompt") { _ in Data(#"{"stopReason":"end_turn"}"#.utf8) }
        runner.send(text: "after cancel", attachments: [])
        try await waitUntil { turns.count == 1 }
        #expect(turns.map(\.promptID) == [1])
    }

    @Test("user cancel invokes the pending input cancellation hook")
    func userCancelInvokesInputCancellation() async throws {
        var didCancelInput = false
        let (runner, _) = try makeRunner {
            didCancelInput = true
        }

        await runner.userCancel()

        #expect(didCancelInput)
    }

    @Test("cancelled prompt completion does not idle a newer prompt")
    func cancelledPromptCompletionDoesNotIdleNewerPrompt() async throws {
        let (runner, mock) = try makeRunner()
        let promptCounter = AsyncCounter()
        let firstStarted = AsyncGate()
        let finishFirst = AsyncGate()
        let secondStarted = AsyncGate()
        let finishSecond = AsyncGate()
        mock.scriptAsync(method: "session/prompt") { _ in
            let promptNumber = await promptCounter.next()
            if promptNumber == 1 {
                await firstStarted.open()
                await finishFirst.wait()
                throw ACPClientError.noScript(method: "session/prompt")
            }
            await secondStarted.open()
            await finishSecond.wait()
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }

        var firstCompletion: Bool?
        var secondCompletion: Bool?
        runner.send(text: "first", attachments: []) { succeeded in
            firstCompletion = succeeded
        }
        await firstStarted.wait()
        await runner.userCancel()

        runner.send(text: "second", attachments: []) { succeeded in
            secondCompletion = succeeded
        }
        await secondStarted.wait()
        await finishFirst.open()

        for _ in 0..<20 where firstCompletion == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(firstCompletion == nil)
        #expect(secondCompletion == nil)
        #expect(runner.session.transcript.streamingState == .streaming)

        await finishSecond.open()
        for _ in 0..<20 where secondCompletion == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(secondCompletion == true)
        #expect(runner.session.transcript.streamingState == .idle)
    }

    @Test("cancelled prompt success does not complete over a newer prompt")
    func cancelledPromptSuccessDoesNotCompleteOverNewerPrompt() async throws {
        var turns: [NextPromptCompletedTurn] = []
        let (runner, mock) = try makeRunner(onSuccessfulTurn: { turns.append($0) })
        runner.turnPublicationTasksForTesting = [:]
        runner.session.agentState = .ready
        let staleProcessed = AsyncGate()
        let successorProcessed = AsyncGate()
        runner.onPromptResponseProcessedForTesting = { promptID in
            if promptID == 0 { Task { await staleProcessed.open() } }
            if promptID == 1 { Task { await successorProcessed.open() } }
        }
        let promptCounter = AsyncCounter()
        let firstStarted = AsyncGate()
        let finishFirst = AsyncGate()
        let secondStarted = AsyncGate()
        let finishSecond = AsyncGate()
        mock.scriptAsync(method: "session/prompt") { _ in
            let promptNumber = await promptCounter.next()
            if promptNumber == 1 {
                await firstStarted.open()
                await finishFirst.wait()
                return Data(#"{"stopReason":"end_turn"}"#.utf8)
            }
            await secondStarted.open()
            await finishSecond.wait()
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }

        var firstCompletion: Bool?
        var secondCompletion: Bool?
        runner.send(text: "first", attachments: []) { succeeded in
            firstCompletion = succeeded
        }
        await firstStarted.wait()
        await runner.userCancel()

        runner.send(text: "second", attachments: []) { succeeded in
            secondCompletion = succeeded
        }
        await secondStarted.wait()
        await finishFirst.open()
        await staleProcessed.wait()
        await runner.waitForTurnPublicationForTesting(promptID: 0)
        #expect(firstCompletion == nil)
        #expect(secondCompletion == nil)
        #expect(runner.session.transcript.streamingState == .streaming)
        #expect(turns.isEmpty)

        await finishSecond.open()
        await successorProcessed.wait()
        await runner.waitForTurnPublicationForTesting(promptID: 1)
        #expect(runner.turnPublicationTasksForTesting?.isEmpty == true)
        #expect(secondCompletion == true)
        #expect(runner.session.transcript.streamingState == .idle)
        #expect(turns.map(\.promptID) == [1])
    }

    @Test("session_info_update updates live session and persistence without Alas workspace context")
    func sessionInfoUpdateRenamesGeneratedSession() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-title-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(
            id: "s",
            agentId: "claude",
            title: "Old generated",
            titleSource: .generated,
            currentModel: nil,
            currentMode: nil,
            autoRun: false,
            createdAt: 1,
            updatedAt: 2,
            lastOpenedAt: 3,
            archived: false
        ))

        var callbackTitles: [String] = []
        let mock = ACPMockClient()
        let session = ACPSession(
            id: "s",
            agentId: "claude",
            worktreeId: "wt",
            title: "Old generated",
            titleSource: .generated
        )
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            onSessionTitleUpdated: { callbackTitles.append($0) }
        )
        runner.start()
        defer { runner.stop() }

        // Codex titles a session with its first prompt, which starts with the
        // workspace context; cut off inside it, nothing of the user's is left.
        mock.emit(.init(
            sessionId: "s",
            update: .sessionInfoUpdate(.init(title: "<alas-workspace-context> Private metadata…"))
        ))
        mock.emit(.init(
            sessionId: "s",
            update: .sessionInfoUpdate(.init(
                title: "<alas-workspace-context> Private metadata </alas-workspace-context>  Adapter Title  ",
                updatedAt: "2026-06-25T12:34:56Z"
            ))
        ))

        try await waitUntil {
            session.title == "Adapter Title"
                && session.titleSource == .provider
                && callbackTitles == ["Adapter Title"]
        }

        let row = try #require(try store.loadSession(id: "s"))
        #expect(row.title == "Adapter Title")
        #expect(row.titleSource == .provider)
    }

    @Test("session_config_options_update persists non-model config values")
    func sessionConfigOptionsUpdatePersistsNonModelValues() async throws {
        let (runner, mock) = try makeRunner()
        runner.start()
        defer { runner.stop() }

        mock.emit(.init(
            sessionId: "s",
            update: .sessionConfigOptionsUpdate([
                ACPConfigOption(
                    id: "effort",
                    name: "Thinking",
                    currentValue: "high",
                    options: [
                        ACPConfigOptionItem(id: "medium", name: "Medium"),
                        ACPConfigOptionItem(id: "high", name: "High"),
                    ]
                ),
                ACPConfigOption(
                    id: "autoApprove",
                    name: "Auto approve",
                    type: "boolean",
                    currentValue: .boolean(true)
                ),
            ])
        ))

        try await waitUntil {
            runner.session.availableConfigOptions.count == 2
        }
        await runner.flushPersistence()
        let row = try #require(try await runner.persistence.loadSession(id: "s"))
        #expect(row.configOptionValues == [
            "effort": .string("high"),
            "autoApprove": .boolean(true),
        ])
    }

    @Test("session row persistence preserves config values during restoration")
    func sessionRowPersistencePreservesConfigValuesDuringRestoration() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-config-restore-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let persistedValues: [String: ACPConfigValue] = ["effort": .string("high")]
        try store.upsertSession(.init(
            id: "s",
            agentId: "claude",
            title: "t",
            currentModel: nil,
            currentMode: nil,
            configOptionValues: persistedValues,
            autoRun: false,
            createdAt: 0,
            updatedAt: 0,
            lastOpenedAt: 0,
            archived: false
        ))
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        session.availableConfigOptions = [ACPConfigOption(
            id: "effort",
            name: "Thinking",
            currentValue: "medium",
            options: [
                ACPConfigOptionItem(id: "medium", name: "Medium"),
                ACPConfigOptionItem(id: "high", name: "High"),
            ]
        )]
        session.isRestoringPersistedConfigOptions = true
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: ACPMockClient()),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path
        )

        runner.persistSessionRow()
        await runner.flushPersistence()

        #expect(try store.loadSession(id: "s")?.configOptionValues == persistedValues)
    }

    @Test("session_info_update preserves manual title")
    func sessionInfoUpdatePreservesManualTitle() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-title-manual-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(
            id: "s",
            agentId: "claude",
            title: "User Title",
            titleSource: .manual,
            currentModel: nil,
            currentMode: nil,
            autoRun: false,
            createdAt: 1,
            updatedAt: 2,
            lastOpenedAt: 3,
            archived: false
        ))

        var callbackTitles: [String] = []
        let mock = ACPMockClient()
        let session = ACPSession(
            id: "s",
            agentId: "claude",
            worktreeId: "wt",
            title: "User Title",
            titleSource: .manual
        )
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            onSessionTitleUpdated: { callbackTitles.append($0) }
        )
        runner.start()
        defer { runner.stop() }

        mock.emit(.init(
            sessionId: "s",
            update: .sessionInfoUpdate(.init(title: "Adapter Title", updatedAt: nil))
        ))

        try await Task.sleep(nanoseconds: 50_000_000)

        let row = try #require(try store.loadSession(id: "s"))
        #expect(session.title == "User Title")
        #expect(session.titleSource == .manual)
        #expect(row.title == "User Title")
        #expect(row.titleSource == .manual)
        #expect(callbackTitles.isEmpty)
    }

    @Test("session_info_update ignores empty title")
    func sessionInfoUpdateIgnoresEmptyTitle() async throws {
        let (runner, mock) = try makeRunner()
        runner.start()
        defer { runner.stop() }

        mock.emit(.init(
            sessionId: "s",
            update: .sessionInfoUpdate(.init(title: "   \n ", updatedAt: nil))
        ))

        try await Task.sleep(nanoseconds: 50_000_000)

        await runner.flushPersistence()
        let row = try #require(try await runner.persistence.loadSession(id: "s"))
        #expect(runner.session.title == "t")
        #expect(row.title == "t")
    }

    @Test("session_info_update null title clears generated title")
    func sessionInfoUpdateNullTitleClearsGeneratedTitle() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-title-clear-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(
            id: "s",
            agentId: "claude",
            title: "Generated title",
            titleSource: .generated,
            currentModel: nil,
            currentMode: nil,
            autoRun: false,
            createdAt: 1,
            updatedAt: 2,
            lastOpenedAt: 3,
            archived: false
        ))

        var callbackTitles: [String] = []
        let mock = ACPMockClient()
        let session = ACPSession(
            id: "s",
            agentId: "claude",
            worktreeId: "wt",
            title: "Generated title",
            titleSource: .generated
        )
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            onSessionTitleUpdated: { callbackTitles.append($0) }
        )
        runner.start()
        defer { runner.stop() }

        mock.emit(.init(
            sessionId: "s",
            update: .sessionInfoUpdate(.init(title: .null, updatedAt: nil))
        ))

        try await waitUntil {
            session.title == "New session"
                && session.titleSource == .placeholder
                && callbackTitles == ["New session"]
        }

        await runner.flushPersistence()
        let row = try #require(try store.loadSession(id: "s"))
        #expect(row.title == "New session")
        #expect(row.titleSource == .placeholder)
    }

    @Test("a held load replay applies only at the end event of its own load")
    func heldLoadReplayAppliesAtItsEndEvent() async throws {
        let (runner, session, mock) = try makeRunnerWithSession()
        var ends = 0
        runner.onLoadReplayEnd = { ends += 1 }
        runner.holdLoadReplay(untilEndOf: "load-2")
        runner.start()
        defer { runner.stop() }

        mock.emit(.init(sessionId: "s", update: .agentMessageChunk(.text("replayed"))))
        mock.emit(.init(sessionId: "s", update: .loadReplayEnd(id: "load-1")))
        mock.emit(.init(sessionId: "s", update: .loadReplayEnd(id: nil)))
        try await waitUntil { runner.heldLoadReplayCountForTesting == 3 }
        #expect(session.transcript.messages.isEmpty)
        #expect(!runner.loadReplayEndReceived)

        mock.emit(.init(sessionId: "s", update: .loadReplayEnd(id: "load-2")))
        try await waitUntil { runner.loadReplayEndReceived }
        #expect(session.transcript.messages.count == 1)

        // A second end event, and the response-time fallbacks, change nothing.
        mock.emit(.init(sessionId: "s", update: .loadReplayEnd(id: "load-2")))
        try await waitUntil { runner.observedUpdateCountForTesting == 5 }
        runner.releaseHeldLoadReplay()
        runner.discardHeldLoadReplay()
        #expect(session.transcript.messages.count == 1)
        #expect(runner.observedUpdateCountForTesting == 5)
        #expect(ends == 1)
    }

    @Test("a held load replay without an end event applies at the response, or is dropped when the load fails",
          arguments: [true, false])
    func heldLoadReplayWithoutEndEvent(loadSucceeds: Bool) async throws {
        let (runner, session, mock) = try makeRunnerWithSession()
        let acknowledgement = DurableAcknowledgementRecorder()
        runner.holdLoadReplay(untilEndOf: "load-1")
        runner.start()
        defer { runner.stop() }
        mock.emit(.init(
            sessionId: "s", update: .agentMessageChunk(.text("replayed")),
            durableConsumptionAcknowledgement: { acknowledgement.record() }))
        try await waitUntil { runner.heldLoadReplayCountForTesting == 1 }

        if loadSucceeds {
            runner.releaseHeldLoadReplay()
        } else {
            runner.discardHeldLoadReplay()
        }

        #expect(session.transcript.messages.count == (loadSucceeds ? 1 : 0))
        // Applied or dropped, the replay is consumed: a broker does not resend it.
        await runner.flushPersistence()
        #expect(acknowledgement.recordedCount == 1)
        // Dropped updates still count, so later ones keep the yielded watermark.
        mock.emit(.init(sessionId: "s", update: .sessionInfoUpdate(.init(title: "Live"))))
        try await waitUntil { runner.observedUpdateCountForTesting == 2 }
        #expect(runner.heldLoadReplayCountForTesting == 0)
    }

    @Test("session_info_update applies during load replay suppression")
    func sessionInfoUpdateAppliesDuringLoadReplaySuppression() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-title-replay-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(
            id: "s",
            agentId: "claude",
            title: "Old generated",
            titleSource: .generated,
            currentModel: nil,
            currentMode: nil,
            autoRun: false,
            createdAt: 1,
            updatedAt: 2,
            lastOpenedAt: 3,
            archived: false
        ))

        var callbackTitles: [String] = []
        let mock = ACPMockClient()
        let session = ACPSession(
            id: "s",
            agentId: "claude",
            worktreeId: "wt",
            title: "Old generated",
            titleSource: .generated
        )
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            suppressingLoadReplay: true,
            onSessionTitleUpdated: { callbackTitles.append($0) }
        )
        runner.start()
        defer { runner.stop() }

        mock.emit(.init(
            sessionId: "s",
            update: .sessionInfoUpdate(.init(title: "Replayed Adapter Title", updatedAt: nil))
        ))
        mock.emit(.init(sessionId: "s", update: .agentMessageChunk(.text("replayed"))))

        try await waitUntil {
            session.title == "Replayed Adapter Title"
                && session.titleSource == .provider
                && callbackTitles == ["Replayed Adapter Title"]
        }

        let row = try #require(try store.loadSession(id: "s"))
        #expect(row.title == "Replayed Adapter Title")
        #expect(row.titleSource == .provider)
        #expect(session.transcript.messages.isEmpty)
    }

    @Test("local title updates the tab and stored history, then a provider title wins")
    func localTitleThenProviderTitle() async throws {
        var titles: [String] = []
        let titleStarted = AsyncGate()
        let releaseTitle = AsyncGate()
        let tabWorktreeID = "title-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: tabWorktreeID)) }
        let tabs = TabsManager()
        _ = tabs.append(acpSession: .init(sessionId: "s", title: "New session"), to: tabWorktreeID)
        let (runner, mock, store) = try makeLocalTitleRunner(
            generate: { _ in
                await titleStarted.open()
                await releaseTitle.wait()
                return "Fix sign-in persistence"
            },
            onTitle: {
                titles.append($0)
                _ = tabs.renameACPSessionTabs(worktreeId: tabWorktreeID, sessionId: "s", title: $0)
            }
        )
        runner.start()
        defer { runner.stop() }

        let submitted = await withCheckedContinuation { continuation in
            runner.send(text: "Please fix sign-in persistence", attachments: []) {
                continuation.resume(returning: $0)
            }
        }
        #expect(submitted)
        await titleStarted.wait()
        #expect(runner.session.transcript.streamingState == .idle)
        #expect(!runner.hasRetainedCleanupPromptWork)
        #expect(!runner.isIdleForProjectRebinding)
        var observedBusy: Bool?
        let subscription = runner.session.nextPromptActivity
            .prepend(())
            .receive(on: DispatchQueue.main)
            .sink { observedBusy = !runner.isIdleForProjectRebinding }
        defer { subscription.cancel() }
        #expect(await awaitCondition(within: .seconds(1)) { observedBusy == true })
        await releaseTitle.open()
        try await waitUntil { runner.session.titleSource == .local }
        #expect(await awaitCondition { observedBusy == false })
        #expect(titles == ["Please fix sign-in persistence", "Fix sign-in persistence"])
        let localRow = try #require(try store.loadSession(id: "s"))
        #expect(tabs.tabs(forWorktree: tabWorktreeID).first?.title == "Fix sign-in persistence")
        #expect(localRow.title == "Fix sign-in persistence")
        #expect(localRow.titleSource == .local)
        let localHistory = ACPSessionManager(
            worktreeId: "wt", worktreePath: "/tmp/wt", store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: ACPMockClient()) }
        )
        #expect(localHistory.recent.first?.title == "Fix sign-in persistence")
        #expect(localHistory.placeholderSession(id: "s")?.titleSource == .local)

        mock.emit(.init(sessionId: "s", update: .sessionInfoUpdate(.init(
            title: "Provider session title", updatedAt: nil
        ))))
        try await waitUntil { titles.last == "Provider session title" }
        let providerRow = try #require(try store.loadSession(id: "s"))
        #expect(providerRow.titleSource == .provider)
        let restored = ACPSessionManager(
            worktreeId: "wt", worktreePath: "/tmp/wt", store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: ACPMockClient()) }
        )
        let reopened = try #require(restored.placeholderSession(id: "s"))
        #expect(reopened.title == "Provider session title")
        #expect(reopened.titleSource == .provider)
        #expect(tabs.tabs(forWorktree: tabWorktreeID).first?.title == "Provider session title")
        let reopenedTabs = TabsManager()
        reopenedTabs.loadAll(worktreeIds: [tabWorktreeID])
        #expect(reopenedTabs.tabs(forWorktree: tabWorktreeID).first?.title == "Provider session title")
        #expect(restored.recent.first?.title == "Provider session title")
    }

    @Test("provider title arriving during local generation cannot be replaced")
    func providerTitleInvalidatesPendingLocalTitle() async throws {
        let started = AsyncGate()
        let release = AsyncGate()
        var titles: [String] = []
        let (runner, mock, store) = try makeLocalTitleRunner(
            generate: { _ in
                await started.open()
                await release.wait()
                return "Stale local title"
            },
            onTitle: { titles.append($0) }
        )
        runner.start()
        defer { runner.stop() }
        let submitted = await withCheckedContinuation { continuation in
            runner.send(text: "Please fix the account sync race", attachments: []) {
                continuation.resume(returning: $0)
            }
        }
        #expect(submitted)
        await started.wait()
        mock.emit(.init(sessionId: "s", update: .sessionInfoUpdate(.init(
            title: "Provider account sync", updatedAt: nil
        ))))
        try await waitUntil { titles.last == "Provider account sync" }
        await release.open()
        await runner.flushPersistence()
        let row = try #require(try store.loadSession(id: "s"))
        #expect(row.title == "Provider account sync")
        #expect(row.titleSource == .provider)
        #expect(runner.session.title == "Provider account sync")
    }

    @Test("manual rename during generation persists without a delayed local rename")
    func manualRenameInvalidatesPendingLocalTitle() async throws {
        let started = AsyncGate()
        let release = AsyncGate()
        var titles: [String] = []
        let (runner, _, store) = try makeLocalTitleRunner(
            generate: { _ in
                await started.open()
                await release.wait()
                return "Stale local title"
            },
            onTitle: { titles.append($0) }
        )
        runner.start()
        defer { runner.stop() }
        let submitted = await withCheckedContinuation { continuation in
            runner.send(text: "Please fix the account sync race", attachments: []) {
                continuation.resume(returning: $0)
            }
        }
        try await waitUntil { titles == ["Please fix the account sync race"] }
        #expect(submitted)
        await started.wait()
        #expect(try store.renameSession(id: "s", title: "My account work", titleSource: .manual, updatedAt: 5))
        runner.session.title = "My account work"
        runner.session.titleSource = .manual
        await release.open()
        await runner.flushPersistence()
        let row = try #require(try store.loadSession(id: "s"))
        #expect(row.title == "My account work")
        #expect(row.titleSource == .manual)
        #expect(titles == ["Please fix the account sync race"])
        let restored = ACPSessionManager(
            worktreeId: "wt", worktreePath: "/tmp/wt", store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: ACPMockClient()) }
        )
        #expect(restored.recent.first?.title == "My account work")
        #expect(restored.placeholderSession(id: "s")?.titleSource == .manual)
    }

    @Test("stopping a session cancels pending local title generation")
    func stopCancelsPendingLocalTitle() async throws {
        let started = AsyncGate()
        let cancellations = AsyncCounter()
        let (runner, _, store) = try makeLocalTitleRunner(generate: { _ in
            await started.open()
            do {
                try await Task.sleep(for: .seconds(3))
            } catch {
                _ = await cancellations.next()
            }
            return "Late local title"
        })
        let submitted = await withCheckedContinuation { continuation in
            runner.send(text: "Please fix the account sync race", attachments: []) {
                continuation.resume(returning: $0)
            }
        }
        #expect(submitted)
        await started.wait()
        runner.stop()

        for _ in 0..<50 where await cancellations.current() == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await cancellations.current() == 1)
        await runner.flushPersistence()
        #expect(try store.loadSession(id: "s")?.titleSource == .fallback)
    }

    @Test("unavailable local model retains the immediate fallback")
    func unavailableLocalModelKeepsFallback() async throws {
        let calls = AsyncCounter()
        let started = AsyncGate()
        let (runner, mock, store) = try makeLocalTitleRunner(generate: { _ in
            _ = await calls.next()
            await started.open()
            return nil
        })
        mock.script(method: "session/prompt") { _ in Data(#"{"stopReason":"end_turn"}"#.utf8) }
        let first = await withCheckedContinuation { continuation in
            runner.send(text: "Please fix the account sync race", attachments: []) {
                continuation.resume(returning: $0)
            }
        }
        #expect(first)
        await started.wait()
        await runner.flushPersistence()
        let second = await withCheckedContinuation { continuation in
            runner.send(text: "Please inspect the background task", attachments: []) {
                continuation.resume(returning: $0)
            }
        }
        #expect(second)
        #expect(runner.session.title == "Please fix the account sync race")
        #expect(try store.loadSession(id: "s")?.titleSource == .fallback)
        let generationCount = await calls.current()
        #expect(generationCount == 1)
    }

    @Test("opt-out never sends a request to the local model")
    func localTitleOptOutKeepsFallback() async throws {
        let calls = AsyncCounter()
        let (runner, _, store) = try makeLocalTitleRunner(
            generate: { _ in
                _ = await calls.next()
                return "Model title"
            },
            enabled: { false }
        )
        let submitted = await withCheckedContinuation { continuation in
            runner.send(text: "Please fix the account sync race", attachments: []) {
                continuation.resume(returning: $0)
            }
        }
        #expect(submitted)
        await runner.flushPersistence()
        #expect(runner.session.title == "Please fix the account sync race")
        #expect(try store.loadSession(id: "s")?.titleSource == .fallback)
        let generationCount = await calls.current()
        #expect(generationCount == 0)
    }

    @Test("short greeting waits for the first meaningful request")
    func localTitleUsesFirstMeaningfulRequest() async throws {
        let calls = AsyncCounter()
        let (runner, _, store) = try makeLocalTitleRunner(generate: { _ in
            _ = await calls.next()
            return "Fix login flow"
        })
        let greeting = await withCheckedContinuation { continuation in
            runner.send(text: "Hi", attachments: []) { continuation.resume(returning: $0) }
        }
        #expect(greeting)
        let request = await withCheckedContinuation { continuation in
            runner.send(text: "Please fix the login flow", attachments: []) {
                continuation.resume(returning: $0)
            }
        }
        #expect(request)
        try await waitUntil { runner.session.titleSource == .local }
        #expect(runner.session.title == "Fix login flow")
        #expect(try store.loadSession(id: "s")?.titleSource == .local)
        let generationCount = await calls.current()
        #expect(generationCount == 1)
    }

    @Test("suppressed retry history does not affect live retry status")
    func suppressedRetryHistoryDoesNotAffectLiveStatus() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-retry-replay-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(
            id: "s", agentId: "codex", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 1, updatedAt: 2, lastOpenedAt: 3, archived: false
        ))
        let retry = AnyCodable(["codex": AnyCodable(["error": AnyCodable([
            "willRetry": AnyCodable(true), "message": AnyCodable("Temporary")
        ])])])
        let mock = ACPMockClient()
        let session = ACPSession(id: "s", agentId: "codex", worktreeId: "wt", title: "t")
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            suppressingLoadReplay: true
        )
        runner.start()
        defer { runner.stop() }

        mock.emit(.init(sessionId: "s", update: .sessionInfoUpdate(.init(
            title: "Replayed title", metadata: retry))))
        mock.emit(.init(sessionId: "s", update: .agentMessageChunk(.text("replayed"))))
        try await waitUntil { session.title == "Replayed title" }
        #expect(session.retryStatus == nil)

        runner.finishSuppressingLoadReplay(throughYieldedUpdateCount: mock.yieldedUpdateCount)
        mock.emit(.init(sessionId: "s", update: .sessionInfoUpdate(.init(title: nil, metadata: retry))))
        try await waitUntil { session.retryStatus != nil }
        mock.emit(.init(sessionId: "s", update: .agentMessageChunk(.text("resumed"))))
        try await waitUntil { session.retryStatus == nil }
    }

    @Test("replay completion restores only live steering bindings", arguments: [(true, true), (true, false), (false, true)])
    func replayCompletionRestoresLiveSteeringBinding(steered: Bool, streaming: Bool) async throws {
        let original = ACPSession(id: "s", agentId: "codex", worktreeId: "wt", title: "t")
        func chunk(_ text: String) -> ACPSessionUpdateParams {
            .init(sessionId: "s", update: .agentMessageChunk(.init(messageId: "shared", content: .text(text))))
        }
        original.apply(chunk("before").update)
        if steered { _ = original.beginSteeringOutputBoundary() }
        original.recordUserPrompt(text: "redirect", attachments: [])
        original.apply(.agentMessageChunk(.init(messageId: steered ? "shared" : "new", content: .text("after"))))

        let restored = ACPSession(id: "s", agentId: "codex", worktreeId: "wt", title: "t")
        restored.transcript.messages = try original.transcript.messages.map {
            try ACPMessageCodec.decode(kind: $0.kind, payload: ACPMessageCodec.encode($0))
        }
        restored.transcript.streamingState = streaming ? .streaming : .idle
        restored.allowsStreamingBoundaryCrossing = false
        let (runner, _) = try makeRunner(session: restored)
        defer { runner.stop() }
        runner.suppressLoadReplay(throughYieldedUpdateCount: 1)
        runner.applyIncomingUpdateForTesting(chunk("before"))
        runner.finishSuppressingLoadReplay(throughYieldedUpdateCount: 1)
        runner.applyIncomingUpdateForTesting(chunk(" continued"))

        #expect(restored.transcript.messages.count == 3)
        guard case .agent(_, _, let text) = restored.transcript.messages.last else {
            Issue.record("Missing steering continuation")
            return
        }
        #expect(text.value == (streaming && steered ? "after continued" : "after"))
        guard case .agent(_, _, let predecessor) = restored.transcript.messages.first else {
            Issue.record("Missing predecessor")
            return
        }
        #expect(predecessor.value == "before")
    }

    @Test("delayed load replay finish keeps active prompt boundary crossing")
    func delayedLoadReplayFinishKeepsActivePromptBoundaryCrossing() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-replay-boundary-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(
            id: "s",
            agentId: "claude",
            title: "t",
            currentModel: nil,
            currentMode: nil,
            autoRun: false,
            createdAt: 1,
            updatedAt: 2,
            lastOpenedAt: 3,
            archived: false
        ))

        let mock = ACPMockClient()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            suppressingLoadReplay: true,
            incomingUpdateCoalesceNanos: 100_000_000
        )
        runner.start()
        defer { runner.stop() }

        mock.emit(.init(sessionId: "s", update: .agentMessageChunk(.text("replayed"))))
        try await Task.sleep(nanoseconds: 20_000_000)
        runner.finishSuppressingLoadReplay(throughYieldedUpdateCount: mock.yieldedUpdateCount)

        let promptStarted = AsyncGate()
        let finishPrompt = AsyncGate()
        mock.scriptAsync(method: "session/prompt") { _ in
            await promptStarted.open()
            await finishPrompt.wait()
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }

        let completed = Task {
            await withCheckedContinuation { continuation in
                runner.send(text: "live prompt", attachments: []) { succeeded in
                    continuation.resume(returning: succeeded)
                }
            }
        }
        await promptStarted.wait()
        #expect(session.allowsStreamingBoundaryCrossing)

        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(session.allowsStreamingBoundaryCrossing)
        #expect(session.transcript.messages.contains {
            if case .user = $0 { return true }
            return false
        })

        await finishPrompt.open()
        #expect(await completed.value)
    }

    @Test("tool metadata side effects apply during load replay suppression")
    func toolMetadataSideEffectsApplyDuringLoadReplaySuppression() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-tool-replay-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(
            id: "s",
            agentId: "claude",
            title: "t",
            currentModel: nil,
            currentMode: nil,
            autoRun: false,
            createdAt: 1,
            updatedAt: 2,
            lastOpenedAt: 3,
            archived: false
        ))

        let mock = ACPMockClient()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        session.apply(.toolCall(.init(
            toolCallId: "tc-replay",
            title: "Run command",
            kind: "execute",
            status: "in_progress",
            content: nil,
            locations: nil,
            rawInput: nil,
            rawOutput: nil)))
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            suppressingLoadReplay: true
        )
        runner.start()
        defer { runner.stop() }

        mock.emit(.init(
            sessionId: "s",
            update: .toolCallUpdate(.init(
                toolCallId: "tc-replay",
                metadata: AnyCodable([
                    "terminal_output_delta": AnyCodable([
                        "terminal_id": AnyCodable("term-replay"),
                        "data": AnyCodable("replayed output\n")
                    ])
                ])))))
        mock.emit(.init(sessionId: "s", update: .agentMessageChunk(.text("suppressed replay"))))

        try await waitUntil {
            session.terminalHost.terminal(id: "term-replay")?.snapshot(byteLimit: 1024).text == "replayed output\n"
        }

        #expect(session.transcript.messages.count == 1)
        if case .toolCall(let tc) = session.transcript.messages[0] {
            #expect(tc.terminalIds == ["term-replay"])
        } else {
            Issue.record("expected restored toolCall message")
        }
    }

    @Test("tool image enrichments apply during load replay suppression")
    func toolImageEnrichmentsApplyDuringLoadReplaySuppression() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-tool-image-replay-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(
            id: "s",
            agentId: "codex",
            title: "t",
            currentModel: nil,
            currentMode: nil,
            autoRun: false,
            createdAt: 1,
            updatedAt: 2,
            lastOpenedAt: 3,
            archived: false
        ))

        let mock = ACPMockClient()
        let session = ACPSession(id: "s", agentId: "codex", worktreeId: "wt", title: "t")
        session.apply(.toolCall(.init(
            toolCallId: "tc-image-replay",
            title: "Image generation",
            kind: "other",
            status: "in_progress",
            content: nil,
            locations: nil,
            rawInput: nil,
            rawOutput: nil)))
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            suppressingLoadReplay: true
        )
        runner.start()
        defer { runner.stop() }

        mock.emit(.init(
            sessionId: "s",
            update: .toolCallUpdate(.init(
                toolCallId: "tc-image-replay",
                status: "completed",
                content: [
                    .content(.image(data: "content-image-data", uri: nil, mimeType: "image/png"))
                ],
                rawOutput: AnyCodable([
                    "data": AnyCodable([
                        AnyCodable([
                            "b64_json": AnyCodable("raw-output-data")
                        ])
                    ])
                ])))))
        mock.emit(.init(sessionId: "s", update: .agentMessageChunk(.text("suppressed replay"))))

        try await waitUntil {
            guard case .toolCall(let tc) = session.transcript.messages.first else { return false }
            return tc.status == "completed"
                && tc.assets.contains(.image(data: "content-image-data", mimeType: "image/png"))
                && tc.assets.contains(.image(data: "raw-output-data", mimeType: "image/png"))
        }

        #expect(session.transcript.messages.count == 1)
        if case .toolCall(let tc) = session.transcript.messages[0] {
            #expect(tc.content == "")
            #expect(tc.rawOutput?.contains(#""b64_json":"raw-output-data""#) == true)
            #expect(tc.assets == [
                ACPMessage.ToolCallAsset.image(data: "content-image-data", mimeType: "image/png"),
                ACPMessage.ToolCallAsset.image(data: "raw-output-data", mimeType: "image/png")
            ])
        } else {
            Issue.record("expected restored toolCall message")
        }
    }

    @Test("initial tool image enrichments apply in memory during load replay suppression")
    func initialToolImageEnrichmentsApplyDuringLoadReplaySuppression() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-tool-initial-image-replay-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(
            id: "s",
            agentId: "codex",
            title: "t",
            currentModel: nil,
            currentMode: nil,
            autoRun: false,
            createdAt: 1,
            updatedAt: 2,
            lastOpenedAt: 3,
            archived: false
        ))

        let mock = ACPMockClient()
        let session = ACPSession(id: "s", agentId: "codex", worktreeId: "wt", title: "t")
        session.apply(.toolCall(.init(
            toolCallId: "tc-initial-image-replay",
            title: "Image generation",
            kind: "other",
            status: "in_progress",
            content: nil,
            locations: nil,
            rawInput: nil,
            rawOutput: nil)))
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            suppressingLoadReplay: true
        )
        runner.applyIncomingUpdateForTesting(.init(
            sessionId: "s",
            update: .toolCall(.init(
                toolCallId: "tc-initial-image-replay",
                title: "Image generation",
                kind: "other",
                status: "completed",
                content: [
                    .content(.image(data: "content-image-data", uri: nil, mimeType: "image/png"))
                ],
                locations: nil,
                rawInput: nil,
                rawOutput: AnyCodable([
                    "data": AnyCodable([
                        AnyCodable([
                            "b64_json": AnyCodable("raw-output-data")
                        ])
                    ])
                ])))))
        runner.applyIncomingUpdateForTesting(.init(sessionId: "s", update: .agentMessageChunk(.text("suppressed replay"))))

        #expect(session.transcript.messages.count == 1)
        if case .toolCall(let tc) = session.transcript.messages[0] {
            #expect(tc.content == "")
            #expect(tc.rawOutput?.contains(#""b64_json":"raw-output-data""#) == true)
            #expect(tc.assets == [
                ACPMessage.ToolCallAsset.image(data: "content-image-data", mimeType: "image/png"),
                ACPMessage.ToolCallAsset.image(data: "raw-output-data", mimeType: "image/png")
            ])
        } else {
            Issue.record("expected restored toolCall message")
        }

        #expect(try store.loadMessages(sessionId: "s").isEmpty)
    }

    @Test("streaming chunks are persisted in a batch when streaming ends")
    func streamingChunksPersistAsBatchOnIdle() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        let acknowledgement = DurableAcknowledgementRecorder()
        let mock = StreamingBatchACPClient(chunkAcknowledgementRecorder: acknowledgement)
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            streamingPersistDebounceNanos: 5_000_000_000
        )
        runner.start()
        defer { runner.stop() }

        let completed = Task {
            await withCheckedContinuation { continuation in
                runner.send(text: "start", attachments: []) { succeeded in
                    continuation.resume(returning: succeeded)
                }
            }
        }

        await mock.waitForChunks()
        try await Task.sleep(nanoseconds: 50_000_000)

        let inMemoryAgentMessages = session.transcript.messages.filter {
            if case .agent = $0 { return true }
            return false
        }
        #expect(inMemoryAgentMessages.count == 1)
        let rowsBeforeCompletion = try store.loadMessages(sessionId: "s")
        #expect(!rowsBeforeCompletion.contains { $0.kind == "agent" })
        #expect(acknowledgement.recordedCount == 0)

        await mock.finishPrompt()
        #expect(await completed.value)
        await runner.flushPersistence()

        let rows = try store.loadMessages(sessionId: "s")
        #expect(acknowledgement.recordedCount == 2)
        let agentRow = try #require(rows.first(where: { $0.kind == "agent" }))
        let decoded = try ACPMessageCodec.decode(kind: agentRow.kind, payload: agentRow.payload)
        guard case .agent(_, _, let text) = decoded else {
            Issue.record("expected persisted agent message")
            return
        }
        #expect(text.value == "hello world")
    }

    // MARK: - Failure incidents

    /// Seeds only the session, so every stored row is one the update wrote.
    private func makeIncidentRunner(seed: [ACPMessage] = [], replaying: Bool) throws -> (ACPSessionRunner, ACPSession, ACPSessionStore) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "codex", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let session = ACPSession(id: "s", agentId: "codex", worktreeId: "wt", title: "t")
        session.sessionFailure = .init()
        session.agentFileChangeReport = .init()
        session.transcript.messages = seed
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: ACPMockClient()),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            suppressingLoadReplay: replaying
        )
        return (runner, session, store)
    }

    private func user(_ text: String) -> ACPMessage { .user(id: UUID(), text: text, attachments: []) }
    private func agent(_ text: String) -> ACPMessage { .agent(id: UUID(), StreamingText(text)) }

    private func applyInfo(_ info: ACPSessionInfoUpdate, to runner: ACPSessionRunner) {
        runner.applyIncomingUpdateForTesting(.init(sessionId: "s", update: .sessionInfoUpdate(info)))
    }

    @Test func replayInsertsUnknownIncidentAtCursor() async throws {
        let (runner, session, store) = try makeIncidentRunner(
            seed: [user("q1"), agent("a1"), user("q2"), agent("a2")], replaying: true)

        runner.applyIncomingUpdateForTesting(.init(sessionId: "s", update: .userMessageChunk(.text("q1"))))
        runner.applyIncomingUpdateForTesting(.init(sessionId: "s", update: .agentMessageChunk(.text("a1"))))
        applyInfo(failureInfo(id: "f", revision: 1, title: "replayed"), to: runner)
        await runner.flushPersistence()

        #expect(session.transcript.failureIncidentIndex(id: "f") == 2)
        let rows = try store.loadMessages(sessionId: "s").sorted { $0.seq < $1.seq }
        #expect(rows.map(\.seq) == [2, 3, 4])
        #expect(rows.map(\.kind) == ["system", "user", "agent"])
    }

    @Test func replayedKnownIncidentAdvancesCursor() async throws {
        let (runner, session, _) = try makeIncidentRunner(
            seed: [user("q1"), agent("a1"), .failureIncident(id: UUID(), .fixture(id: "known")), user("q2"), agent("a2")],
            replaying: true)

        applyInfo(failureInfo(id: "known", revision: 1, title: "Failed"), to: runner)
        applyInfo(failureInfo(id: "new", revision: 1, title: "second"), to: runner)
        await runner.flushPersistence()

        #expect(session.transcript.failureIncidentIndex(id: "known") == 2)
        #expect(session.transcript.failureIncidentIndex(id: "new") == 3)
    }

    @Test func replayedLowerRevisionKeepsRow() async throws {
        let stored = ACPMessage.failureIncident(id: UUID(), try .fixture(id: "f", revision: 2, title: "stored", endedTurn: true))
        let (runner, session, store) = try makeIncidentRunner(seed: [stored], replaying: true)

        // Confirmed by this runner's own write: a rewrite would trip the trigger.
        runner.persistIndices([0])
        await runner.flushPersistence()
        try store.db.exec(Self.rejectIncidentWrites)
        let acknowledgement = DurableAcknowledgementRecorder()

        runner.applyIncomingUpdateForTesting(.init(
            sessionId: "s",
            update: .sessionInfoUpdate(failureInfo(id: "f", revision: 1, title: "older")),
            durableConsumptionAcknowledgement: { acknowledgement.record() }
        ))
        await runner.flushPersistence()

        #expect(session.transcript.messages == [stored])
        #expect(acknowledgement.recordedCount == 1)
    }

    private static let rejectIncidentWrites = """
    CREATE TRIGGER reject_incident BEFORE INSERT ON messages WHEN NEW.kind = 'system'
    BEGIN SELECT RAISE(ABORT, 'incident write failed'); END;
    """

    private static let rejectReportWrites = """
    CREATE TRIGGER reject_report BEFORE INSERT ON messages WHEN instr(CAST(NEW.payload AS TEXT), 'fileChangeReport') > 0
    BEGIN SELECT RAISE(ABORT, 'report write failed'); END;
    """

    private func reportRow(_ reportFields: String? = nil) throws -> ACPMessage {
        .user(id: UUID(), text: "hello", attachments: [try FileChangeReportRowCase.reference(reportFields)])
    }

    private func reportReference(in session: ACPSession, requestId: String = "alas-turn:a") -> ACPMessage.Attachment? {
        guard let index = session.transcript.fileChangeReportIndex(requestId: requestId),
              case .user(_, _, _, let attachments, _, _) = session.transcript.messages[index]
        else { return nil }
        return attachments.first { $0.fileChangeReportRequestId == requestId }
    }

    private func storedReportReference(in store: ACPSessionStore, requestId: String = "alas-turn:a") throws -> ACPMessage.Attachment? {
        try store.loadMessages(sessionId: "s").lazy.compactMap { row -> ACPMessage.Attachment? in
            guard case .user(_, _, _, let attachments, _, _) = try ACPMessageCodec.decode(kind: row.kind, payload: row.payload)
            else { return nil }
            return attachments.first { $0.fileChangeReportRequestId == requestId }
        }.first
    }

    private func sentReportRequestIds(_ mock: ACPMockClient) -> [String] {
        sentPrompts(mock).compactMap { ($0.params as? ACPSessionPromptParams)?.meta?.agentFileChangeReportRequest?.requestId }
    }

    enum DurableInfoPayload: CaseIterable { case failureRecord, report }

    private func durableInfoRunner(_ payload: DurableInfoPayload, replaying: Bool) throws -> (ACPSessionRunner, ACPSession, ACPSessionStore) {
        try makeIncidentRunner(seed: payload == .report ? [reportRow()] : [], replaying: replaying)
    }

    @Test("a redelivered update acknowledges only once its row is stored, and keeps what came first",
          arguments: DurableInfoPayload.allCases, [true, false])
    func redeliveredInfoRewritesAnUnstoredRow(payload: DurableInfoPayload, writeRecovers: Bool) async throws {
        let (runner, session, store) = try durableInfoRunner(payload, replaying: false)
        let (rejectWrites, trigger) = payload == .report
            ? (Self.rejectReportWrites, "reject_report") : (Self.rejectIncidentWrites, "reject_incident")
        let (first, redelivery) = payload == .report
            ? (fileChangeReportInfo(#","status":"reported","paths":["/first"]"#), fileChangeReportInfo(#","status":"reported","paths":["/second"]"#))
            : (failureInfo(id: "f", revision: 1, title: "first"), failureInfo(id: "f", revision: 1, title: "first"))
        try store.db.exec(rejectWrites)
        applyInfo(first, to: runner)
        await runner.flushPersistence()
        if writeRecovers { try store.db.exec("DROP TRIGGER \(trigger)") }

        let acknowledgement = DurableAcknowledgementRecorder()
        let redeliver = {
            runner.applyIncomingUpdateForTesting(.init(
                sessionId: "s",
                update: .sessionInfoUpdate(redelivery),
                durableConsumptionAcknowledgement: { acknowledgement.record() }
            ))
        }
        redeliver()
        await runner.flushPersistence()

        #expect(acknowledgement.recordedCount == (writeRecovers ? 1 : 0))
        #expect(try store.loadMessages(sessionId: "s").count == (writeRecovers ? 1 : 0))
        if payload == .report {
            #expect(reportReference(in: session)?.fileChangeReport?.paths == ["/first"])
            #expect(try storedReportReference(in: store)?.fileChangeReport?.paths == (writeRecovers ? ["/first"] : nil))
        }
        guard writeRecovers else { return }

        // Confirmed now, so another redelivery has nothing to rewrite.
        try store.db.exec(rejectWrites)
        redeliver()
        await runner.flushPersistence()
        #expect(acknowledgement.recordedCount == 2)
    }

    @Test("a report's update keeps its title and incident, and its ack waits for every row it names")
    func reportSharesItsUpdateWithATitleAndAnIncident() async throws {
        let (runner, session, store) = try makeIncidentRunner(seed: [reportRow()], replaying: false)
        try store.db.exec(Self.rejectReportWrites)
        applyInfo(fileChangeReportInfo(), to: runner)
        await runner.flushPersistence()

        // The incident is new, so its row alone would look like the whole write.
        let acknowledgement = DurableAcknowledgementRecorder()
        let combined = fileChangeReportInfo(
            title: "New title",
            alongside: #","sessionFailure":{"version":1,"id":"f","revision":1,"severity":"error","title":"Boom"}"#)
        let deliver = {
            runner.applyIncomingUpdateForTesting(.init(
                sessionId: "s",
                update: .sessionInfoUpdate(combined),
                durableConsumptionAcknowledgement: { acknowledgement.record() }
            ))
        }
        deliver()
        await runner.flushPersistence()
        #expect(session.title == "New title")
        #expect(session.transcript.failureIncidentIndex(id: "f") != nil)
        #expect(acknowledgement.recordedCount == 0)

        try store.db.exec("DROP TRIGGER reject_report")
        deliver()
        await runner.flushPersistence()
        #expect(acknowledgement.recordedCount == 1)
        #expect(try store.loadMessages(sessionId: "s").map(\.kind).sorted() == ["system", "user"])
        #expect(try storedReportReference(in: store)?.fileChangeReport != nil)
    }

    private struct GatedPromptFixture {
        let runner: ACPSessionRunner
        let mock: ACPMockClient
        let session: ACPSession
        let store: ACPSessionStore
        let entered: AsyncGate
        let respond: AsyncGate
    }

    /// A started, negotiated runner whose `session/prompt` opens `entered`, then answers `response` once `respond` opens.
    private func makeGatedPromptRunner(
        response: ACPResponse = ACPResponse(body: ACPSessionRunnerTests.succeededPrompt),
        onTurnCompleted: ((ACPTurnCompletion) -> Void)? = nil,
        requestsPredictedPrompt: Bool = false
    ) async throws -> GatedPromptFixture {
        let (runner, mock, session, store) = try await makeFailureRunner(
            onTurnCompleted: onTurnCompleted, requestsPredictedPrompt: requestsPredictedPrompt)
        runner.start()
        session.agentFileChangeReport = .init()
        let entered = AsyncGate()
        let respond = AsyncGate()
        mock.scriptResponse(method: "session/prompt") { _ in
            await entered.open()
            await respond.wait()
            return response
        }
        return .init(runner: runner, mock: mock, session: session, store: store, entered: entered, respond: respond)
    }

    @Test("a user turn asks its agent for a prediction only when asked to and supported, and keeps only its own answer",
          .timeLimit(.minutes(1)), arguments: [(true, true), (false, true), (true, false)])
    func userTurnAsksForItsPrediction(requested: Bool, supported: Bool) async throws {
        let fixture = try await makeGatedPromptRunner(requestsPredictedPrompt: requested)
        defer { fixture.runner.stop() }
        fixture.session.supportsPredictedPrompt = supported
        let item = UUID()
        fixture.session.enqueue(id: item, blocks: [.text("Fix the build")])
        fixture.session.normalQueuedTurnIDs.insert(item)
        fixture.runner.flushQueueIfIdle()
        await fixture.entered.wait()
        let promptID = fixture.session.nextPromptID - 1
        let requestID = sentPrompts(fixture.mock).last.flatMap {
            ($0.params as? ACPSessionPromptParams)?.meta?.promptSuggestions?.id
        }
        #expect((requestID != nil) == (requested && supported))

        func answer(_ id: String, _ text: String) throws -> ACPSessionUpdateParams {
            let meta = #"{"_meta":{"promptSuggestions":{"suggestions":[{"text":"\#(text)"}],"id":"\#(id)"}}}"#
            return .init(sessionId: "s", update: .sessionInfoUpdate(
                try JSONDecoder().decode(ACPSessionInfoUpdate.self, from: Data(meta.utf8))))
        }
        fixture.mock.emit(try answer("earlier-prompt", "Stale."))
        if let requestID { fixture.mock.emit(try answer(requestID, "Run the tests.")) }
        await fixture.respond.open()

        #expect(await fixture.session.agentPrediction.answer(for: promptID) == (requestID != nil ? "Run the tests." : nil))
    }

    private func emitReport(_ info: ACPSessionInfoUpdate, requestId: String, on fixture: GatedPromptFixture) async throws {
        fixture.mock.emit(.init(sessionId: "s", update: .sessionInfoUpdate(info)))
        try await waitUntil { self.reportReference(in: fixture.session, requestId: requestId)?.fileChangeReport != nil }
    }

    enum ReportOutcomeRow: CaseIterable {
        case cancelledUnavailable, endTurnUnavailable, failureRecordUnavailable, endTurnReported, noReport

        var reportFields: String? {
            switch self {
            case .cancelledUnavailable: #","status":"unavailable","reason":"cancelled""#
            case .endTurnUnavailable, .failureRecordUnavailable: #","status":"unavailable","reason":"providerError""#
            case .endTurnReported: FileChangeReportRowCase.reported
            case .noReport: nil
            }
        }

        var turnFailure: String? { self == .failureRecordUnavailable ? "Model overloaded" : nil }

        var result: ACPTurnCompletion.Result {
            switch self {
            case .cancelledUnavailable: .cancelled
            case .failureRecordUnavailable: .failed("Model overloaded")
            case .endTurnUnavailable, .endTurnReported, .noReport: .completed
            }
        }
    }

    /// With no report to land, the order means nothing.
    nonisolated private static let reportLandings: [(reportFirst: Bool, outcome: ReportOutcomeRow)] =
        [true, false].flatMap { reportFirst in
            ReportOutcomeRow.allCases.filter { reportFirst || $0.reportFields != nil }.map { (reportFirst, $0) }
        }

    @Test(.timeLimit(.minutes(1)), arguments: reportLandings)
    func reportNeverChangesTheOutcome(reportFirst: Bool, outcome: ReportOutcomeRow) async throws {
        var completions: [ACPTurnCompletion] = []
        let response: ACPResponse = switch outcome {
        case .failureRecordUnavailable: try Self.failedPromptResponse()
        case .cancelledUnavailable: ACPResponse(body: Data(#"{"stopReason":"cancelled"}"#.utf8))
        case .endTurnUnavailable, .endTurnReported, .noReport: ACPResponse(body: Self.succeededPrompt)
        }
        let fixture = try await makeGatedPromptRunner(response: response, onTurnCompleted: { completions.append($0) })
        defer { fixture.runner.stop() }
        let session = fixture.session
        // A completed turn hands over to the next head, which must go out once.
        let results: [ACPTurnCompletion.Result] = outcome.result == .completed ? [.completed, .completed] : [outcome.result]
        for text in ["first", "second"].prefix(results.count) {
            let item = UUID()
            session.enqueue(id: item, blocks: [.text(text)])
            session.normalQueuedTurnIDs.insert(item)
        }
        fixture.runner.flushQueueIfIdle()
        await fixture.entered.wait()
        let requestId = try #require(sentReportRequestIds(fixture.mock).first)
        let info = outcome.reportFields.map { fileChangeReportInfo($0, requestId: requestId) }

        if reportFirst, let info {
            try await emitReport(info, requestId: requestId, on: fixture)
            #expect(completions.isEmpty)
        }
        await fixture.respond.open()
        try await waitUntil { !completions.isEmpty }
        if !reportFirst, let info {
            try await emitReport(info, requestId: requestId, on: fixture)
        }
        try await waitUntil { completions.count == results.count }
        try await settleToIdle(fixture.runner, session)

        #expect(completions.map(\.result) == results)
        #expect(session.turnFailure == outcome.turnFailure)
        #expect(session.lastError == nil)
        #expect(sentPrompts(fixture.mock).count == results.count)
        #expect(session.queue.isEmpty)
        var report: ACPAgentFileChangeReport?
        if let info {
            guard case .report(let landed) = ACPAgentFileChangeReportSignal.from(metadata: info.metadata) else {
                Issue.record("expected a readable report")
                return
            }
            report = landed
        }
        let expected = ACPMessage.Attachment.fileChangeReportReference(requestId: requestId, report: report)
        #expect(reportReference(in: session, requestId: requestId) == expected)
        #expect(try storedReportReference(in: fixture.store, requestId: requestId) == expected)
    }

    @Test func childAddressedReportNeverReachesARootRow() async throws {
        let (runner, session, _) = try makeIncidentRunner(seed: [reportRow()], replaying: false)
        session.registerSubagent(.init(subagentSessionId: "child"))
        let acknowledgement = DurableAcknowledgementRecorder()
        runner.applyIncomingUpdateForTesting(.init(
            sessionId: "child",
            update: .sessionInfoUpdate(fileChangeReportInfo()),
            durableConsumptionAcknowledgement: { acknowledgement.record() }
        ))
        await runner.flushPersistence()
        #expect(reportReference(in: session)?.fileChangeReport == nil)
        #expect(acknowledgement.recordedCount == 1)
    }

    /// Suppression drops the echo. One that arrives past it, with a message id, rewrites the row to adopt that id.
    @Test(arguments: [true, false], [nil, "replayed"] as [String?])
    func replayEchoKeepsTheReference(suppressed: Bool, messageId: String?) async throws {
        let reference = try FileChangeReportRowCase.reference(FileChangeReportRowCase.reported)
        let (runner, session, _) = try makeIncidentRunner(
            seed: [.user(id: UUID(), text: "hello", attachments: [reference])], replaying: suppressed)
        runner.applyIncomingUpdateForTesting(.init(
            sessionId: "s", update: .userMessageChunk(.init(messageId: messageId, content: .text("hello")))))
        await runner.flushPersistence()
        #expect(session.transcript.messages.count == 1)
        #expect(reportReference(in: session) == reference)
    }

    @Test(.timeLimit(.minutes(1)))
    func supersededPromptsReportLandsOnItsOwnRow() async throws {
        let fixture = try await makeGatedPromptRunner()
        defer { fixture.runner.stop() }
        fixture.runner.send(text: "first", attachments: []) { _ in }
        await fixture.entered.wait()
        fixture.runner.steer(blocks: [.text("instead")])
        await fixture.respond.open()
        try await waitUntil { self.sentPrompts(fixture.mock).count == 2 }
        try await settleToIdle(fixture.runner, fixture.session)
        let ids = sentReportRequestIds(fixture.mock)
        try #require(ids.count == 2)

        try await emitReport(fileChangeReportInfo(requestId: ids[0]), requestId: ids[0], on: fixture)
        #expect(reportReference(in: fixture.session, requestId: ids[1])?.fileChangeReport == nil)
    }

    @Test("an update that writes nothing acknowledges behind the queued writes", .timeLimit(.minutes(1)), arguments: [
        ACPSessionUpdate.sessionInfoUpdate(.init(title: "New title", metadata: nil)),
        .usageUpdate(.init(used: 1, size: 10, cost: nil)),
        .sessionInfoUpdate(fileChangeReportInfo(version: 2)),
        .sessionInfoUpdate(fileChangeReportInfo(requestId: "alas-turn:stale")),
    ])
    func emptyWriteAcknowledgesBehindQueuedWrites(update: ACPSessionUpdate) async throws {
        let (runner, session, _) = try makeIncidentRunner(replaying: false)
        let saving = AsyncGate()
        let release = AsyncGate()
        var paused = false
        runner.beforePersistenceForTesting = {
            guard !paused else { return }
            paused = true
            await saving.open()
            await release.wait()
        }
        applyInfo(failureInfo(id: "f", revision: 1, title: "first"), to: runner)
        await saving.wait()

        let acknowledgement = DurableAcknowledgementRecorder()
        runner.applyIncomingUpdateForTesting(.init(
            sessionId: "s", update: update, durableConsumptionAcknowledgement: { acknowledgement.record() }))
        #expect(session.transcript.failureIncidentIndex(id: "f") != nil)
        #expect(acknowledgement.recordedCount == 0)

        await release.open()
        await runner.flushPersistence()
        #expect(acknowledgement.recordedCount == 1)
    }

    @Test("an unrelated empty acknowledgement neither passes nor consumes a lifecycle batch's failure")
    func emptyWriteLeavesBatchFailureForItsBoundary() async throws {
        let notice = ACPMessage.failureIncident(id: UUID(), try .fixture(id: "f"))
        let (runner, _, store) = try makeIncidentRunner(seed: [notice], replaying: false)
        try store.db.exec(Self.rejectIncidentWrites)
        runner.persistIndices([0], participatesInLifecycleBatch: true)
        let acknowledgement = DurableAcknowledgementRecorder()
        runner.applyIncomingUpdateForTesting(.init(
            sessionId: "s",
            update: .sessionInfoUpdate(.init(title: "New title", metadata: nil)),
            durableConsumptionAcknowledgement: { acknowledgement.record() }
        ))
        await runner.flushPersistence()
        #expect(acknowledgement.recordedCount == 0)

        try store.db.exec("DROP TRIGGER reject_incident")
        var boundary: Bool?
        runner.persistIndices([0], participatesInLifecycleBatch: true, completion: { boundary = $0 })
        await runner.flushPersistence()
        #expect(boundary == false)
    }

    // MARK: - Failure records on the prompt response

    private func makeFailureRunner(
        isConnectionCurrent: @escaping () -> Bool = { true },
        coalesceNanos: UInt64 = 16_000_000,
        onSuccessfulTurn: @escaping @MainActor (NextPromptCompletedTurn) -> Void = { _ in },
        onTurnCompleted: ((ACPTurnCompletion) -> Void)? = nil,
        onAuthRequired: ((ACPSessionRunner, String) async -> Void)? = nil,
        requestsPredictedPrompt: Bool = false
    ) async throws -> (ACPSessionRunner, ACPMockClient, ACPSession, ACPSessionStore) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "codex", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            Data(#"{"protocolVersion":1,"_meta":{"sessionFailure":{"version":1}}}"#.utf8)
        }
        let session = ACPSession(id: "s", agentId: "codex", worktreeId: "wt", title: "t")
        session.agentState = .ready
        session.sessionFailure = .init()
        let connection = ACPConnection(client: mock)
        try await connection.initialize()
        let runner = ACPSessionRunner(
            session: session,
            connection: connection,
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            onAuthRequired: onAuthRequired,
            onSuccessfulTurn: onSuccessfulTurn,
            requestsPredictedPrompt: { requestsPredictedPrompt },
            onTurnCompleted: onTurnCompleted,
            isConnectionCurrent: isConnectionCurrent,
            incomingUpdateCoalesceNanos: coalesceNanos
        )
        return (runner, mock, session, store)
    }

    private static func failedPromptResponse(
        title: String = "Model overloaded", kind: String? = nil, severity: String = "error", category: String = "service",
        stopReason: String = "end_turn", actions: [String] = [], ack: @escaping @Sendable () -> Void = {}
    ) throws -> ACPResponse {
        var record: [String: Any] = [
            "version": 1, "id": "t:error", "revision": 1, "severity": severity, "category": category, "title": title,
            "actions": actions,
        ]
        record["kind"] = kind
        let body = try JSONSerialization.data(withJSONObject: [
            "stopReason": stopReason, "_meta": ["sessionFailure": record],
        ] as [String: Any])
        return ACPResponse(body: body, durableConsumptionAcknowledgement: ack)
    }

    private static func unreadablePromptResponse(ack: @escaping @Sendable () -> Void) -> ACPResponse {
        ACPResponse(body: Data(#"{"stopReason":"end_turn","_meta":{"sessionFailure":"boom"}}"#.utf8),
                    durableConsumptionAcknowledgement: ack)
    }

    /// Sends a direct prompt and returns `onPromptFinished`'s value, every write settled.
    @discardableResult
    private func sendAndSettle(_ runner: ACPSessionRunner) async throws -> Bool? {
        var finished: Bool?
        runner.sendNow(blocks: [.text("hello")], queuedItemId: nil, onPromptFinished: { finished = $0 })
        try await waitUntil { finished != nil }
        await runner.flushPersistence()
        return finished
    }

    private func incidents(in session: ACPSession) -> [ACPFailureIncident] {
        session.transcript.messages.compactMap {
            if case .failureIncident(_, let incident) = $0 { incident } else { nil }
        }
    }

    // MARK: - Retrying a failed prompt

    private static let succeededPrompt = Data(#"{"stopReason":"end_turn"}"#.utf8)

    private func sentPrompts(_ mock: ACPMockClient) -> [ACPRequest] {
        mock.sent.filter { $0.method == "session/prompt" }
    }

    private func scriptRetryableFailure(_ mock: ACPMockClient) {
        mock.scriptResponse(method: "session/prompt") { _ in try Self.failedPromptResponse(actions: ["retry"]) }
    }

    /// Every write settled and the turn's boundary applied, so `promptActive` reads false.
    private func settleToIdle(_ runner: ACPSessionRunner, _ session: ACPSession) async throws {
        try await waitUntil { session.transcript.streamingState == .idle }
        await runner.flushPersistence()
    }

    @Test(.timeLimit(.minutes(1)))
    func retrySendsANewPromptWithANewKey() async throws {
        let (runner, mock, session, _) = try await makeFailureRunner()
        runner.start()
        defer { runner.stop() }
        mock.scriptResponse(method: "session/prompt") { _ in try Self.failedPromptResponse(actions: ["retry"]) }
        let item = UUID()
        session.enqueue(id: item, blocks: [.text("hello")])
        session.normalQueuedTurnIDs.insert(item)
        session.enqueue(blocks: [.text("next")])
        runner.flushQueueIfIdle()
        try await waitUntil { session.retryableFailure != nil }
        try await settleToIdle(runner, session)
        let userRows = session.transcript.messages.filter { if case .user = $0 { true } else { false } }.count

        #expect(runner.retryFailedPrompt(incidentId: "t:error"))
        #expect(!runner.retryFailedPrompt(incidentId: "t:error"), "a click sends once")
        try await waitUntil { self.sentPrompts(mock).count == 2 && session.retryableFailure != nil }
        try await settleToIdle(runner, session)

        mock.scriptResponse(method: "session/prompt") { _ in ACPResponse(body: Self.succeededPrompt) }
        #expect(runner.retryFailedPrompt(incidentId: "t:error"))
        try await waitUntil { self.sentPrompts(mock).count == 3 }
        try await settleToIdle(runner, session)

        let sent = sentPrompts(mock)
        let prompts = sent.compactMap { ($0.params as? ACPSessionPromptParams)?.prompt }
        #expect(prompts.count == 3)
        #expect(prompts.allSatisfy { $0 == prompts.first })
        // A constant retry key would replay the previous retry's failure from the broker.
        let keys = sent.compactMap(\.brokerOperationKey)
        #expect(keys.count == 3)
        #expect(Set(keys).count == 3)
        #expect(session.transcript.messages.filter { if case .user = $0 { true } else { false } }.count == userRows + 2)
        #expect(session.retryableFailure == nil)
        #expect(session.queue.count == 1, "the held successor stays held")
        #expect(session.queue.first?.lastError != nil)
    }

    enum ReportRequestTurn: CaseIterable, Sendable {
        case direct, failureRetry, steerRedirect
        case recoveryContext, notNegotiated

        var requestsAReport: Bool {
            switch self {
            case .direct, .failureRetry, .steerRedirect: true
            case .recoveryContext, .notNegotiated: false
            }
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: ReportRequestTurn.allCases)
    func turnsRequestAReportOnlyWhenTheyShould(turn: ReportRequestTurn) async throws {
        let (runner, mock, session, _) = try await makeFailureRunner()
        runner.start()
        defer { runner.stop() }
        session.agentFileChangeReport = turn == .notNegotiated ? nil : .init()
        let succeed: (ACPRequest) async throws -> ACPResponse = { _ in ACPResponse(body: Self.succeededPrompt) }
        mock.scriptResponse(method: "session/prompt", succeed)
        var sends = 1
        switch turn {
        case .direct, .notNegotiated:
            try await sendAndSettle(runner)
        case .failureRetry:
            scriptRetryableFailure(mock)
            try await sendAndSettle(runner)
            mock.scriptResponse(method: "session/prompt", succeed)
            #expect(runner.retryFailedPrompt(incidentId: "t:error"))
            sends = 2
        case .steerRedirect:
            let release = AsyncGate()
            let entered = AsyncGate()
            mock.scriptResponse(method: "session/prompt") { _ in
                await entered.open()
                await release.wait()
                return ACPResponse(body: Self.succeededPrompt)
            }
            runner.send(text: "first", attachments: []) { _ in }
            await entered.wait()
            runner.steer(blocks: [.text("instead")])
            await release.open()
            sends = 2
        case .recoveryContext:
            #expect(runner.sendRecoveryContext("restore"))
        }
        try await waitUntil { self.sentPrompts(mock).count == sends }
        try await settleToIdle(runner, session)

        let params = sentPrompts(mock).compactMap { $0.params as? ACPSessionPromptParams }
        #expect(params.count == sends)
        let references = session.transcript.messages.flatMap { message -> [String] in
            guard case .user(_, _, _, let attachments, _, _) = message else { return [] }
            return attachments.compactMap(\.fileChangeReportRequestId)
        }
        guard turn.requestsAReport else {
            #expect(params.allSatisfy { $0.meta == nil })
            #expect(references.isEmpty)
            return
        }
        let ids = params.compactMap { $0.meta?.agentFileChangeReportRequest?.requestId }
        #expect(ids == references)
        #expect(ids.count == sends)
        #expect(Set(ids).count == sends)
        #expect(ids.allSatisfy { $0.hasPrefix("alas-turn:") && ACPAgentFileChangeReport.isValidRequestId($0) })
    }

    @Test func retryResendsAnAttachmentAndItsPlacement() async throws {
        let (runner, mock, session, _) = try await makeFailureRunner()
        runner.start()
        defer { runner.stop() }
        scriptRetryableFailure(mock)
        let uri = "file:///tmp/shot.png"
        let image = ACPMessage.Attachment(uri: uri, name: "shot.png", mimeType: "image/png")
        var finished = false
        runner.sendNow(
            blocks: ACPSessionRunner.blocks(text: "look ", attachments: [image]), queuedItemId: nil,
            draft: ACPComposerDraft(segments: [.text("look "), .image(uri: uri, mimeType: "image/png")]),
            onPromptFinished: { _ in finished = true })
        try await waitUntil { finished }
        try await settleToIdle(runner, session)

        mock.scriptResponse(method: "session/prompt") { _ in ACPResponse(body: Self.succeededPrompt) }
        #expect(runner.retryFailedPrompt(incidentId: "t:error"))
        try await waitUntil { self.sentPrompts(mock).count == 2 }
        try await settleToIdle(runner, session)

        let prompts = sentPrompts(mock).compactMap { ($0.params as? ACPSessionPromptParams)?.prompt }
        #expect(prompts.count == 2)
        #expect(prompts.first == prompts.last)
        #expect(prompts.last?.contains(.resourceLink(uri: uri, name: "shot.png")) == true)
        let userAttachments = session.transcript.messages.compactMap { message -> [ACPMessage.Attachment]? in
            if case .user(_, _, _, let attachments, _, _) = message { attachments } else { nil }
        }
        #expect(userAttachments.count == 2)
        #expect(userAttachments.last == [image])
        #expect(userAttachments.last?.first?.textOffset == 5)
    }

    /// The head is `.sending` before anything else says so: `sendNow` runs only
    /// once its queue write lands. A retry there would race it to the agent.
    @Test(.timeLimit(.minutes(1)))
    func retryRefusedWhileAQueuedPromptDispatches() async throws {
        let (runner, mock, session, _) = try await makeFailureRunner()
        runner.start()
        defer { runner.stop() }
        scriptRetryableFailure(mock)
        try await sendAndSettle(runner)
        try await settleToIdle(runner, session)

        mock.scriptResponse(method: "session/prompt") { _ in ACPResponse(body: Self.succeededPrompt) }
        let written = AsyncGate()
        runner.beforePersistenceForTesting = { await written.wait() }
        session.enqueue(blocks: [.text("next")])
        runner.flushQueueIfIdle()
        #expect(session.queue.first?.status == .sending)

        #expect(runner.failureActionContext(incidentId: "t:error").promptActive)
        #expect(!runner.retryFailedPrompt(incidentId: "t:error"))
        await written.open()
        try await waitUntil { session.queue.isEmpty }
        await runner.flushPersistence()
        let prompts = sentPrompts(mock).compactMap { ($0.params as? ACPSessionPromptParams)?.prompt }
        #expect(prompts.count == 2)
        #expect(prompts.last == [.text("next")])
    }

    @Test func retryIsNeverAutomatic() async throws {
        let (runner, mock, session, _) = try await makeFailureRunner()
        runner.start()
        defer { runner.stop() }
        mock.scriptResponse(method: "session/prompt") { _ in try Self.failedPromptResponse(actions: ["retry"]) }
        try await sendAndSettle(runner)
        try await settleToIdle(runner, session)
        runner.flushQueueIfIdle()
        await runner.flushPersistence()
        #expect(runner.failureActionContext(incidentId: "t:error").isRetryTarget)
        #expect(sentPrompts(mock).count == 1)
    }

    @Test func retryRefusedWithoutAdapterAction() async throws {
        let (runner, mock, session, _) = try await makeFailureRunner()
        runner.start()
        defer { runner.stop() }
        mock.scriptResponse(method: "session/prompt") { _ in try Self.failedPromptResponse() }
        try await sendAndSettle(runner)
        try await settleToIdle(runner, session)
        #expect(runner.failureActionContext(incidentId: "t:error").isRetryTarget)
        #expect(!runner.retryFailedPrompt(incidentId: "t:error"))
        await runner.flushPersistence()
        #expect(sentPrompts(mock).count == 1)
    }

    @Test func retryRefusedWhileUncertain() async throws {
        let (runner, mock, session, _) = try await makeFailureRunner()
        runner.start()
        defer { runner.stop() }
        mock.scriptResponse(method: "session/prompt") { _ in try Self.failedPromptResponse(actions: ["retry"]) }
        try await sendAndSettle(runner)
        try await settleToIdle(runner, session)
        session.enqueue(blocks: [.text("maybe delivered")])
        session.queue[0].markDeliveryUncertain()

        #expect(runner.failureActionContext(incidentId: "t:error").hasUncertainDelivery)
        #expect(!runner.retryFailedPrompt(incidentId: "t:error"))
        runner.flushQueueIfIdle()
        await runner.flushPersistence()
        #expect(sentPrompts(mock).count == 1)
        #expect(session.queue.count == 1)
    }

    enum RetryTargetRow: CaseIterable {
        case sessionUpdate, replayed, rehydratedInNewRunner, usageLimit, delegated, superseded, latestDirect, afterNewerSend
    }

    @Test(.timeLimit(.minutes(1)), arguments: RetryTargetRow.allCases)
    func retryTargetLimits(_ row: RetryTargetRow) async throws {
        let (runner, mock, session, store) = try await makeFailureRunner()
        runner.start()
        defer { runner.stop() }
        var reader = runner
        switch row {
        case .sessionUpdate:
            mock.emit(.init(sessionId: "s", update: .sessionInfoUpdate(failureInfo(id: "t:error", revision: 1, title: "Boom"))))
            try await waitUntil { !self.incidents(in: session).isEmpty }
        case .replayed:
            session.applySessionFailureUpdate(failureInfo(id: "t:error", revision: 1, title: "Boom"), replaying: true, promptActive: false)
            #expect(!incidents(in: session).isEmpty)
        case .rehydratedInNewRunner:
            scriptRetryableFailure(mock)
            try await sendAndSettle(runner)
            #expect(session.retryableFailure != nil, "the session object outlives its runner")
            reader = ACPSessionRunner(
                session: session, connection: ACPConnection(client: ACPMockClient()), store: store, sessionId: "s",
                worktreePath: FileManager.default.temporaryDirectory.path)
        case .usageLimit:
            mock.scriptResponse(method: "session/prompt") { _ in
                try Self.failedPromptResponse(kind: ACPSessionFailureRecord.quotaExhaustedKind, actions: ["retry"])
            }
            try await sendAndSettle(runner)
        case .delegated:
            scriptRetryableFailure(mock)
            var finished = false
            runner.sendNow(
                blocks: [.text("hello")], queuedItemId: nil,
                delegatedSource: ACPDelegatedPromptSource(sessionId: "parent", messageId: "m"),
                onPromptFinished: { _ in finished = true })
            try await waitUntil { finished }
        case .superseded:
            let answered = AsyncGate()
            let respond = AsyncGate()
            var calls = 0
            mock.scriptResponse(method: "session/prompt") { _ in
                calls += 1
                guard calls == 1 else { return ACPResponse(body: Self.succeededPrompt) }
                await answered.open()
                await respond.wait()
                return try Self.failedPromptResponse(actions: ["retry"])
            }
            runner.sendNow(blocks: [.text("first")], queuedItemId: nil)
            await answered.wait()
            try await sendAndSettle(runner)
            await respond.open()
            try await waitUntil { !self.incidents(in: session).isEmpty }
            #expect(incidents(in: session).map(\.endedTurn) == [false], "its turn is not the one that just ended")
        case .latestDirect:
            scriptRetryableFailure(mock)
            try await sendAndSettle(runner)
        case .afterNewerSend:
            scriptRetryableFailure(mock)
            try await sendAndSettle(runner)
            mock.scriptResponse(method: "session/prompt") { _ in ACPResponse(body: Self.succeededPrompt) }
            try await sendAndSettle(runner)
        }
        #expect(reader.failureActionContext(incidentId: "t:error").isRetryTarget == (row == .latestDirect))
    }

    /// Standing down kills running children and restores a `.sending` head as
    /// plain pending, which would send a delivered prompt again after the reconnect.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func signInWaitsForRunningWork(background: Bool) async throws {
        var authRequests: [String] = []
        let (runner, mock, session, _) = try await makeFailureRunner(onAuthRequired: { _, reason in
            await MainActor.run { authRequests.append(reason) }
        })
        runner.start()
        defer { runner.stop() }
        let answered = AsyncGate()
        let respond = AsyncGate()
        mock.scriptResponse(method: "session/prompt") { _ in
            await answered.open()
            await respond.wait()
            return ACPResponse(body: Self.succeededPrompt)
        }
        var finished = false
        if background {
            session.settlesAtResult = true
            session.registerSubagent(.init(subagentSessionId: "child"))
            #expect(runner.failureActionContext(incidentId: "t:error").hasBackgroundWork)
        } else {
            runner.sendNow(blocks: [.text("hello")], queuedItemId: nil, onPromptFinished: { _ in finished = true })
            await answered.wait()
        }
        runner.requestSignIn(reason: "Sign in again")
        if case .needsAuth = session.setupState { Issue.record("running work must not stand down") }

        if background {
            session.applySubagentState(.init(subagentSessionId: "child", state: .completed))
        } else {
            await respond.open()
            try await waitUntil { finished }
        }
        try await settleToIdle(runner, session)
        #expect(authRequests.isEmpty)
        runner.requestSignIn(reason: "Sign in again")
        guard case .needsAuth(_, let reason) = session.setupState else {
            Issue.record("an idle session enters the auth flow")
            return
        }
        #expect(reason == "Sign in again")
        #expect(session.agentState == .failed("Sign in again"))
        try await waitUntil { authRequests == ["Sign in again"] }
    }

    @Test func bufferedTextStaysAheadOfResponseIncident() async throws {
        // Only the response's own flush can land these chunks in time.
        let (runner, mock, session, store) = try await makeFailureRunner(coalesceNanos: 30_000_000_000)
        runner.start()
        defer { runner.stop() }
        mock.scriptResponse(method: "session/prompt") { _ in
            mock.emit(.init(sessionId: "s", update: .agentMessageChunk(.text("partial "))))
            mock.emit(.init(sessionId: "s", update: .agentMessageChunk(.text("answer"))))
            return try Self.failedPromptResponse()
        }
        try await sendAndSettle(runner)

        try #require(session.transcript.messages.map(\.kind) == ["user", "agent", "system"])
        guard case .agent(_, _, let text) = session.transcript.messages[1] else {
            Issue.record("expected the agent row")
            return
        }
        #expect(text.value == "partial answer")
        #expect(try store.loadMessages(sessionId: "s").sorted { $0.seq < $1.seq }.map(\.kind) == ["user", "agent", "system"])
    }

    @Test func responseIncidentPersistsBeforeAcknowledging() async throws {
        let (runner, mock, session, store) = try await makeFailureRunner()
        let acknowledgement = DurableAcknowledgementRecorder()
        let release = AsyncGate()
        defer { Task { await release.open() } }
        var paused = false
        runner.beforePersistenceForTesting = {
            guard !paused, !self.incidents(in: session).isEmpty else { return }
            paused = true
            await release.wait()
        }
        mock.scriptResponse(method: "session/prompt") { _ in
            try Self.failedPromptResponse(ack: { acknowledgement.record() })
        }
        runner.sendNow(blocks: [.text("hello")], queuedItemId: nil)
        try await waitUntil { paused }
        #expect(acknowledgement.recordedCount == 0)

        await release.open()
        try await waitUntil { acknowledgement.recordedCount > 0 }
        await runner.flushPersistence()
        #expect(acknowledgement.recordedCount == 1)
        #expect(try store.loadMessages(sessionId: "s").contains { $0.kind == "system" })
    }

    @Test func failedRowWriteNeverAcknowledges() async throws {
        let (runner, mock, session, store) = try await makeFailureRunner()
        try store.db.exec(Self.rejectIncidentWrites)
        let acknowledgement = DurableAcknowledgementRecorder()
        mock.scriptResponse(method: "session/prompt") { _ in
            try Self.failedPromptResponse(ack: { acknowledgement.record() })
        }
        try await sendAndSettle(runner)
        #expect(session.turnFailure == "Model overloaded")
        #expect(acknowledgement.recordedCount == 0)
    }

    @Test func equalRevisionResponseStillAcknowledges() async throws {
        let (runner, mock, session, _) = try await makeFailureRunner()
        let acknowledgement = DurableAcknowledgementRecorder()
        mock.scriptResponse(method: "session/prompt") { _ in
            await MainActor.run {
                runner.applyIncomingUpdateForTesting(.init(
                    sessionId: "s", update: .sessionInfoUpdate(failureInfo(id: "t:error", revision: 1, title: "Model overloaded"))))
            }
            return try Self.failedPromptResponse(ack: { acknowledgement.record() })
        }
        try await sendAndSettle(runner)
        #expect(incidents(in: session).map(\.endedTurn) == [true])
        #expect(acknowledgement.recordedCount == 1)
    }

    @Test func warningResponseCompletesAndAcknowledges() async throws {
        var completions: [ACPTurnCompletion] = []
        let (runner, mock, session, _) = try await makeFailureRunner(onTurnCompleted: { completions.append($0) })
        let acknowledgement = DurableAcknowledgementRecorder()
        mock.scriptResponse(method: "session/prompt") { _ in
            try Self.failedPromptResponse(severity: "warning", ack: { acknowledgement.record() })
        }
        try await sendAndSettle(runner)
        #expect(completions.map(\.result) == [.completed])
        #expect(session.turnFailure == nil)
        #expect(incidents(in: session).map(\.endedTurn) == [false])
        #expect(acknowledgement.recordedCount == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancelledKeepsRecordRowWithoutEffects() async throws {
        var completions: [ACPTurnCompletion] = []
        let (runner, mock, session, _) = try await makeFailureRunner(onTurnCompleted: { completions.append($0) })
        let answered = AsyncGate()
        let respond = AsyncGate()
        mock.scriptResponse(method: "session/prompt") { _ in
            await answered.open()
            await respond.wait()
            return try Self.failedPromptResponse()
        }
        var processed = false
        runner.onPromptResponseProcessedForTesting = { _ in processed = true }
        runner.sendNow(blocks: [.text("hello")], queuedItemId: nil)
        await answered.wait()
        await runner.userCancel()
        await respond.open()
        try await waitUntil { processed }

        #expect(completions.map(\.result) == [.cancelled])
        #expect(session.turnFailure == nil)
        #expect(session.lastError == nil)
        #expect(incidents(in: session).map(\.endedTurn) == [false])
    }

    @Test("a readable record shows its row and keeps an earlier banner; an unreadable one fails with a banner", arguments: [
        (true, String?.none, String?.none, "Model overloaded"),
        (true, "earlier", "earlier", "Model overloaded"),
        (false, nil, "prompt failed: \(ACPSessionFailureSignal.unreadableMessage)", ACPSessionFailureSignal.unreadableMessage),
    ])
    func failedRecordBanner(readable: Bool, earlier: String?, banner: String?, failure: String) async throws {
        var completions: [ACPTurnCompletion] = []
        let (runner, mock, session, _) = try await makeFailureRunner(onTurnCompleted: { completions.append($0) })
        session.lastError = earlier
        let acknowledgement = DurableAcknowledgementRecorder()
        mock.scriptResponse(method: "session/prompt") { _ in
            if readable { return try Self.failedPromptResponse(ack: { acknowledgement.record() }) }
            return Self.unreadablePromptResponse(ack: { acknowledgement.record() })
        }
        let delivered = try await sendAndSettle(runner)
        #expect(delivered == true, "the draft is not reinstated")
        #expect(completions.map(\.result) == [.failed(failure)])
        #expect(session.lastError == banner)
        #expect(session.turnFailure == failure)
        #expect(incidents(in: session).count == (readable ? 1 : 0))
        #expect(acknowledgement.recordedCount == 1)
    }

    @Test func failedTurnKeepsUsageLimit() async throws {
        let (runner, mock, session, _) = try await makeFailureRunner()
        let limit = ACPUsageLimit(detectedAt: Date(), resetSource: .unknown, probeAttempt: 0, resettable: true)
        session.usageLimit = limit
        session.upsertUsageLimitResume(limit: limit, scheduledAt: Date().addingTimeInterval(3600))
        mock.scriptResponse(method: "session/prompt") { _ in try Self.failedPromptResponse() }
        try await sendAndSettle(runner)
        #expect(session.usageLimit == limit)
        #expect(session.usageLimitResumeItem?.lastError == nil)
    }

    @Test("a failed turn delivered the preamble only if model work shows", arguments: [(0, false), (1, true)])
    func failedTurnKeepsPreambleWithoutModelWork(chunks: Int, cleared: Bool) async throws {
        let (runner, mock, session, _) = try await makeFailureRunner()
        runner.start()
        defer { runner.stop() }
        session.pendingMCPPreamble = "<ctx>"
        mock.scriptResponse(method: "session/prompt") { _ in
            for _ in 0..<chunks { mock.emit(.init(sessionId: "s", update: .agentMessageChunk(.text("partial")))) }
            return try Self.failedPromptResponse()
        }
        try await sendAndSettle(runner)
        #expect((session.pendingMCPPreamble == nil) == cleared)
        #expect(session.mcpPreambleSent == cleared)
    }

    @Test func accessRecordStaysOutOfAuthFlow() async throws {
        var authRequests = 0
        let (runner, mock, session, _) = try await makeFailureRunner(onAuthRequired: { _, _ in
            await MainActor.run { authRequests += 1 }
        })
        mock.scriptResponse(method: "session/prompt") { _ in try Self.failedPromptResponse(category: "access") }
        try await sendAndSettle(runner)
        if case .needsAuth = session.setupState { Issue.record("a record must not enter needsAuth") }
        #expect(authRequests == 0)

        mock.scriptResponse(method: "session/prompt") { _ in
            throw JSONRPCError(code: -32000, message: "Internal error: invalid authentication credentials", data: nil)
        }
        let rows = incidents(in: session).count
        try await sendAndSettle(runner)
        guard case .needsAuth = session.setupState else {
            Issue.record("a JSON-RPC auth error still enters needsAuth")
            return
        }
        #expect(incidents(in: session).count == rows)
    }

    @Test func responseRecordHonorsStaleConnection() async throws {
        var current = true
        // The response's own check is the first to see the replaced connection,
        // and nothing suspends between it and the block's return.
        var staleChecks = 0
        var completions: [ACPTurnCompletion] = []
        let (runner, mock, session, store) = try await makeFailureRunner(
            isConnectionCurrent: {
                if !current { staleChecks += 1 }
                return current
            },
            onTurnCompleted: { completions.append($0) })
        let acknowledgement = DurableAcknowledgementRecorder()
        mock.scriptResponse(method: "session/prompt") { _ in
            await MainActor.run { current = false }
            return try Self.failedPromptResponse(ack: { acknowledgement.record() })
        }
        runner.sendNow(blocks: [.text("hello")], queuedItemId: nil)
        try await waitUntil { staleChecks > 0 }
        await runner.flushPersistence()
        #expect(incidents(in: session).isEmpty)
        #expect(!(try store.loadMessages(sessionId: "s").contains { $0.kind == "system" }))
        #expect(acknowledgement.recordedCount == 0)
        #expect(completions.isEmpty)
    }

    @Test("a warning during suppressed replay leaves only its row; a live one during a prompt shows as a retry", .timeLimit(.minutes(1)))
    func replayedWarningRecordSetsNoRetryStatus() async throws {
        let (runner, mock, session, _) = try await makeFailureRunner()
        runner.suppressLoadReplay(throughYieldedUpdateCount: 1)
        runner.start()
        defer { runner.stop() }
        mock.emit(.init(sessionId: "s", update: .sessionInfoUpdate(failureInfo(id: "old", revision: 1, title: "Retrying", severity: "warning"))))
        try await waitUntil { session.transcript.failureIncidentIndex(id: "old") != nil }
        #expect(session.retryStatus == nil)

        runner.finishSuppressingLoadReplay(throughYieldedUpdateCount: mock.yieldedUpdateCount)
        let prompting = AsyncGate()
        let respond = AsyncGate()
        mock.scriptAsync(method: "session/prompt") { _ in
            await prompting.open()
            await respond.wait()
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }
        var finished = false
        runner.sendNow(blocks: [.text("hello")], queuedItemId: nil, onPromptFinished: { _ in finished = true })
        await prompting.wait()
        mock.emit(.init(sessionId: "s", update: .sessionInfoUpdate(failureInfo(id: "new", revision: 1, title: "Retrying", severity: "warning"))))
        try await waitUntil { session.retryStatus?.incidentId == "new" }
        await respond.open()
        try await waitUntil { finished }
    }

    enum TurnFailureSignal: CaseIterable {
        case none, warning, readable, unreadable, usageLimit
    }

    private static func promptResponse(_ signal: TurnFailureSignal) throws -> ACPResponse {
        switch signal {
        case .none: ACPResponse(body: Data(#"{"stopReason":"end_turn"}"#.utf8))
        case .warning: try failedPromptResponse(severity: "warning")
        case .readable: try failedPromptResponse()
        case .unreadable: unreadablePromptResponse(ack: {})
        case .usageLimit: try failedPromptResponse(kind: ACPSessionFailureRecord.quotaExhaustedKind)
        }
    }

    /// The single end-to-end pin for what suggestions, schedules and delegated reports read from a failed turn.
    @Test(arguments: [
        (TurnFailureSignal.readable, ACPTurnCompletion.Result.failed("Model overloaded"), ACPChildOutcomeDisposition.wake),
        (.unreadable, .failed(ACPSessionFailureSignal.unreadableMessage), .wake),
        (.usageLimit, .limited, .notice),
    ])
    func failedTurnIsNeverReportedAsSuccess(
        signal: TurnFailureSignal, expected: ACPTurnCompletion.Result, disposition: ACPChildOutcomeDisposition
    ) async throws {
        var turns: [NextPromptCompletedTurn] = []
        var completions: [ACPTurnCompletion] = []
        let (runner, mock, _, _) = try await makeFailureRunner(
            onSuccessfulTurn: { turns.append($0) }, onTurnCompleted: { completions.append($0) })
        runner.turnPublicationTasksForTesting = [:]
        mock.scriptResponse(method: "session/prompt") { _ in try Self.promptResponse(signal) }

        try await sendAndSettle(runner)
        await runner.waitForTurnPublicationForTesting(promptID: 0)

        #expect(turns.isEmpty)
        let result = try #require(completions.last?.result)
        #expect(result == expected)
        #expect(RunScheduleOutcome(result).isFailure)
        #expect(ACPSessionOrchestrationPolicy.outcomeDisposition(
            result: result, lastParentReportAt: nil, turnStartedAt: 0) == disposition)
    }

    @Test func warningOnlyTurnStillPublishesSuggestion() async throws {
        var turns: [NextPromptCompletedTurn] = []
        let (runner, mock, _, _) = try await makeFailureRunner(onSuccessfulTurn: { turns.append($0) })
        runner.turnPublicationTasksForTesting = [:]
        mock.scriptResponse(method: "session/prompt") { _ in try Self.failedPromptResponse(severity: "warning") }

        try await sendAndSettle(runner)
        await runner.waitForTurnPublicationForTesting(promptID: 0)

        #expect(turns.map(\.promptID) == [0])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        (TurnFailureSignal.none, true),
        (.warning, true),
        (.readable, false),
        (.unreadable, false),
        (.usageLimit, false),
    ])
    func recoveryCompletionReflectsFailure(signal: TurnFailureSignal, delivered expected: Bool) async throws {
        let (runner, mock, _, _) = try await makeFailureRunner()
        mock.scriptResponse(method: "session/prompt") { _ in try Self.promptResponse(signal) }
        var delivered: Bool?

        let accepted = runner.sendRecoveryContext("restore", onCompleted: { delivered = $0 })
        #expect(accepted)
        try await waitUntil { delivered != nil }

        #expect(delivered == expected)
    }

    @Test("a recovery prompt's record acknowledges only after its row is saved", arguments: [true, false])
    func recoveryPromptAcknowledgesAfterPersistingRecord(committed: Bool) async throws {
        let (runner, mock, session, store) = try await makeFailureRunner()
        if !committed { try store.db.exec(Self.rejectIncidentWrites) }
        let acknowledgement = DurableAcknowledgementRecorder()
        mock.scriptResponse(method: "session/prompt") { _ in
            try Self.failedPromptResponse(ack: { acknowledgement.record() })
        }
        var delivered: Bool?
        let accepted = runner.sendRecoveryContext("restore", onCompleted: { delivered = $0 })
        #expect(accepted)
        try await waitUntil { delivered != nil }
        await runner.flushPersistence()
        #expect(incidents(in: session).count == 1)
        #expect(acknowledgement.recordedCount == (committed ? 1 : 0))
        #expect(try store.loadMessages(sessionId: "s").contains { $0.kind == "system" } == committed)
    }

    @Test("a durable info update's ack waits for its row, live and on replay, first delivery or redelivered",
          arguments: DurableInfoPayload.allCases.flatMap { payload in
              [(payload, false, false), (payload, false, true), (payload, true, false), (payload, true, true)]
          })
    func incidentAcknowledgesAfterItsWrite(payload: DurableInfoPayload, replaying: Bool, redelivered: Bool) async throws {
        let (runner, session, store) = try durableInfoRunner(payload, replaying: replaying)
        let info = payload == .report ? fileChangeReportInfo() : failureInfo(id: "f", revision: 1, title: "first")
        let acknowledgement = DurableAcknowledgementRecorder()

        if redelivered {
            applyInfo(info, to: runner)
        }
        runner.applyIncomingUpdateForTesting(.init(
            sessionId: "s",
            update: .sessionInfoUpdate(info),
            durableConsumptionAcknowledgement: { acknowledgement.record() }
        ))

        #expect(!acknowledgement.wasRecorded)
        await runner.flushPersistence()
        #expect(acknowledgement.wasRecorded)
        let rows = try store.loadMessages(sessionId: "s")
        try #require(rows.count == 1)
        switch try ACPMessageCodec.decode(kind: rows[0].kind, payload: rows[0].payload) {
        case .failureIncident(_, let incident) where payload == .failureRecord:
            #expect(incident.record.title == "first")
        case .user(_, _, _, let attachments, _, _) where payload == .report:
            #expect(attachments == reportReference(in: session).map { [$0] })
            #expect(attachments.first?.fileChangeReport != nil)
        default:
            Issue.record("expected the stored row of \(payload)")
        }
    }

    @Test func unreadableFailureStillAppliesTheTitle() async throws {
        let (runner, session, store) = try makeIncidentRunner(replaying: false)

        applyInfo(.init(title: "New title", metadata: AnyCodable(["sessionFailure": AnyCodable("boom")])), to: runner)
        await runner.flushPersistence()

        #expect(session.title == "New title")
        #expect(session.transcript.messages.isEmpty)
        #expect(try store.loadMessages(sessionId: "s").isEmpty)
    }

    @Test("incoming update is acknowledged only after message persistence")
    func incomingUpdateAcknowledgesAfterPersistence() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: ACPMockClient()),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path
        )
        let acknowledgement = DurableAcknowledgementRecorder()

        runner.applyIncomingUpdateForTesting(.init(
            sessionId: "s",
            update: .agentMessageChunk(.text("durable")),
            durableConsumptionAcknowledgement: { acknowledgement.record() }
        ))

        #expect(!acknowledgement.wasRecorded)
        await runner.flushPersistence()
        #expect(acknowledgement.wasRecorded)
        #expect(try store.loadMessages(sessionId: "s").contains { $0.kind == "agent" })
    }

    @Test("config update is acknowledged only after repairing stale stored model")
    func configUpdateAcknowledgesAfterModelPersistence() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "codex", title: "t",
            currentModel: "opus", currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let session = ACPSession(id: "s", agentId: "codex", worktreeId: "wt", title: "t")
        session.currentModel = "sonnet"
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: ACPMockClient()),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path
        )
        let acknowledgement = DurableAcknowledgementRecorder()

        runner.applyIncomingUpdateForTesting(.init(
            sessionId: "s",
            update: .sessionConfigOptionsUpdate([ACPConfigOption(
                id: "model",
                name: "Model",
                category: "model",
                currentValue: "sonnet",
                options: [
                    ACPConfigOptionItem(id: "sonnet", name: "Sonnet"),
                    ACPConfigOptionItem(id: "opus", name: "Opus"),
                ]
            )]),
            durableConsumptionAcknowledgement: { acknowledgement.record() }
        ))

        #expect(!acknowledgement.wasRecorded)
        await runner.flushPersistence()
        #expect(acknowledgement.wasRecorded)
        #expect(try store.loadSession(id: "s")?.currentModel == "sonnet")
    }

    @Test("commands update is acknowledged only after the suggestion catalog persists")
    func commandsUpdateAcknowledgesAfterSuggestionsPersistence() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: ACPMockClient()),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path
        )
        let acknowledgement = DurableAcknowledgementRecorder()
        let suggestions = [
            ACPPromptSuggestion(command: "/review", description: "Review"),
            ACPPromptSuggestion(command: "/$brainstorming", description: "Ideas", hint: "[topic]"),
        ]

        runner.applyIncomingUpdateForTesting(.init(
            sessionId: "s",
            update: .availableCommandsUpdate(suggestions),
            durableConsumptionAcknowledgement: { acknowledgement.record() }
        ))

        // The broker cursor must not advance until the catalog write has
        // landed — otherwise a crash in that window loses the pills on the
        // next hydration.
        #expect(!acknowledgement.wasRecorded)
        await runner.flushPersistence()
        #expect(acknowledgement.wasRecorded)
        #expect(try store.loadSession(id: "s")?.promptSuggestions == suggestions)
    }

    @Test("an empty commands update acknowledges through the persistence barrier without erasing the stored catalog")
    func emptyCommandsUpdateAcknowledgesWithoutErasingCatalog() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let remembered = [ACPPromptSuggestion(command: "/review", description: "Review")]
        try store.setPromptSuggestions(sessionId: "s", suggestions: remembered)
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: ACPMockClient()),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path
        )
        let acknowledgement = DurableAcknowledgementRecorder()

        runner.applyIncomingUpdateForTesting(.init(
            sessionId: "s",
            update: .availableCommandsUpdate([]),
            durableConsumptionAcknowledgement: { acknowledgement.record() }
        ))

        // Deliberately non-persisted, but consumed: an unacknowledged cursor
        // would defer every later durable acknowledgement and replay this
        // empty update on every reconnect.
        #expect(!acknowledgement.wasRecorded)
        await runner.flushPersistence()
        #expect(acknowledgement.wasRecorded)
        // The retracted list never erased the stored catalog.
        #expect(try store.loadSession(id: "s")?.promptSuggestions == remembered)
        #expect(session.promptSuggestions.isEmpty)
    }

    @Test(
        "config update removing the config model is acknowledged only after persisting the fallback model",
        arguments: [false, true]
    )
    func configUpdateRemovingConfigModelAcknowledgesAfterPersistingFallback(hasLegacyModels: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "codex", title: "t",
            currentModel: "sonnet", currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let session = ACPSession(id: "s", agentId: "codex", worktreeId: "wt", title: "t")
        session.currentModel = "sonnet"
        if hasLegacyModels {
            session.availableModels = [ACPModelInfo(id: "sonnet", name: "Sonnet", description: nil)]
        }
        session.availableConfigOptions = [ACPConfigOption(
            id: "model",
            name: "Model",
            category: "model",
            currentValue: "sonnet",
            options: [ACPConfigOptionItem(id: "sonnet", name: "Sonnet")]
        )]
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: ACPMockClient()),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path
        )
        let acknowledgement = DurableAcknowledgementRecorder()

        runner.applyIncomingUpdateForTesting(.init(
            sessionId: "s",
            update: .sessionConfigOptionsUpdate([]),
            durableConsumptionAcknowledgement: { acknowledgement.record() }
        ))

        #expect(!acknowledgement.wasRecorded)
        await runner.flushPersistence()
        #expect(acknowledgement.wasRecorded)
        if hasLegacyModels {
            // The legacy model list survives, so it remains the model source.
            #expect(session.chipState.models?.source == .model)
        }
        let expectedModel: String? = hasLegacyModels ? "sonnet" : nil
        #expect(try store.loadSession(id: "s")?.currentModel == expectedModel)
    }

    @Test("incoming streaming chunks are coalesced before applying")
    func incomingStreamingChunksCoalesceBeforeApplying() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        let mock = StreamingBatchACPClient()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            streamingPersistDebounceNanos: 5_000_000_000,
            incomingUpdateCoalesceNanos: 100_000_000
        )
        runner.start()
        defer { runner.stop() }

        let completed = Task {
            await withCheckedContinuation { continuation in
                runner.send(text: "start", attachments: []) { succeeded in
                    continuation.resume(returning: succeeded)
                }
            }
        }

        await mock.waitForChunks()
        try await Task.sleep(nanoseconds: 20_000_000)
        let agentMessagesBeforeFlush = session.transcript.messages.filter {
            if case .agent = $0 { return true }
            return false
        }
        #expect(agentMessagesBeforeFlush.isEmpty)

        try await waitUntil(timeoutNanoseconds: 500_000_000) {
            guard let message = session.transcript.messages.first(where: {
                if case .agent = $0 { return true }
                return false
            }), case .agent(_, _, let text) = message else {
                return false
            }
            return text.value == "hello world"
        }

        await mock.finishPrompt()
        #expect(await completed.value)
    }

    @Test("file requests flush buffered updates before appending transcript cards")
    func fileRequestsFlushBufferedUpdatesBeforeAppendingTranscriptCards() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        let worktree = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-worktree-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        let file = worktree.appendingPathComponent("edited.txt")
        try "old\n".write(to: file, atomically: true, encoding: .utf8)

        let mock = ACPMockClient()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: worktree.path,
            incomingUpdateCoalesceNanos: 100_000_000
        )
        runner.start()
        defer { runner.stop() }

        mock.emit(.init(sessionId: "s", update: .agentMessageChunk(.text("before edit"))))
        try await Task.sleep(nanoseconds: 20_000_000)
        mock.emitFile(.write(
            id: .number(7),
            params: .init(sessionId: "s", path: file.path, content: "new\n")
        ))

        try await waitUntil {
            mock.fileResponses[.number(7)] != nil
                && session.transcript.messages.count >= 2
        }

        guard case .agent(_, _, let text) = session.transcript.messages[0],
              case .fileEdit = session.transcript.messages[1]
        else {
            Issue.record("expected buffered agent text before file-edit card")
            return
        }
        #expect(text.value == "before edit")
    }

    /// A runner for MCP-over-ACP tests whose server answers every call and
    /// logs what reached it.
    private func makeMCPRunner(
        onUnclaimedCancelRequest: ((JSONRPCID) -> Void)? = nil
    ) async throws -> (ACPSessionRunner, ACPMockClient, ACPSessionStore, MCPRequestLog) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let served = MCPRequestLog()
        let router = ACPMCPMessageRouter()
        await router.register(serverId: "alas-s") { body in
            served.append(body)
            return Data(#"{"jsonrpc":"2.0","id":"x","result":{"content":[],"isError":false}}"#.utf8)
        }
        let mock = ACPMockClient()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        let runner = ACPSessionRunner(session: session, connection: ACPConnection(client: mock), store: store,
                                      sessionId: "s", worktreePath: "/tmp",
                                      onUnclaimedCancelRequest: onUnclaimedCancelRequest,
                                      mcpMessageRouter: router)
        return (runner, mock, store, served)
    }

    private func mcpToolCall(_ requestId: String) -> ACPMCPMessageParams {
        .init(serverId: "alas-s", requestId: requestId, method: "tools/call",
              params: .object(["name": .string("pr_status"), "arguments": .object([:])]), sessionId: "s")
    }

    private func mcpResponse(_ mock: ACPMockClient, _ id: JSONRPCID) throws -> NSDictionary {
        let body = try #require(mock.mcpMessageResponses[id]).get()
        return try #require(JSONSerialization.jsonObject(with: body) as? NSDictionary)
    }

    @Test("mcp/message is answered before the session is set up, and a tool call an earlier run left unanswered is not run again")
    func mcpMessagesAndInterruptedToolCalls() async throws {
        let (runner, mock, store, served) = try await makeMCPRunner()
        // The app quit while this call ran; the broker delivers it again.
        #expect(try store.beginMCPToolCall(sessionId: "s", serverId: "alas-s", requestId: "interrupted"))
        // What the manager starts before `session/new`, which an agent may
        // hold until it has discovered the server's tools.
        runner.startMCPMessageListening()
        defer { runner.stop() }

        mock.emitMCPMessage(.init(id: .number(1), params: mcpToolCall("fresh")))
        mock.emitMCPMessage(.init(id: .number(2), params: mcpToolCall("interrupted")))
        try await waitUntil { mock.mcpMessageResponses[.number(1)] != nil && mock.mcpMessageResponses[.number(2)] != nil }

        #expect(try mcpResponse(mock, .number(1)) == ["result": ["content": [], "isError": false]])
        let interruptedResponse = try mcpResponse(mock, .number(2))
        let interrupted = try #require(interruptedResponse["result"] as? NSDictionary)
        #expect(interrupted["isError"] as? Bool == true)
        #expect(served.count == 1, "the interrupted call must not reach the server again")
        try await waitUntil { (try? store.db.query("SELECT 1 FROM acp_mcp_started_tool_calls").isEmpty) == true }
    }

    @Test("a tool call whose answer the broker did not accept is not run again when delivered again")
    func undeliveredMCPAnswerKeepsTheCallRecorded() async throws {
        let (runner, mock, store, served) = try await makeMCPRunner()
        runner.startMCPMessageListening()
        defer { runner.stop() }

        mock.rejectsMCPResponses = true
        mock.emitMCPMessage(.init(id: .number(1), params: mcpToolCall("c")))
        try await waitUntil { served.count == 1 }
        mock.rejectsMCPResponses = false
        // The broker still holds the request and delivers it again.
        mock.emitMCPMessage(.init(id: .number(1), params: mcpToolCall("c")))
        try await waitUntil { mock.mcpMessageResponses[.number(1)] != nil }

        let response = try mcpResponse(mock, .number(1))
        let result = try #require(response["result"] as? NSDictionary)
        #expect(result["isError"] as? Bool == true)
        #expect(served.count == 1)
        try await waitUntil { (try? store.db.query("SELECT 1 FROM acp_mcp_started_tool_calls").isEmpty) == true }
    }

    @Test("a tool call the agent cancelled during setup, before it was dequeued, never runs")
    func cancelledBeforeDequeueMCPCallNeverRuns() async throws {
        var unclaimed: [JSONRPCID] = []
        let (runner, mock, _, served) = try await makeMCPRunner(onUnclaimedCancelRequest: { unclaimed.append($0) })
        // Only what the manager starts before `session/new`.
        runner.startMCPMessageListening()
        defer { runner.stop() }

        mock.emitCancelRequest(id: .number(5))
        try await waitUntil { unclaimed == [.number(5)] }
        mock.emitMCPMessage(.init(id: .number(5), params: mcpToolCall("c")))
        try await waitUntil { mock.mcpMessageResponses[.number(5)] != nil }

        guard case .failure(let error) = mock.mcpMessageResponses[.number(5)] else {
            Issue.record("a cancelled call must be answered as cancelled")
            return
        }
        #expect(error.code == -32800)
        #expect(served.count == 0)
    }

    @Test("file writes stop when the runner is superseded during lease validation")
    func fileWriteStopsWhenRunnerIsSupersededDuringLeaseValidation() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        let worktree = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-write-race-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        let file = worktree.appendingPathComponent("edited.txt")
        try "old\n".write(to: file, atomically: true, encoding: .utf8)

        let validationStarted = AsyncGate()
        let validationCanFinish = AsyncGate()
        let mock = ACPMockClient()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        var connectionIsCurrent = true
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: worktree.path,
            isConnectionCurrent: { connectionIsCurrent },
            canWrite: { true },
            validateLease: {
                await validationStarted.open()
                await validationCanFinish.wait()
                return true
            }
        )
        runner.start()
        defer { runner.stop() }

        let requestID = JSONRPCID.number(8)
        mock.emitFile(.write(id: requestID, params: .init(
            sessionId: "s", path: file.path, content: "new\n")))
        await validationStarted.wait()

        connectionIsCurrent = false
        runner.stop()
        await validationCanFinish.open()

        try await waitUntil { mock.fileResponses[requestID] != nil }
        guard case .failure(let error) = mock.fileResponses[requestID] else {
            Issue.record("expected a superseded file write to be cancelled")
            return
        }
        #expect(error.code == -32800)
        #expect(try String(contentsOf: file, encoding: .utf8) == "old\n")
        #expect(!session.transcript.messages.contains {
            if case .fileEdit = $0 { return true }
            return false
        })
    }

    @Test("remote file writes are not recorded after the lease is taken over")
    func remoteFileWriteIsNotRecordedAfterLeaseTakeover() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        let worktree = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-remote-write-race-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        let file = worktree.appendingPathComponent("edited.txt")
        try "old\n".write(to: file, atomically: true, encoding: .utf8)

        let remoteWriteStarted = AsyncGate()
        let remoteWriteCanFinish = AsyncGate()
        let mock = ACPMockClient()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        var leaseIsValid = true
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: worktree.path,
            remoteHost: "buildbox",
            canWrite: { true },
            validateLease: { leaseIsValid }
        )
        runner.remoteFileWriteForTesting = { path, content, beforeRemoteWrite in
            try await beforeRemoteWrite()
            await remoteWriteStarted.open()
            await remoteWriteCanFinish.wait()
            return ACPFileWriter.makeResult(oldText: "old\n", newText: content, path: path)
        }
        runner.start()
        defer { runner.stop() }

        let requestID = JSONRPCID.number(9)
        mock.emitFile(.write(id: requestID, params: .init(
            sessionId: "s", path: file.path, content: "new\n")))
        await remoteWriteStarted.wait()

        leaseIsValid = false
        await remoteWriteCanFinish.open()

        try await waitUntil { mock.fileResponses[requestID] != nil }
        guard case .failure(let error) = mock.fileResponses[requestID] else {
            Issue.record("expected the stale remote write to be rejected after lease validation")
            return
        }
        #expect(error.code == -32003)
        #expect(!session.transcript.messages.contains {
            if case .fileEdit = $0 { return true }
            return false
        })
    }

    @Test("remote file writes stop if the lease is lost during preflight")
    func remoteFileWriteStopsIfLeaseIsLostDuringPreflight() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        let worktree = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-remote-preflight-race-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        let file = worktree.appendingPathComponent("edited.txt")
        try "old\n".write(to: file, atomically: true, encoding: .utf8)

        let preflightStarted = AsyncGate()
        let preflightCanContinue = AsyncGate()
        let mock = ACPMockClient()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        var leaseIsValid = true
        var remoteWriteStarted = false
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: worktree.path,
            remoteHost: "buildbox",
            canWrite: { true },
            validateLease: { leaseIsValid }
        )
        runner.remoteFileWriteForTesting = { path, content, beforeRemoteWrite in
            await preflightStarted.open()
            await preflightCanContinue.wait()
            try await beforeRemoteWrite()
            remoteWriteStarted = true
            return ACPFileWriter.makeResult(oldText: "old\n", newText: content, path: path)
        }
        runner.start()
        defer { runner.stop() }

        let requestID = JSONRPCID.number(10)
        mock.emitFile(.write(id: requestID, params: .init(
            sessionId: "s", path: file.path, content: "new\n")))
        await preflightStarted.wait()

        leaseIsValid = false
        await preflightCanContinue.open()

        try await waitUntil { mock.fileResponses[requestID] != nil }
        guard case .failure(let error) = mock.fileResponses[requestID] else {
            Issue.record("expected remote file write to stop when the lease was lost")
            return
        }
        #expect(error.code == -32003)
        #expect(!remoteWriteStarted)
        #expect(!session.transcript.messages.contains {
            if case .fileEdit = $0 { return true }
            return false
        })
    }

    @Test("permission requests flush buffered updates before responding")
    func permissionRequestsFlushBufferedUpdatesBeforeResponding() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        let mock = PermissionOrderingClient()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        session.autoRunEnabled = true
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            incomingUpdateCoalesceNanos: 100_000_000
        )
        runner.start()
        defer { runner.stop() }

        mock.emit(.toolCall(.init(
            toolCallId: "tc-permission",
            title: "Run command",
            kind: "execute",
            status: "in_progress",
            content: nil,
            locations: nil,
            rawInput: nil,
            rawOutput: nil
        )))
        try await Task.sleep(nanoseconds: 20_000_000)
        mock.emitPermission()

        try await waitUntil {
            mock.permissionResponses[.number(11)] != nil
        }
        guard case .toolCall(let toolCall) = session.transcript.messages.first else {
            Issue.record("expected buffered tool call before permission response")
            return
        }
        #expect(toolCall.toolCallId == "tc-permission")
        #expect(mock.permissionResponses[.number(11)]?.outcome == .selected(optionId: "allow"))
    }

    @Test("persists decoded _meta.permission presentation onto the resolved tool call")
    func persistsPermissionPresentationOntoResolvedToolCall() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        let mock = PermissionOrderingClient()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        session.autoRunEnabled = true
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            incomingUpdateCoalesceNanos: 100_000_000
        )
        runner.start()
        defer { runner.stop() }

        mock.emit(.toolCall(.init(
            toolCallId: "tc-permission",
            title: "Run command",
            kind: "execute",
            status: "in_progress",
            content: nil,
            locations: nil,
            rawInput: nil,
            rawOutput: nil
        )))
        try await Task.sleep(nanoseconds: 20_000_000)
        mock.emitPermission(
            metadata: AnyCodable([
                "permission": AnyCodable([
                    "version": AnyCodable(1),
                    "title": AnyCodable("Run command?"),
                    "description": AnyCodable("Reason: needs shell access"),
                    "defaultToNo": AnyCodable(true),
                ] as [String: AnyCodable]),
            ] as [String: AnyCodable]),
            optionMetadata: AnyCodable([
                "permission": AnyCodable([
                    "version": AnyCodable(1),
                    "description": AnyCodable("Run this command one time"),
                ] as [String: AnyCodable]),
            ] as [String: AnyCodable])
        )

        // A default-to-No request waits for the user even under auto-run.
        try await waitUntil { session.transcript.pendingPermission != nil }
        await runner.policy.userDecided(scopeKey: "tool:Run command", optionId: "allow", decision: .allow, persistScope: nil)
        try await waitUntil {
            mock.permissionResponses[.number(11)] != nil
        }
        await runner.flushPersistence()

        let rows = try store.loadMessages(sessionId: "s")
        let row = try #require(rows.first(where: { $0.kind == "tool_call" }))
        let decoded = try ACPMessageCodec.decode(kind: row.kind, payload: row.payload)
        guard case .toolCall(let persisted) = decoded else {
            Issue.record("expected persisted tool call")
            return
        }
        let permission = try #require(persisted.metadata?.value as? [String: AnyCodable])
        let facts = try #require(permission["permission"]?.value as? [String: AnyCodable])
        #expect(facts["title"]?.value as? String == "Run command?")
        #expect(facts["description"]?.value as? String == "Reason: needs shell access")
        #expect(facts["defaultToNo"]?.value as? Bool == true)
        let decision = try #require(facts["decision"]?.value as? [String: AnyCodable])
        #expect(decision["optionId"]?.value as? String == "allow")
        #expect(decision["description"]?.value as? String == "Run this command one time")
    }

    @Test("materializes a tool-call row from the permission request and merges the real tool_call into it, not a duplicate")
    func retainsPermissionFactsUntilToolCallArrives() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        let mock = PermissionOrderingClient()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        session.autoRunEnabled = true
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            incomingUpdateCoalesceNanos: 100_000_000
        )
        runner.start()
        defer { runner.stop() }

        // Handle the permission request BEFORE its tool_call row exists —
        // reproducing the race between ACPStdioClient's separate
        // incomingUpdates/permissionRequests streams. Some adapters never
        // send a separate tool_call at all for this id, only the
        // permission request followed by tool_call_updates, so the row
        // must be materialized here rather than merely stashing the facts.
        mock.emitPermission(
            metadata: AnyCodable([
                "permission": AnyCodable([
                    "version": AnyCodable(1),
                    "title": AnyCodable("Run command?"),
                ] as [String: AnyCodable]),
            ] as [String: AnyCodable])
        )
        try await waitUntil {
            mock.permissionResponses[.number(11)] != nil
        }

        func toolCallRows() -> [ACPMessage.ToolCall] {
            session.transcript.messages.compactMap {
                if case .toolCall(let tc) = $0 { return tc }
                return nil
            }
        }

        // The row already exists immediately after the permission response
        // — not after a subsequent tool_call.
        #expect(toolCallRows().count == 1)
        #expect(toolCallRows().first?.status == "pending")

        // A tool_call "creation" event can still arrive afterward for the
        // same id (redundant, but not disallowed): it must merge into the
        // materialized row, not duplicate it.
        mock.emit(.toolCall(.init(
            toolCallId: "tc-permission",
            title: "Run command",
            kind: "execute",
            status: "in_progress",
            content: nil,
            locations: nil,
            rawInput: nil,
            rawOutput: nil
        )))
        try await waitUntil { toolCallRows().first?.status == "in_progress" }
        #expect(toolCallRows().count == 1)
        // Merging into the materialized row must still apply the same
        // side effects the normal creation path would (executionStartedAt).
        #expect(toolCallRows().first?.executionStartedAt != nil)
        await runner.flushPersistence()

        let rows = try store.loadMessages(sessionId: "s")
        #expect(rows.filter { $0.kind == "tool_call" }.count == 1)
        let row = try #require(rows.first(where: { $0.kind == "tool_call" }))
        let decoded = try ACPMessageCodec.decode(kind: row.kind, payload: row.payload)
        guard case .toolCall(let persisted) = decoded else {
            Issue.record("expected persisted tool call")
            return
        }
        #expect(persisted.status == "in_progress")
        let permission = try #require(persisted.metadata?.value as? [String: AnyCodable])
        let facts = try #require(permission["permission"]?.value as? [String: AnyCodable])
        #expect(facts["title"]?.value as? String == "Run command?")
    }

    @Test("user cancel flushes buffered updates before appending interruption notice")
    func userCancelFlushesBufferedUpdatesBeforeAppendingInterruptionNotice() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        let mock = ACPMockClient()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        session.transcript.streamingState = .streaming
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            incomingUpdateCoalesceNanos: 100_000_000
        )
        runner.start()
        defer { runner.stop() }

        mock.emit(.init(sessionId: "s", update: .agentMessageChunk(.text("before cancel"))))
        try await Task.sleep(nanoseconds: 20_000_000)

        await runner.userCancel()

        try await waitUntil {
            session.transcript.messages.count >= 2
        }
        guard case .agent(_, _, let text) = session.transcript.messages[0],
              case .systemNotice(_, let notice) = session.transcript.messages[1]
        else {
            Issue.record("expected buffered agent text before interruption notice")
            return
        }
        #expect(text.value == "before cancel")
        #expect(notice.contains("Interrupted by user."))
    }

    @Test("send flushes buffered updates before recording the next prompt")
    func sendFlushesBufferedUpdatesBeforeRecordingNextPrompt() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        let mock = ACPMockClient()
        mock.script(method: "session/prompt") { _ in Data(#"{"stopReason":"end_turn"}"#.utf8) }
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            incomingUpdateCoalesceNanos: 100_000_000
        )
        runner.start()
        defer { runner.stop() }

        mock.emit(.init(sessionId: "s", update: .agentMessageChunk(.text("old turn"))))
        try await Task.sleep(nanoseconds: 20_000_000)

        let completed = await withCheckedContinuation { continuation in
            runner.send(text: "next prompt", attachments: []) { succeeded in
                continuation.resume(returning: succeeded)
            }
        }

        #expect(completed)
        try await waitUntil {
            session.transcript.messages.count >= 2
        }
        guard case .agent(_, _, let text) = session.transcript.messages[0],
              case .user(_, _, let prompt, _, _, _) = session.transcript.messages[1]
        else {
            Issue.record("expected buffered agent text before the next user prompt")
            return
        }
        #expect(text.value == "old turn")
        #expect(prompt == "next prompt")
    }

    @Test("user cancel does not cancel queued successor started by pending boundary flush")
    func userCancelDoesNotCancelQueuedSuccessorStartedByPendingBoundaryFlush() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        let mock = ACPMockClient()
        let promptCounter = AsyncCounter()
        let firstChunksEmitted = AsyncGate()
        let finishFirstPrompt = AsyncGate()
        let secondStarted = AsyncGate()
        let finishSecondPrompt = AsyncGate()
        mock.scriptAsync(method: "session/prompt") { _ in
            let promptNumber = await promptCounter.next()
            if promptNumber == 1 {
                mock.emit(.init(sessionId: "s", update: .agentMessageChunk(.text("final"))))
                await firstChunksEmitted.open()
                await finishFirstPrompt.wait()
                return Data(#"{"stopReason":"end_turn"}"#.utf8)
            }
            await secondStarted.open()
            await finishSecondPrompt.wait()
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }

        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            incomingUpdateCoalesceNanos: 500_000_000
        )
        runner.start()
        defer { runner.stop() }

        let firstCompleted = Task {
            await withCheckedContinuation { continuation in
                runner.send(text: "first", attachments: []) { succeeded in
                    continuation.resume(returning: succeeded)
                }
            }
        }
        await firstChunksEmitted.wait()
        runner.send(text: "queued", attachments: [])
        try await waitUntil {
            session.queue.count == 1 && session.queue[0].status == .pending
        }

        await finishFirstPrompt.open()
        #expect(await firstCompleted.value)

        await runner.userCancel()
        await secondStarted.wait()
        #expect(session.queue.count == 1)
        #expect(session.queue.first?.status == .sending)
        #expect(session.queue.first?.blocks == [.text("queued")])

        await finishSecondPrompt.open()
        try await waitUntil {
            session.queue.isEmpty
        }
    }

    @Test("streaming chunks flush periodically before the stream goes quiet")
    func streamingChunksPersistBeforeQuietPeriod() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        let mock = StreamingBatchACPClient()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            streamingPersistDebounceNanos: 100_000_000
        )
        runner.start()
        defer { runner.stop() }

        let completed = Task {
            await withCheckedContinuation { continuation in
                runner.send(text: "start", attachments: []) { succeeded in
                    continuation.resume(returning: succeeded)
                }
            }
        }

        await mock.waitForChunks()
        let emitter = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 40_000_000)
                mock.emitAgentChunk("x")
            }
        }
        defer { emitter.cancel() }

        try await waitUntil(timeoutNanoseconds: 600_000_000) {
            ((try? store.loadMessages(sessionId: "s").contains { $0.kind == "agent" }) ?? false)
        }

        await mock.finishPrompt()
        #expect(await completed.value)
    }

    @Test("stop flushes pending streamed chunks during takeover")
    func stopFlushesPendingStreamingChunksDuringTakeover() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let sid = "s"
        try store.upsertSession(.init(id: sid, agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let now = Int64(Date().timeIntervalSince1970)
        try store.seizeLease(sessionId: sid, instanceId: "ME", pid: Int64(getpid()), now: now)

        let mock = StreamingBatchACPClient()
        let session = ACPSession(id: sid, agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: sid,
            worktreePath: FileManager.default.temporaryDirectory.path,
            streamingPersistDebounceNanos: 5_000_000_000,
            incomingUpdateCoalesceNanos: 500_000_000,
            ownerInstanceId: "ME"
        )
        runner.start()

        let completed = Task {
            await withCheckedContinuation { continuation in
                runner.send(text: "start", attachments: []) { succeeded in
                    continuation.resume(returning: succeeded)
                }
            }
        }

        await mock.waitForChunks()
        try await Task.sleep(nanoseconds: 50_000_000)
        let rowsBeforeTakeover = try store.loadMessages(sessionId: sid)
        #expect(!rowsBeforeTakeover.contains { $0.kind == "agent" })

        try store.seizeLease(sessionId: sid, instanceId: "OTHER", pid: Int64(getpid()), now: now)
        mock.emitUsageUpdate()
        try await Task.sleep(nanoseconds: 50_000_000)
        runner.stop()
        await runner.flushPersistence()
        await mock.finishPrompt()
        _ = await completed.value

        let rows = try store.loadMessages(sessionId: sid)
        let agentRow = try #require(rows.first(where: { $0.kind == "agent" }))
        let decoded = try ACPMessageCodec.decode(kind: agentRow.kind, payload: agentRow.payload)
        guard case .agent(_, _, let text) = decoded else {
            Issue.record("expected persisted agent message")
            return
        }
        #expect(text.value == "hello world")
    }

    @Test("takeover flush preserves completed chunks still awaiting coalesced apply")
    func takeoverFlushPreservesCompletedChunksAwaitingCoalescedApply() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let sid = "s"
        try store.upsertSession(.init(id: sid, agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let now = Int64(Date().timeIntervalSince1970)
        try store.seizeLease(sessionId: sid, instanceId: "ME", pid: Int64(getpid()), now: now)

        let mock = StreamingBatchACPClient()
        let session = ACPSession(id: sid, agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: sid,
            worktreePath: FileManager.default.temporaryDirectory.path,
            streamingPersistDebounceNanos: 5_000_000_000,
            incomingUpdateCoalesceNanos: 60_000_000_000,
            ownerInstanceId: "ME"
        )
        runner.start()

        let completed = Task {
            await withCheckedContinuation { continuation in
                runner.send(text: "start", attachments: []) { succeeded in
                    continuation.resume(returning: succeeded)
                }
            }
        }

        await mock.waitForChunks()
        // The producer's yield is not delivery to the runner. Hold the coalescer
        // until takeover and wait for both chunks to reach its pending buffer.
        try #require(await awaitCondition { runner.pendingIncomingUpdateCountForTesting == 2 })
        let rowsBeforeCompletion = try store.loadMessages(sessionId: sid)
        #expect(!rowsBeforeCompletion.contains { $0.kind == "agent" })

        await mock.finishPrompt()
        #expect(await completed.value)
        try store.seizeLease(sessionId: sid, instanceId: "OTHER", pid: Int64(getpid()), now: now)
        runner.stop()
        await runner.flushPersistence()

        let rows = try store.loadMessages(sessionId: sid)
        let agentRow = try #require(rows.first(where: { $0.kind == "agent" }))
        let decoded = try ACPMessageCodec.decode(kind: agentRow.kind, payload: agentRow.payload)
        guard case .agent(_, _, let text) = decoded else {
            Issue.record("expected persisted agent message")
            return
        }
        #expect(text.value == "hello world")
    }

    @Test("takeover flush preserves active chunks still awaiting coalesced apply")
    func takeoverFlushPreservesActiveChunksAwaitingCoalescedApply() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let sid = "s"
        try store.upsertSession(.init(id: sid, agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let now = Int64(Date().timeIntervalSince1970)
        try store.seizeLease(sessionId: sid, instanceId: "ME", pid: Int64(getpid()), now: now)

        let mock = StreamingBatchACPClient()
        let session = ACPSession(id: sid, agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: sid,
            worktreePath: FileManager.default.temporaryDirectory.path,
            streamingPersistDebounceNanos: 5_000_000_000,
            incomingUpdateCoalesceNanos: 200_000_000,
            ownerInstanceId: "ME"
        )
        runner.start()

        let completed = Task {
            await withCheckedContinuation { continuation in
                runner.send(text: "start", attachments: []) { succeeded in
                    continuation.resume(returning: succeeded)
                }
            }
        }

        await mock.waitForChunks()
        try await Task.sleep(nanoseconds: 50_000_000)
        try store.seizeLease(sessionId: sid, instanceId: "OTHER", pid: Int64(getpid()), now: now)
        try await Task.sleep(nanoseconds: 550_000_000)
        runner.stop()
        await mock.finishPrompt()
        _ = await completed.value
        await runner.flushPersistence()

        let rows = try store.loadMessages(sessionId: sid)
        let agentRow = try #require(rows.first(where: { $0.kind == "agent" }))
        let decoded = try ACPMessageCodec.decode(kind: agentRow.kind, payload: agentRow.payload)
        guard case .agent(_, _, let text) = decoded else {
            Issue.record("expected persisted agent message")
            return
        }
        #expect(text.value.hasPrefix("hello "))
    }

    @Test("takeover stop preserves active chunks after prompt invalidation")
    func takeoverStopPreservesActiveChunksAfterPromptInvalidation() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let sid = "s"
        try store.upsertSession(.init(id: sid, agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let now = Int64(Date().timeIntervalSince1970)
        try store.seizeLease(sessionId: sid, instanceId: "ME", pid: Int64(getpid()), now: now)

        let mock = ACPMockClient()
        let chunkEmitted = AsyncGate()
        let finishPrompt = AsyncGate()
        mock.scriptAsync(method: "session/prompt") { _ in
            mock.emit(.init(sessionId: sid, update: .agentMessageChunk(.text("tail"))))
            await chunkEmitted.open()
            await finishPrompt.wait()
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }

        let session = ACPSession(id: sid, agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: sid,
            worktreePath: FileManager.default.temporaryDirectory.path,
            streamingPersistDebounceNanos: 5_000_000_000,
            incomingUpdateCoalesceNanos: 500_000_000,
            ownerInstanceId: "ME"
        )
        runner.start()

        runner.send(text: "start", attachments: [])
        await chunkEmitted.wait()
        try await Task.sleep(nanoseconds: 20_000_000)
        try store.seizeLease(sessionId: sid, instanceId: "OTHER", pid: Int64(getpid()), now: now)

        runner.invalidateActivePrompt()
        runner.stop()
        await runner.flushPersistence()
        await finishPrompt.open()

        let rows = try store.loadMessages(sessionId: sid)
        let agentRow = try #require(rows.first(where: { $0.kind == "agent" }))
        let decoded = try ACPMessageCodec.decode(kind: agentRow.kind, payload: agentRow.payload)
        guard case .agent(_, _, let text) = decoded else {
            Issue.record("expected persisted agent message")
            return
        }
        #expect(text.value == "tail")
    }

    @Test("takeover snapshot preserves stored full tool content")
    func takeoverSnapshotPreservesStoredFullToolContent() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-takeover-tool-snapshot-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let sid = "s"
        try store.upsertSession(.init(id: sid, agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let now = Int64(Date().timeIntervalSince1970)
        try store.seizeLease(sessionId: sid, instanceId: "ME", pid: Int64(getpid()), now: now)

        let mock = StreamingBatchACPClient()
        let session = ACPSession(id: sid, agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: sid,
            worktreePath: FileManager.default.temporaryDirectory.path,
            streamingPersistDebounceNanos: 5_000_000_000,
            incomingUpdateCoalesceNanos: 500_000_000,
            ownerInstanceId: "ME"
        )

        let fullContent = String(repeating: "full-content-line\n", count: 400)
        let original = ACPMessage.toolCall(.init(
            toolCallId: "tool-1",
            title: "Run",
            kind: "execute",
            status: "completed",
            content: fullContent
        ))
        session.replaceTranscriptMessages([original])
        runner.persistIndices([0])
        session.transcript.setVisibleHead(1)
        guard case .toolCall(let truncated) = session.transcript.messages[0] else {
            Issue.record("expected tool call")
            return
        }
        #expect(truncated.isContentTruncated)
        #expect(truncated.content.count < fullContent.count)

        runner.start()
        let completed = Task {
            await withCheckedContinuation { continuation in
                runner.send(text: "start", attachments: []) { succeeded in
                    continuation.resume(returning: succeeded)
                }
            }
        }

        await mock.waitForChunks()
        mock.emitToolCallUpdate(.init(
            toolCallId: "tool-1",
            metadata: AnyCodable([
                "terminal_output_delta": AnyCodable([
                    "terminal_id": AnyCodable("term-1"),
                    "data": AnyCodable("tail\n")
                ])
            ])
        ))
        try await Task.sleep(nanoseconds: 50_000_000)
        try store.seizeLease(sessionId: sid, instanceId: "OTHER", pid: Int64(getpid()), now: now)
        mock.emitUsageUpdate()
        try await Task.sleep(nanoseconds: 50_000_000)
        runner.stop()
        await runner.flushPersistence()
        await mock.finishPrompt()
        _ = await completed.value

        let rows = try store.loadMessages(sessionId: sid)
        let row = try #require(rows.first(where: { $0.kind == "tool_call" }))
        let decoded = try ACPMessageCodec.decode(kind: row.kind, payload: row.payload)
        guard case .toolCall(let persisted) = decoded else {
            Issue.record("expected persisted tool call")
            return
        }
        #expect(persisted.content == fullContent)
        #expect(persisted.terminalIds == ["term-1"])
    }

    @Test("stop() resolves a parked permission continuation as cancelled")
    func stopResolvesParkedPermission() async throws {
        let (runner, _) = try makeRunner()

        // Park a permission decision: autoRun is off and nothing is logged,
        // so evaluate() binds to the UI and suspends on its continuation.
        let toolCall = ACPPermissionToolCall(
            toolCallId: "call_1", title: nil, kind: nil, status: nil,
            content: nil, locations: nil, rawInput: nil, rawOutput: nil)
        let params = ACPPermissionRequestParams(
            sessionId: "s",
            toolCall: toolCall,
            options: [ACPPermissionOption(optionId: "allow", name: "Allow", kind: "allow_once"),
                      ACPPermissionOption(optionId: "reject", name: "Reject", kind: "reject_once")])
        async let decision = runner.policy.evaluate(
            scopeKey: "scope",
            options: params.options,
            params: params,
            requestID: .number(1))

        // Give evaluate() a beat to register its continuation.
        try? await Task.sleep(for: .milliseconds(100))

        runner.stop()

        let response = await decision
        #expect(response.outcome == .cancelled)
    }

    @Test("cancelling a permission whose tool-call row already exists marks that row canceled")
    func cancelRequestCancelsExistingToolCallRow() async throws {
        let (runner, mock) = try makeRunner()
        runner.start()
        defer { runner.stop() }

        // The row already exists (announced separately) before the
        // permission is even requested — unlike the materialize case.
        mock.emit(.init(sessionId: "s", update: .toolCall(.init(
            toolCallId: "call_1", title: "Run", kind: "execute", status: "in_progress",
            content: nil, locations: nil, rawInput: nil, rawOutput: nil))))

        let toolCall = ACPPermissionToolCall(
            toolCallId: "call_1", title: "Run", kind: nil, status: nil,
            content: nil, locations: nil, rawInput: nil, rawOutput: nil)
        let params = ACPPermissionRequestParams(
            sessionId: "s",
            toolCall: toolCall,
            options: [ACPPermissionOption(optionId: "allow", name: "Allow", kind: "allow_once"),
                      ACPPermissionOption(optionId: "reject", name: "Reject", kind: "reject_once")])
        let requestId = JSONRPCID.number(42)
        mock.emitPermission(id: requestId, params: params)

        try await waitUntil { runner.session.transcript.pendingPermission != nil }

        // $/cancel_request (unlike Stop) never routes through
        // cancelInFlightToolCalls() — the row must still end up canceled.
        mock.emitCancelRequest(id: requestId)
        try await waitUntil { mock.permissionResponses[requestId]?.outcome == .cancelled }

        let toolCalls = runner.session.transcript.messages.compactMap { message -> ACPMessage.ToolCall? in
            if case .toolCall(let tc) = message { return tc }
            return nil
        }
        #expect(toolCalls.count == 1)
        #expect(toolCalls.first?.status == "canceled")
    }

    @Test("a permission cancelled before its tool-call row exists materializes it as canceled, not stuck pending")
    func cancelledPermissionMaterializesCanceledRow() async throws {
        let (runner, mock) = try makeRunner()
        runner.start()
        defer { runner.stop() }

        let toolCall = ACPPermissionToolCall(
            toolCallId: "call_1", title: "Run", kind: "execute", status: nil,
            content: nil, locations: nil, rawInput: nil, rawOutput: nil)
        let params = ACPPermissionRequestParams(
            sessionId: "s",
            toolCall: toolCall,
            options: [ACPPermissionOption(optionId: "allow", name: "Allow", kind: "allow_once"),
                      ACPPermissionOption(optionId: "reject", name: "Reject", kind: "reject_once")],
            metadata: AnyCodable([
                "permission": AnyCodable([
                    "version": AnyCodable(1),
                    "title": AnyCodable("Run command?"),
                ] as [String: AnyCodable]),
            ] as [String: AnyCodable])
        )
        let requestId = JSONRPCID.number(42)
        mock.emitPermission(id: requestId, params: params)

        try await waitUntil { runner.session.transcript.pendingPermission != nil }

        // No tool_call row for "call_1" has arrived yet — cancel now, before
        // any cancelInFlightToolCalls() sweep could have touched it.
        mock.emitCancelRequest(id: requestId)
        try await waitUntil { mock.permissionResponses[requestId]?.outcome == .cancelled }
        #expect(runner.session.transcript.pendingPermission == nil)

        let toolCalls = runner.session.transcript.messages.compactMap { message -> ACPMessage.ToolCall? in
            if case .toolCall(let tc) = message { return tc }
            return nil
        }
        #expect(toolCalls.count == 1)
        #expect(toolCalls.first?.status == "canceled")
    }

    /// A reader whose reads each wait for their own gate, recording paths.
    private final class PlanFileFetches: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []
        private let gates: [AsyncGate]
        private let texts: [String]

        init(gates: [AsyncGate], texts: [String]) {
            self.gates = gates
            self.texts = texts
        }

        var recorded: [String] { lock.withLock { paths } }

        var reader: ACPPlanFileReader {
            ACPPlanFileReader { _, path, _ in
                let index = self.lock.withLock {
                    self.paths.append(path)
                    return self.paths.count - 1
                }
                await self.gates[index].wait()
                return .file(data: Data(self.texts[index].utf8), mtime: Date(timeIntervalSince1970: 0))
            }
        }
    }

    private func fileRead(_ text: String) -> ACPPlanFileReadResult {
        .file(text: text, sha256: ACPPlanReviewPresentation.sha256Hex(text), modified: Date(timeIntervalSince1970: 0))
    }

    @Test("a plan review reads its file only when the payload names its inline plan", arguments: [true, false])
    func planReviewReadsOnlyMatchingFile(matches: Bool) async throws {
        let (runner, mock) = try makeRunner()
        runner.session.planFile = ACPPlanFileCapability()
        let open = AsyncGate()
        await open.open()
        let fetches = PlanFileFetches(gates: [open], texts: ["# Plan\n- a"])
        runner.planFileReader = fetches.reader
        runner.start()
        defer { runner.stop() }

        let params = ACPToolCallPresentationTests.claudeReview(
            sha256: matches ? ACPToolCallPresentationTests.planReviewDigest : ACPToolCallPresentationTests.otherDigest)
        mock.emitPermission(id: .number(1), params: params)
        try await waitUntil { runner.session.transcript.pendingPermission != nil }
        // The hook starts its read before evaluate parks the review.
        await runner.planFileReadTask?.value

        #expect(fetches.recorded == (matches ? [ACPToolCallPresentationTests.planReviewPath] : []))
        #expect(runner.session.planReviewFiles["toolu_1"] == (matches ? fileRead("# Plan\n- a") : nil))
    }

    @Test("a plan file read that finishes after its review was answered records nothing")
    func latePlanFileReadAfterAnswer() async throws {
        let (runner, mock) = try makeRunner()
        runner.session.planFile = ACPPlanFileCapability()
        let gate = AsyncGate()
        runner.planFileReader = PlanFileFetches(gates: [gate], texts: ["# Plan\n- a"]).reader
        runner.start()
        defer { runner.stop() }

        mock.emitPermission(id: .number(1), params: ACPToolCallPresentationTests.claudeReview())
        try await waitUntil { runner.session.transcript.pendingPermission != nil }
        let read = try #require(runner.planFileReadTask)
        #expect(runner.session.planReviewFiles.isEmpty)

        await runner.policy.userDecided(scopeKey: "tool:Ready to code?", optionId: "plan", decision: .deny, persistScope: nil)
        try await waitUntil { mock.permissionResponses[.number(1)] != nil }
        await gate.open()
        await read.value

        #expect(runner.session.planReviewFiles.isEmpty)
    }

    @Test("a stale plan file read never overwrites the read of a review parked after it")
    func stalePlanFileReadOnReparkedReview() async throws {
        let (runner, mock) = try makeRunner()
        runner.session.planFile = ACPPlanFileCapability()
        let stale = AsyncGate()
        let fresh = AsyncGate()
        await fresh.open()
        runner.planFileReader = PlanFileFetches(gates: [stale, fresh], texts: ["old", "new"]).reader
        runner.start()
        defer { runner.stop() }

        // The same request id and tool call parked twice, as after a
        // reconnect: only the generation tells the reads apart.
        mock.emitPermission(id: .number(1), params: ACPToolCallPresentationTests.claudeReview())
        try await waitUntil { runner.session.transcript.pendingPermission != nil }
        let first = try #require(runner.planFileReadTask)
        await runner.policy.userDecided(scopeKey: "tool:Ready to code?", optionId: "plan", decision: .deny, persistScope: nil)
        try await waitUntil { runner.session.transcript.pendingPermission == nil }

        mock.emitPermission(id: .number(1), params: ACPToolCallPresentationTests.claudeReview())
        try await waitUntil { runner.session.planReviewFiles["toolu_1"] != nil }
        await stale.open()
        await first.value

        #expect(runner.session.planReviewFiles["toolu_1"] == fileRead("new"))
    }

    /// Codex sends its final plan snapshot right before the review, on the other stream. Whether that snapshot
    /// repeats the plan or changes it, the review binds to it and parks approvable; one that only repeats the
    /// plan keeps it approvable even when it lands after the review.
    @Test("a plan review sent right after its plan's final snapshot parks approvable", arguments: [
        ("# Plan\n- a", false), ("# Plan\n- b", false), ("# Plan\n- a", true),
    ])
    func planReviewBindsTheFinalSnapshotSentBeforeIt(finalPlan: String, afterRequest: Bool) async throws {
        let (runner, mock) = try makeRunner()
        runner.start()
        defer { runner.stop() }
        func plan(_ planId: String, _ text: String) -> ACPSessionUpdateParams {
            .init(sessionId: "s", update: .planUpdate(.init(planId: planId, content: .markdown(text))))
        }
        mock.emit(plan("item_1", "# Plan\n- a"))
        #expect(await awaitCondition { runner.session.planRevisions["item_1"] == 1 })

        // The final snapshot is off the stream but not applied when the review is dequeued, or follows it.
        let dequeue = AsyncGate()
        var held = false
        runner.beforeDequeueForTesting = {
            held = true
            await dequeue.wait()
        }
        if afterRequest {
            mock.emitPermission(id: .number(1), params: ACPToolCallPresentationTests.codexReview())
            #expect(await awaitCondition { runner.session.transcript.pendingPermission != nil })
            mock.emit(plan("item_1", finalPlan))
            #expect(await awaitCondition { held })
        } else {
            mock.emit(plan("item_1", finalPlan))
            #expect(await awaitCondition { held })
            mock.emitPermission(id: .number(1), params: ACPToolCallPresentationTests.codexReview())
        }
        await dequeue.open()
        // Applied in order, so once this lands the final snapshot has too.
        mock.emit(plan("sentinel", "x"))
        #expect(await awaitCondition {
            runner.session.planRevisions["sentinel"] == 1 && runner.session.transcript.pendingPermission != nil
        })

        #expect(runner.policy.refusesApproval(optionKind: "allow_once", planDigest: nil) == false)
    }

    @Test("patches in updates and permission requests count only when this connection negotiated diffPatch",
          arguments: [false, true])
    func diffPatchGate(negotiated: Bool) async throws {
        let (runner, mock) = try makeRunner()
        runner.session.diffPatch = negotiated ? ACPDiffPatchCapability() : nil
        runner.start()
        defer { runner.stop() }
        let patch = [ACPSessionTests.patchItem(ACPSessionTests.gitPatch())]
        let expected: [ACPToolCallDiff.Failure?] = [negotiated ? nil : .notNegotiated]

        mock.emit(.init(sessionId: "s", update: .toolCall(.init(
            toolCallId: "call_1", title: "Edit", kind: "edit", status: "in_progress"))))
        mock.emit(.init(sessionId: "s", update: .toolCallUpdate(.init(
            toolCallId: "call_1", status: "completed", content: patch))))
        try await waitUntil { runner.session.toolCall(id: "call_1", sessionId: nil)?.diffs.isEmpty == false }
        #expect(runner.session.toolCall(id: "call_1", sessionId: nil)?.diffs.map(\.failure) == expected)

        let requestId = JSONRPCID.number(42)
        mock.emitPermission(id: requestId, params: ACPPermissionRequestParams(
            sessionId: "s",
            toolCall: .init(toolCallId: "call_2", title: "Edit", kind: "edit", content: patch),
            options: [ACPPermissionOption(optionId: "allow", name: "Allow", kind: "allow_once")]))
        try await waitUntil { runner.session.transcript.pendingPermission != nil }
        mock.emitCancelRequest(id: requestId)
        try await waitUntil { mock.permissionResponses[requestId]?.outcome == .cancelled }
        try await waitUntil { runner.session.toolCall(id: "call_2", sessionId: nil) != nil }
        #expect(runner.session.toolCall(id: "call_2", sessionId: nil)?.diffs.map(\.failure) == expected)
    }

    @Test("$/cancel_request for an id that isn't the pending permission is a no-op")
    func cancelRequestIgnoresUnrelatedId() async throws {
        let (runner, mock) = try makeRunner()
        runner.start()
        defer { runner.stop() }

        let toolCall = ACPPermissionToolCall(
            toolCallId: "call_1", title: "Run", kind: nil, status: nil,
            content: nil, locations: nil, rawInput: nil, rawOutput: nil)
        let params = ACPPermissionRequestParams(
            sessionId: "s",
            toolCall: toolCall,
            options: [ACPPermissionOption(optionId: "allow", name: "Allow", kind: "allow_once"),
                      ACPPermissionOption(optionId: "reject", name: "Reject", kind: "reject_once")])
        let requestId = JSONRPCID.number(42)
        mock.emitPermission(id: requestId, params: params)

        try await waitUntil { runner.session.transcript.pendingPermission != nil }

        mock.emitCancelRequest(id: .number(999))

        // Give the (no-op) dispatch a beat, then confirm the permission is
        // still parked, not resolved.
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(mock.permissionResponses[requestId] == nil)
        #expect(runner.session.transcript.pendingPermission != nil)
    }

    @Test("$/cancel_request withdraws a pending optional form")
    func cancelRequestWithdrawsForm() async throws {
        let (runner, mock, coordinator) = try makeRunnerWithQuestions()
        defer {
            coordinator.stop()
            runner.stop()
        }
        mock.emitElicitation(id: .number(50), params: try codexAsyncForm())
        try await waitUntil { !runner.session.transcript.pendingUserInputs.isEmpty }

        mock.emitCancelRequest(id: .number(50))

        try await waitUntil { mock.elicitationResponses[.number(50)] != nil }
        guard case .failure(let error) = mock.elicitationResponses[.number(50)] else {
            Issue.record("expected a cancelled-request error")
            return
        }
        #expect(error.code == -32800)
        #expect(runner.session.transcript.pendingUserInputs.isEmpty)
    }

    @Test("a $/cancel_request that lands before dequeue still materializes a canceled row with its facts")
    func earlyCancelStillPersistsPermissionFacts() async throws {
        let (runner, mock) = try makeRunner()
        runner.start()
        defer { runner.stop() }

        let toolCall = ACPPermissionToolCall(
            toolCallId: "call_1", title: "Run", kind: "execute", status: nil,
            content: nil, locations: nil, rawInput: nil, rawOutput: nil)
        let params = ACPPermissionRequestParams(
            sessionId: "s",
            toolCall: toolCall,
            options: [ACPPermissionOption(optionId: "allow", name: "Allow", kind: "allow_once"),
                      ACPPermissionOption(optionId: "reject", name: "Reject", kind: "reject_once")],
            metadata: AnyCodable([
                "permission": AnyCodable([
                    "version": AnyCodable(1),
                    "title": AnyCodable("Run command?"),
                ] as [String: AnyCodable]),
            ] as [String: AnyCodable])
        )
        let requestId = JSONRPCID.number(42)

        // Cancel arrives first — e.g. a buffered broker replay, or both
        // notifications landing in one transport batch ahead of
        // permissionsTask dequeuing the request. The cancel lands in
        // pendingCancelledRequestIDs before permissionsTask ever dequeues
        // the matching request, taking the `continue`-before-evaluate()
        // branch rather than the normal evaluate()-returns-.cancelled path.
        mock.emitCancelRequest(id: requestId)
        try? await Task.sleep(nanoseconds: 20_000_000)
        mock.emitPermission(id: requestId, params: params)

        try await waitUntil { mock.permissionResponses[requestId]?.outcome == .cancelled }
        #expect(runner.session.transcript.pendingPermission == nil)

        let toolCalls = runner.session.transcript.messages.compactMap { message -> ACPMessage.ToolCall? in
            if case .toolCall(let tc) = message { return tc }
            return nil
        }
        #expect(toolCalls.count == 1)
        #expect(toolCalls.first?.status == "canceled")
        let permission = toolCalls.first?.metadata?.value as? [String: AnyCodable]
        let facts = permission?["permission"]?.value as? [String: AnyCodable]
        #expect(facts?["title"]?.value as? String == "Run command?")
    }

    @Test("a materialized in-progress row initializes executionStartedAt, matching the normal creation path")
    func materializedInProgressRowInitializesTiming() async throws {
        let (runner, mock) = try makeRunner()
        runner.session.autoRunEnabled = true
        runner.start()
        defer { runner.stop() }

        // The permission's own snapshot already reports in_progress — the
        // adapter shape materialization exists for, where no separate
        // .toolCall ever announces this id.
        let toolCall = ACPPermissionToolCall(
            toolCallId: "call_1", title: "Run", kind: "execute", status: "in_progress",
            content: nil, locations: nil, rawInput: nil, rawOutput: nil)
        let params = ACPPermissionRequestParams(
            sessionId: "s",
            toolCall: toolCall,
            options: [ACPPermissionOption(optionId: "allow", name: "Allow", kind: "allow_once")])
        let requestId = JSONRPCID.number(9)
        mock.emitPermission(id: requestId, params: params)

        try await waitUntil { mock.permissionResponses[requestId] != nil }

        let toolCalls = runner.session.transcript.messages.compactMap { message -> ACPMessage.ToolCall? in
            if case .toolCall(let tc) = message { return tc }
            return nil
        }
        #expect(toolCalls.count == 1)
        #expect(toolCalls.first?.status == "in_progress")
        #expect(toolCalls.first?.executionStartedAt != nil)
    }

    @Test("materializing a permission's row waits for every already-queued session/update to land first")
    func materializedRowDrainsAnyNumberOfQueuedUpdates() async throws {
        let (runner, mock) = try makeRunner()
        runner.session.autoRunEnabled = true
        runner.start()
        defer { runner.stop() }

        // Emit agent chunks, then immediately (no await/sleep — this is the
        // point) a permission that auto-run resolves with no suspension of
        // its own. Without draining already-queued updates first, the
        // materialized tool_call row could land ahead of them. Emitting more
        // updates than a small fixed-attempt-count heuristic (the previous
        // fix's bounded loop) could reliably drain proves this waits for
        // connection.client.yieldedUpdateCount specifically rather than
        // guessing a scheduler-turn count.
        for i in 0..<8 {
            mock.emit(.init(sessionId: "s", update: .agentMessageChunk(.text("chunk-\(i)"))))
        }
        let toolCall = ACPPermissionToolCall(
            toolCallId: "call_1", title: "Run", kind: "execute", status: nil,
            content: nil, locations: nil, rawInput: nil, rawOutput: nil)
        let params = ACPPermissionRequestParams(
            sessionId: "s",
            toolCall: toolCall,
            options: [ACPPermissionOption(optionId: "allow", name: "Allow", kind: "allow_once")])
        mock.emitPermission(id: .number(9), params: params)

        try await waitUntil { mock.permissionResponses[.number(9)] != nil }
        try await waitUntil {
            runner.session.transcript.messages.contains {
                if case .toolCall = $0 { return true }
                return false
            }
        }

        let kinds = runner.session.transcript.messages.map(\.kind)
        #expect(kinds.first == "agent")
        #expect(kinds.last == "tool_call")
        #expect(kinds.dropLast().allSatisfy { $0 == "agent" })
    }

    @Test("materializing preserves the permission snapshot's own tool-call metadata, not just the synthesized facts")
    func materializedRowPreservesToolCallMetadata() async throws {
        let (runner, mock) = try makeRunner()
        runner.session.autoRunEnabled = true
        runner.start()
        defer { runner.stop() }

        let toolCall = ACPPermissionToolCall(
            toolCallId: "call_1", title: "Run", kind: "execute", status: nil,
            content: nil, locations: nil, rawInput: nil, rawOutput: nil,
            metadata: AnyCodable(["is_mcp_tool_call": AnyCodable(true)] as [String: AnyCodable])
        )
        let params = ACPPermissionRequestParams(
            sessionId: "s",
            toolCall: toolCall,
            options: [ACPPermissionOption(optionId: "allow", name: "Allow", kind: "allow_once")],
            metadata: AnyCodable([
                "permission": AnyCodable([
                    "version": AnyCodable(1),
                    "title": AnyCodable("Run command?"),
                ] as [String: AnyCodable]),
            ] as [String: AnyCodable])
        )
        let requestId = JSONRPCID.number(9)
        mock.emitPermission(id: requestId, params: params)

        try await waitUntil { mock.permissionResponses[requestId] != nil }

        let toolCalls = runner.session.transcript.messages.compactMap { message -> ACPMessage.ToolCall? in
            if case .toolCall(let tc) = message { return tc }
            return nil
        }
        #expect(toolCalls.count == 1)
        let metadata = toolCalls.first?.metadata?.value as? [String: AnyCodable]
        #expect(metadata?["is_mcp_tool_call"]?.value as? Bool == true)
        let permission = metadata?["permission"]?.value as? [String: AnyCodable]
        #expect(permission?["title"]?.value as? String == "Run command?")
    }

    @Test("read-only side sessions refuse direct file writes and terminals")
    func readOnlySessionRefusesDirectSideEffects() async throws {
        let (runner, mock) = try makeRunner()
        runner.session.readOnlyRestricted = true
        runner.start()
        defer { runner.stop() }
        let path = "btw-\(UUID()).txt"

        mock.emitFile(.write(id: .number(1), params: .init(sessionId: "s", path: path, content: "no")))
        mock.emitTerminal(.create(id: .number(2), params: ACPTerminalCreateParams(
            sessionId: "s", command: "/bin/echo", args: ["no"], env: nil, cwd: nil, outputByteLimit: nil)))

        try await waitUntil { mock.fileResponses[.number(1)] != nil && mock.terminalResponses[.number(2)] != nil }
        guard case .failure(let writeError) = mock.fileResponses[.number(1)],
              case .failure(let terminalError) = mock.terminalResponses[.number(2)]
        else {
            Issue.record("expected both side effects to be refused")
            return
        }
        #expect(writeError.code == -32002)
        #expect(terminalError.code == -32002)
        // The agent reads this; it must say to answer instead of retrying.
        #expect(writeError.message == ACPSideQuestion.readOnlyRejection)
        #expect(terminalError.message == ACPSideQuestion.readOnlyRejection)
        let target = URL(fileURLWithPath: FileManager.default.temporaryDirectory.path).appendingPathComponent(path)
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(runner.session.readOnlyBlockedTools.count == 2)
    }

    @Test("inbound $/cancel_request cancels a pending fs/write_text_file instead of writing")
    func cancelRequestCancelsPendingFileWrite() async throws {
        let (runner, mock) = try makeRunner()
        runner.start()
        defer { runner.stop() }

        let requestId = JSONRPCID.number(7)
        mock.emitCancelRequest(id: requestId)
        try? await Task.sleep(nanoseconds: 20_000_000)
        mock.emitFile(.write(id: requestId, params: .init(
            sessionId: "s", path: "cancelled.txt", content: "should not be written")))

        try await waitUntil { mock.fileResponses[requestId] != nil }
        guard case .failure(let error) = mock.fileResponses[requestId] else {
            Issue.record("expected the cancelled write to fail")
            return
        }
        #expect(error.code == -32800)
        let target = URL(fileURLWithPath: FileManager.default.temporaryDirectory.path)
            .appendingPathComponent("cancelled.txt")
        #expect(FileManager.default.fileExists(atPath: target.path) == false)
    }

    @Test("takeover flush excludes chunks received after lease loss")
    func takeoverFlushExcludesChunksReceivedAfterLeaseLoss() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let sid = "s"
        try store.upsertSession(.init(id: sid, agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let now = Int64(Date().timeIntervalSince1970)
        try store.seizeLease(sessionId: sid, instanceId: "ME", pid: Int64(getpid()), now: now)

        let mock = StreamingBatchACPClient()
        let session = ACPSession(id: sid, agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: sid,
            worktreePath: FileManager.default.temporaryDirectory.path,
            streamingPersistDebounceNanos: 5_000_000_000,
            incomingUpdateCoalesceNanos: 500_000_000,
            ownerInstanceId: "ME"
        )
        runner.start()

        let completed = Task {
            await withCheckedContinuation { continuation in
                runner.send(text: "start", attachments: []) { succeeded in
                    continuation.resume(returning: succeeded)
                }
            }
        }

        await mock.waitForChunks()
        try await Task.sleep(nanoseconds: 50_000_000)
        try store.seizeLease(sessionId: sid, instanceId: "OTHER", pid: Int64(getpid()), now: now)
        mock.emitAgentChunk(" after")
        mock.emitUsageUpdate()
        try await Task.sleep(nanoseconds: 50_000_000)
        runner.invalidateActivePrompt()
        runner.stop()
        await mock.finishPrompt()
        _ = await completed.value
        await runner.flushPersistence()

        let rows = try store.loadMessages(sessionId: sid)
        let agentRow = try #require(rows.first(where: { $0.kind == "agent" }))
        let decoded = try ACPMessageCodec.decode(kind: agentRow.kind, payload: agentRow.payload)
        guard case .agent(_, _, let text) = decoded else {
            Issue.record("expected persisted agent message")
            return
        }
        #expect(text.value == "hello world")
    }

    @Test("takeover flush does not overwrite rows changed by new writer")
    func takeoverFlushDoesNotOverwriteRowsChangedByNewWriter() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let sid = "s"
        try store.upsertSession(.init(id: sid, agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let now = Int64(Date().timeIntervalSince1970)
        try store.seizeLease(sessionId: sid, instanceId: "ME", pid: Int64(getpid()), now: now)

        let mock = StreamingBatchACPClient()
        let session = ACPSession(id: sid, agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        var activityFired = 0
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: sid,
            worktreePath: FileManager.default.temporaryDirectory.path,
            onMessageActivity: { activityFired += 1 },
            streamingPersistDebounceNanos: 5_000_000_000,
            ownerInstanceId: "ME"
        )
        runner.start()

        let completed = Task {
            await withCheckedContinuation { continuation in
                runner.send(text: "start", attachments: []) { succeeded in
                    continuation.resume(returning: succeeded)
                }
            }
        }

        await mock.waitForChunks()
        try await Task.sleep(nanoseconds: 50_000_000)
        runner.persistIndices([1])

        mock.emitAgentChunk(" before")
        try await Task.sleep(nanoseconds: 50_000_000)
        try store.seizeLease(sessionId: sid, instanceId: "OTHER", pid: Int64(getpid()), now: now)
        let newWriterPayload = try ACPMessageCodec.encode(.agent(id: UUID(), StreamingText("new writer")))
        try store.updateMessagePayload(id: "msg-\(sid)-1", payload: newWriterPayload)
        mock.emitUsageUpdate()
        try await Task.sleep(nanoseconds: 50_000_000)
        activityFired = 0
        runner.stop()
        await runner.flushPersistence()
        await mock.finishPrompt()
        _ = await completed.value

        let rows = try store.loadMessages(sessionId: sid)
        let agentRow = try #require(rows.first(where: { $0.kind == "agent" }))
        let decoded = try ACPMessageCodec.decode(kind: agentRow.kind, payload: agentRow.payload)
        guard case .agent(_, _, let text) = decoded else {
            Issue.record("expected persisted agent message")
            return
        }
        #expect(text.value == "new writer")
        // The stand-down flush's CAS write is rejected (the base payload it
        // captured no longer matches what "OTHER" wrote), so no message was
        // actually persisted by this runner — onMessageActivity must not
        // fire for a write that never landed.
        #expect(activityFired == 0)
    }

    @Test("takeover flush skips a dirtied row this runner never persisted")
    func takeoverFlushSkipsRowWithoutCachedBase() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let sid = "s"
        try store.upsertSession(.init(id: sid, agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let now = Int64(Date().timeIntervalSince1970)
        try store.seizeLease(sessionId: sid, instanceId: "ME", pid: Int64(getpid()), now: now)

        // A tool row persisted by a *previous* session load: it counts toward
        // persistedMessageCount, but this runner never wrote it, so it has no
        // entry in lastPersistedPayloads.
        let tool = ACPMessage.toolCall(.init(
            toolCallId: "tool-x", title: "Run", kind: "execute",
            status: "in_progress", content: "base"))
        try store.appendMessage(
            sessionId: sid, id: "msg-\(sid)-0", kind: "tool_call",
            seq: 0, payload: try ACPMessageCodec.encode(tool), createdAt: now)

        let mock = StreamingBatchACPClient()
        let session = ACPSession(id: sid, agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        session.replaceTranscriptMessages([tool])
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: sid,
            worktreePath: FileManager.default.temporaryDirectory.path,
            streamingPersistDebounceNanos: 5_000_000_000,
            ownerInstanceId: "ME"
        )
        runner.start()

        let completed = Task {
            await withCheckedContinuation { continuation in
                runner.send(text: "start", attachments: []) { succeeded in
                    continuation.resume(returning: succeeded)
                }
            }
        }

        await mock.waitForChunks()
        // Dirty the pre-existing tool row mid-stream: it enters the persist
        // buffer without a CAS base captured while we held the lease.
        mock.emitToolCallUpdate(.init(
            toolCallId: "tool-x",
            status: "completed",
            content: [.content(.text("mine"))]))
        try await Task.sleep(nanoseconds: 50_000_000)

        // Takeover, then the new owner rewrites that same row.
        try store.seizeLease(sessionId: sid, instanceId: "OTHER", pid: Int64(getpid()), now: now)
        let newOwnerPayload = try ACPMessageCodec.encode(.toolCall(.init(
            toolCallId: "tool-x", title: "Run", kind: "execute",
            status: "completed", content: "new owner")))
        try store.updateMessagePayload(id: "msg-\(sid)-0", payload: newOwnerPayload)
        mock.emitUsageUpdate()
        try await Task.sleep(nanoseconds: 50_000_000)
        runner.stop()
        await runner.flushPersistence()
        await mock.finishPrompt()
        _ = await completed.value

        // Without a base captured under our lease, reading the row now would
        // pick up the new owner's payload and let the CAS clobber it — so the
        // row must be skipped entirely.
        let rows = try store.loadMessages(sessionId: sid)
        let toolRow = try #require(rows.first(where: { $0.id == "msg-\(sid)-0" }))
        guard case .toolCall(let persisted) =
                try ACPMessageCodec.decode(kind: toolRow.kind, payload: toolRow.payload) else {
            Issue.record("expected persisted tool call")
            return
        }
        #expect(persisted.content == "new owner")
    }

    @Test("takeover flush does not capture persisted row base after lease loss")
    func takeoverFlushDoesNotCapturePersistedRowBaseAfterLeaseLoss() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let sid = "s"
        try store.upsertSession(.init(id: sid, agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let now = Int64(Date().timeIntervalSince1970)
        try store.seizeLease(sessionId: sid, instanceId: "ME", pid: Int64(getpid()), now: now)

        let tool = ACPMessage.toolCall(.init(
            toolCallId: "tool-x", title: "Run", kind: "execute",
            status: "in_progress", content: "base"))
        try store.appendMessage(
            sessionId: sid, id: "msg-\(sid)-0", kind: "tool_call",
            seq: 0, payload: try ACPMessageCodec.encode(tool), createdAt: now)

        let mock = StreamingBatchACPClient()
        let session = ACPSession(id: sid, agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        session.replaceTranscriptMessages([tool])
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: sid,
            worktreePath: FileManager.default.temporaryDirectory.path,
            streamingPersistDebounceNanos: 5_000_000_000,
            incomingUpdateCoalesceNanos: 500_000_000,
            ownerInstanceId: "ME"
        )
        runner.start()

        let completed = Task {
            await withCheckedContinuation { continuation in
                runner.send(text: "start", attachments: []) { succeeded in
                    continuation.resume(returning: succeeded)
                }
            }
        }

        await mock.waitForChunks()
        mock.emitToolCallUpdate(.init(
            toolCallId: "tool-x",
            status: "completed",
            content: [.content(.text("mine"))]))
        try await Task.sleep(nanoseconds: 50_000_000)

        try store.seizeLease(sessionId: sid, instanceId: "OTHER", pid: Int64(getpid()), now: now)
        let newOwnerPayload = try ACPMessageCodec.encode(.toolCall(.init(
            toolCallId: "tool-x", title: "Run", kind: "execute",
            status: "completed", content: "new owner")))
        try store.updateMessagePayload(id: "msg-\(sid)-0", payload: newOwnerPayload)

        try await Task.sleep(nanoseconds: 600_000_000)
        runner.stop()
        await mock.finishPrompt()
        _ = await completed.value

        let rows = try store.loadMessages(sessionId: sid)
        let toolRow = try #require(rows.first(where: { $0.id == "msg-\(sid)-0" }))
        guard case .toolCall(let persisted) =
                try ACPMessageCodec.decode(kind: toolRow.kind, payload: toolRow.payload) else {
            Issue.record("expected persisted tool call")
            return
        }
        #expect(persisted.content == "new owner")
    }

    @Test("takeover flush persists an under-lease update to a loaded row the new owner left alone")
    func takeoverFlushPersistsUnderLeaseUpdateToLoadedRow() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let sid = "s"
        try store.upsertSession(.init(id: sid, agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let now = Int64(Date().timeIntervalSince1970)
        try store.seizeLease(sessionId: sid, instanceId: "ME", pid: Int64(getpid()), now: now)

        // A tool row persisted by a previous session load — no cache entry.
        let tool = ACPMessage.toolCall(.init(
            toolCallId: "tool-x", title: "Run", kind: "execute",
            status: "in_progress", content: "base"))
        try store.appendMessage(
            sessionId: sid, id: "msg-\(sid)-0", kind: "tool_call",
            seq: 0, payload: try ACPMessageCodec.encode(tool), createdAt: now)

        let mock = StreamingBatchACPClient()
        let session = ACPSession(id: sid, agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        session.replaceTranscriptMessages([tool])
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: sid,
            worktreePath: FileManager.default.temporaryDirectory.path,
            streamingPersistDebounceNanos: 5_000_000_000,
            incomingUpdateCoalesceNanos: 500_000_000,
            ownerInstanceId: "ME"
        )
        runner.start()

        let completed = Task {
            await withCheckedContinuation { continuation in
                runner.send(text: "start", attachments: []) { succeeded in
                    continuation.resume(returning: succeeded)
                }
            }
        }

        await mock.waitForChunks()
        // Update the loaded row while we still hold the lease. The CAS base is
        // captured when the update is enqueued, against the on-disk "base"
        // payload, before the coalesced apply runs.
        mock.emitToolCallUpdate(.init(
            toolCallId: "tool-x",
            status: "completed",
            content: [.content(.text("mine"))]))
        try await Task.sleep(nanoseconds: 50_000_000)

        // Takeover before the coalesced flush, but the new owner never touches
        // this row.
        try store.seizeLease(sessionId: sid, instanceId: "OTHER", pid: Int64(getpid()), now: now)
        mock.emitUsageUpdate()
        try await Task.sleep(nanoseconds: 50_000_000)
        runner.stop()
        await runner.flushPersistence()
        await mock.finishPrompt()
        _ = await completed.value

        // The row still matches the base we captured under the lease, so the
        // CAS succeeds and our under-lease update is not silently dropped.
        let rows = try store.loadMessages(sessionId: sid)
        let toolRow = try #require(rows.first(where: { $0.id == "msg-\(sid)-0" }))
        guard case .toolCall(let persisted) =
                try ACPMessageCodec.decode(kind: toolRow.kind, payload: toolRow.payload) else {
            Issue.record("expected persisted tool call")
            return
        }
        #expect(persisted.content == "mine")
        #expect(persisted.status == "completed")
    }

    @Test("stop persists buffered streamed chunks while the lease is still held")
    func stopPersistsBufferedStreamingChunksWhileLeaseHeld() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let sid = "s"
        try store.upsertSession(.init(id: sid, agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let now = Int64(Date().timeIntervalSince1970)
        try store.seizeLease(sessionId: sid, instanceId: "ME", pid: Int64(getpid()), now: now)

        let mock = StreamingBatchACPClient()
        let session = ACPSession(id: sid, agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        // A debounce long enough that no periodic flush fires: the only write
        // must come from stop()'s stand-down flush, which — since the lease is
        // still held — persists the live transcript rather than per-chunk
        // snapshots. This is the path the per-chunk-encode removal reworked.
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: sid,
            worktreePath: FileManager.default.temporaryDirectory.path,
            streamingPersistDebounceNanos: 5_000_000_000,
            ownerInstanceId: "ME"
        )
        runner.start()

        let completed = Task {
            await withCheckedContinuation { continuation in
                runner.send(text: "start", attachments: []) { succeeded in
                    continuation.resume(returning: succeeded)
                }
            }
        }

        await mock.waitForChunks()
        // A chunk beyond the mock's initial two — it must be included in the
        // stand-down flush, proving stop() reads the live transcript and does
        // not rely on a snapshot captured per chunk.
        mock.emitAgentChunk(" and more")
        try await Task.sleep(nanoseconds: 50_000_000)

        // Nothing persisted yet: the debounce has not fired.
        let rowsBeforeStop = try store.loadMessages(sessionId: sid)
        #expect(!rowsBeforeStop.contains { $0.kind == "agent" })

        runner.stop()
        await mock.finishPrompt()
        _ = await completed.value
        await runner.flushPersistence()

        let rows = try store.loadMessages(sessionId: sid)
        let agentRow = try #require(rows.first(where: { $0.kind == "agent" }))
        let decoded = try ACPMessageCodec.decode(kind: agentRow.kind, payload: agentRow.payload)
        guard case .agent(_, _, let text) = decoded else {
            Issue.record("expected persisted agent message")
            return
        }
        #expect(text.value == "hello world and more")
    }

    @Test("fenced streaming write failure preserves the pending tail for takeover salvage")
    func fencedStreamingWriteFailurePreservesPendingTail() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let sid = "s"
        try store.upsertSession(.init(id: sid, agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let now = Int64(Date().timeIntervalSince1970)
        try store.seizeLease(sessionId: sid, instanceId: "ME", pid: Int64(getpid()), now: now)
        let oldLease = try #require(try store.loadLease(sessionId: sid))

        let mock = StreamingBatchACPClient()
        let session = ACPSession(id: sid, agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: sid,
            worktreePath: FileManager.default.temporaryDirectory.path,
            streamingPersistDebounceNanos: 5_000_000_000,
            ownerInstanceId: "ME",
            canWrite: { true },
            leaseFenceProvider: {
                .init(sessionId: sid, ownerInstance: "ME", token: oldLease.token)
            }
        )
        runner.start()

        let completed = Task {
            await withCheckedContinuation { continuation in
                runner.send(text: "start", attachments: []) { succeeded in
                    continuation.resume(returning: succeeded)
                }
            }
        }

        await mock.waitForChunks()
        try await Task.sleep(nanoseconds: 50_000_000)
        try store.seizeLease(sessionId: sid, instanceId: "OTHER", pid: Int64(getpid()), now: now)

        // The cached canWrite closure still allows the enqueue, but the
        // persistence actor observes the old token and rejects the write.
        runner.stop()
        await runner.flushPersistence()
        await mock.finishPrompt()
        _ = await completed.value

        let rows = try store.loadMessages(sessionId: sid)
        let agentRow = try #require(rows.first(where: { $0.kind == "agent" }))
        guard case .agent(_, _, let text) = try ACPMessageCodec.decode(kind: agentRow.kind, payload: agentRow.payload) else {
            Issue.record("expected persisted agent message")
            return
        }
        #expect(text.value == "hello world")
    }

    @Test("in-place plan update persists to disk even when plan is not the trailing message")
    func planUpdatePersistsWhenNotTrailingMessage() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        let mock = ACPMockClient()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path
        )
        runner.start()

        // Initial plan: 3 pending. Lands as messages[0].
        mock.emit(.init(sessionId: "s", update: .plan([
            .init(content: "a", priority: nil, status: "pending"),
            .init(content: "b", priority: nil, status: "pending"),
            .init(content: "c", priority: nil, status: "pending"),
        ])))
        // Agent text follows so the plan is no longer the trailing message.
        mock.emit(.init(sessionId: "s", update: .agentMessageChunk(.text("working..."))))
        // Plan status update: first item now completed. apply() overwrites
        // messages[0] in place — the trailing message stays the agent row.
        mock.emit(.init(sessionId: "s", update: .plan([
            .init(content: "a", priority: nil, status: "completed"),
            .init(content: "b", priority: nil, status: "in_progress"),
            .init(content: "c", priority: nil, status: "pending"),
        ])))

        try await Task.sleep(nanoseconds: 100_000_000)

        // In-memory plan is correct.
        if case .plan(_, let items) = session.transcript.messages[0] {
            #expect(items[0].status == "completed")
        } else {
            Issue.record("expected plan at messages[0]")
        }

        // Persisted plan row must reflect the latest update — otherwise a
        // hydrated session shows 0/N until the agent re-emits the plan.
        let rows = try store.loadMessages(sessionId: "s")
        let planRow = try #require(rows.first(where: { $0.kind == "plan" }))
        let decoded = try ACPMessageWire.decode(kind: planRow.kind, payload: planRow.payload)
        guard case .plan(let storedItems) = decoded else {
            Issue.record("expected plan wire variant")
            return
        }
        #expect(storedItems[0].status == "completed")
        #expect(storedItems[1].status == "in_progress")
        #expect(storedItems[2].status == "pending")
    }

    @Test("sending a prompt resumes transcript tail following")
    func sendResumesTranscriptTailFollowing() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        let mock = ACPMockClient()
        mock.script(method: "session/prompt") { _ in Data(#"{"stopReason":"end_turn"}"#.utf8) }
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        session.followsTranscriptTail = false
        var didResumeTail = false
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            onResumeTranscriptTail: {
                didResumeTail = true
            }
        )

        runner.send(text: "new turn", attachments: [])
        try await Task.sleep(nanoseconds: 50_000_000)

        #expect(session.followsTranscriptTail)
        #expect(didResumeTail)
        #expect(session.transcript.messages.count == 1)
        #expect(mock.sent.contains { $0.method == "session/prompt" })
    }

    @Test("sliceLines honours line + limit parameters")
    func sliceLinesRange() {
        let full = "one\ntwo\nthree\nfour\nfive"

        // Both nil → whole file.
        #expect(ACPSessionRunner.sliceLines(full, line: nil, limit: nil) == full)

        // Bounded slice from the middle.
        #expect(ACPSessionRunner.sliceLines(full, line: 2, limit: 2) == "two\nthree")

        // `line` past the end clamps cleanly.
        #expect(ACPSessionRunner.sliceLines(full, line: 99, limit: 5) == "")

        // `limit` exceeding remaining lines returns the tail.
        #expect(ACPSessionRunner.sliceLines(full, line: 4, limit: 99) == "four\nfive")
    }

    @Test("serveRead reads from disk and slices the requested range")
    func serveReadFromDisk() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sr-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("read.txt")
        try "one\ntwo\nthree\nfour".write(to: file, atomically: true, encoding: .utf8)

        let outcome = await ACPSessionRunner.serveRead(
            target: file, liveBuffer: nil, line: 2, limit: 2
        )
        guard case .success(let body) = outcome else {
            Issue.record("expected success outcome")
            return
        }
        let decoded = try JSONDecoder().decode(ACPFsReadResult.self, from: body)
        #expect(decoded.content == "two\nthree")
    }

    @Test("serveRead refuses an unbounded range that would return the whole file")
    func serveReadRefusesRangeThatDoesNotBound() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sr-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("huge.txt")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(ACPSessionRunner.maxWholeFileReadBytes) + 1)
        try handle.close()

        // `sliceLines` runs to end of file unless `limit` is present and
        // positive, so each of these asks for the whole file while looking
        // like a range. Exempting them was a limit anyone could step around.
        for (line, limit) in [(1, nil as Int?), (nil, 0), (2, -1)] {
            let outcome = await ACPSessionRunner.serveRead(
                target: file, liveBuffer: nil, line: line, limit: limit
            )
            guard case .failure = outcome else {
                Issue.record("line: \(String(describing: line)), limit: \(String(describing: limit)) should be refused")
                return
            }
        }
    }

    @Test("serveRead refuses a whole-file read past the limit and names the way out")
    func serveReadRefusesOversizedWholeFileRead() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sr-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("huge.txt")
        // Sparse, so this costs no disk and nothing is ever read: the point is
        // that the refusal happens on the reported size alone.
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(ACPSessionRunner.maxWholeFileReadBytes) + 1)
        try handle.close()

        let outcome = await ACPSessionRunner.serveRead(
            target: file, liveBuffer: nil, line: nil, limit: nil
        )
        guard case .failure(let message) = outcome else {
            Issue.record("expected an oversized whole-file read to be refused")
            return
        }
        // The adapter has to be able to act on this, not merely see it fail.
        #expect(message.contains("line"))
        #expect(message.contains("limit"))
    }

    @Test("serveRead prefers the live buffer snapshot over disk")
    func serveReadPrefersLiveBuffer() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sr-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("read.txt")
        try "stale\ndisk".write(to: file, atomically: true, encoding: .utf8)

        let outcome = await ACPSessionRunner.serveRead(
            target: file, liveBuffer: "fresh\nbuffer", line: nil, limit: nil
        )
        guard case .success(let body) = outcome else {
            Issue.record("expected success outcome")
            return
        }
        let decoded = try JSONDecoder().decode(ACPFsReadResult.self, from: body)
        #expect(decoded.content == "fresh\nbuffer")
    }

    @Test("serveRead returns a failure message for a missing file")
    func serveReadMissingFile() async {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("does-not-exist-\(UUID()).txt")
        let outcome = await ACPSessionRunner.serveRead(
            target: missing, liveBuffer: nil, line: nil, limit: nil
        )
        guard case .failure = outcome else {
            Issue.record("expected failure outcome for missing file")
            return
        }
    }

    // MARK: - Auth status tests

    @Test("kind == none shows the auth nudge banner and a later signed-in status clears it")
    func authStatusSignedInClearsNudgeBanner() async throws {
        let (runner, session, mock) = try makeRunnerWithSession()
        runner.start()
        defer { runner.stop() }

        mock.emitAuthStatus(.init(kind: .none, label: "Not logged in"))
        try await waitUntil {
            if case .needsAuth = session.setupState { return true }
            return false
        }
        // No failed prompt is involved: the nudge carries no methods or reason.
        #expect(session.setupState == .needsAuth(methods: [], reason: nil))
        #expect(session.authStatus?.label == "Not logged in")

        mock.emitAuthStatus(.init(kind: .account, label: "Claude Max"))
        try await waitUntil { session.setupState == .ready }

        #expect(session.authStatus?.kind == .account)
        #expect(session.authStatus?.label == "Claude Max")
    }

    @Test("the standard auth status is asked for and followed only by an agent without the extension",
          arguments: [false, true])
    func standardAuthStatus(agentHasExtension: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-auth-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let mock = ACPMockClient()
        let meta = agentHasExtension ? #","_meta":{"authStatus":{}}"# : ""
        mock.script(method: "initialize") { _ in
            Data(#"{"protocolVersion":1,"agentCapabilities":{"auth":{"status":{}}\#(meta)}}"#.utf8)
        }
        mock.script(method: "auth/status") { _ in
            Data(#"{"state":"authenticated","accounts":[{"label":"Claude Ultra","active":true}]}"#.utf8)
        }
        let connection = ACPConnection(client: mock)
        _ = try await connection.initialize()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        session.setupState = .ready
        let runner = ACPSessionRunner(session: session, connection: connection, store: store,
                                      sessionId: "s", worktreePath: FileManager.default.temporaryDirectory.path)
        runner.start()
        defer { runner.stop() }

        if agentHasExtension {
            mock.emitAuthStatus(.init(kind: .apiKey, label: "Anthropic API key"))
            try await waitUntil { session.authStatus?.kind == .apiKey }
            // Acknowledged either way; applied, it would have replaced the status first.
            let acknowledged = MCPRequestLog()
            mock.emitAuthStatus(.init(kind: .none, label: "Signed out"), isStandard: true,
                                durableConsumptionAcknowledgement: { acknowledged.append(Data()) })
            try await waitUntil { acknowledged.count == 1 }
            #expect(session.authStatus?.kind == .apiKey, "the poorer standard update must not win")
            #expect(session.setupState == .ready)
            #expect(!mock.sent.contains { $0.method == "auth/status" })
        } else {
            try await waitUntil { session.authStatus?.label == "Claude Ultra" }
            mock.emitAuthStatus(.init(kind: .none, label: "Signed out"), isStandard: true)
            try await waitUntil {
                if case .needsAuth = session.setupState { return true }
                return false
            }
        }
    }

    @Test("the account quota is asked for after initialize; a push during the query wins, one buffered before it does not",
          arguments: [false, true])
    func accountQuotaStatus(pushBeforeAnswer: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-quota-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "codex", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            Data(#"{"protocolVersion":1,"agentCapabilities":{"quota":{}}}"#.utf8)
        }
        let asked = AsyncGate()
        let answer = AsyncGate()
        let answered = MCPRequestLog()
        mock.scriptAsync(method: "quota/status") { _ in
            await asked.open()
            await answer.wait()
            answered.append(Data())
            return Data(#"{"pools":[{"poolId":"codex","meters":[{"meterId":"weekly","usedPercent":40}]}]}"#.utf8)
        }
        let connection = ACPConnection(client: mock)
        _ = try await connection.initialize()
        let session = ACPSession(id: "s", agentId: "codex", worktreeId: "wt", title: "t")
        let runner = ACPSessionRunner(session: session, connection: connection, store: store,
                                      sessionId: "s", worktreePath: FileManager.default.temporaryDirectory.path)
        // Buffered before the runner asks, as on a reattach to a surviving broker.
        let stale = ACPQuotaStatus(pools: [.init(poolId: "codex", meters: [.init(meterId: "weekly", usedPercent: 10)])])
        if !pushBeforeAnswer { mock.emitQuotaStatus(stale) }
        runner.start()
        defer { runner.stop() }
        await asked.wait()

        let pushed = ACPQuotaStatus(pools: [.init(poolId: "codex", meters: [.init(meterId: "weekly", usedPercent: 55)])])
        if pushBeforeAnswer {
            mock.emitQuotaStatus(pushed)
            try await waitUntil { session.accountQuota == pushed }
        }
        await answer.open()
        try await waitUntil { answered.count == 1 }
        if pushBeforeAnswer {
            for _ in 0..<20 { await Task.yield() }
            #expect(session.accountQuota == pushed, "the older answer must not replace the push")
        } else {
            try await waitUntil { session.accountQuota?.pools.first?.meters.first?.usedPercent == 40 }
            mock.emitQuotaStatus(pushed)
            try await waitUntil { session.accountQuota == pushed }
        }
    }

    @Test("tearing the auth listener down does not wait for auth/status, and a later answer is not applied",
          .timeLimit(.minutes(1)))
    func lateAuthStatusAnswerAfterTeardown() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-auth-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            Data(#"{"protocolVersion":1,"agentCapabilities":{"auth":{"status":{}}}}"#.utf8)
        }
        let asked = AsyncGate()
        let answer = AsyncGate()
        let answered = MCPRequestLog()
        mock.scriptAsync(method: "auth/status") { _ in
            await asked.open()
            await answer.wait()
            answered.append(Data())
            return Data(#"{"state":"authenticated"}"#.utf8)
        }
        let connection = ACPConnection(client: mock)
        _ = try await connection.initialize()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        session.setupState = .needsAuth(methods: [], reason: nil)
        let runner = ACPSessionRunner(session: session, connection: connection, store: store,
                                      sessionId: "s", worktreePath: FileManager.default.temporaryDirectory.path)

        // What an attach does before setup, and undoes when setup fails.
        runner.startAuthStatusListening()
        await asked.wait()
        // A failed attach must not wait on a query the agent may never answer.
        await runner.cancelAuthStatusListening()
        await answer.open()
        // Let an answer that outlived the teardown reach the session, if it can.
        try await waitUntil { answered.count == 1 }
        for _ in 0..<20 { await Task.yield() }

        #expect(session.authStatus == nil)
        #expect(session.setupState == .needsAuth(methods: [], reason: nil))
    }

    @Test("a signed-in status while not showing the banner just updates the stored status")
    func authStatusSignedInWithoutBannerJustStoresStatus() async throws {
        let (runner, session, mock) = try makeRunnerWithSession()
        runner.start()
        defer { runner.stop() }

        mock.emitAuthStatus(.init(kind: .apiKey, label: "OpenAI API key"))
        try await waitUntil { session.authStatus != nil }

        #expect(session.authStatus?.kind == .apiKey)
        #expect(session.setupState == .ready)
    }

    @Test("a rewind removes the message and what follows only once the agent cut", arguments: [
        (#"{"rewound":true}"#, ACPSessionRewindResult.rewound, 2),
        (#"{"rewound":false,"reason":"backgroundWork"}"#, .refused(.backgroundWork), 4),
    ])
    func rewindTruncatesAfterTheAgentCut(reply: String, expected: ACPSessionRewindResult, rowsLeft: Int) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-rewind-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        defer { try? FileManager.default.removeItem(at: url) }
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let edited = UUID()
        let rows: [ACPMessage] = [
            .user(id: UUID(), text: "First", attachments: []),
            .agent(id: UUID(), messageId: "a1", StreamingText("One")),
            .user(id: edited, text: "Second", attachments: []),
            .agent(id: UUID(), messageId: "a2", StreamingText("Two")),
        ]
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        session.setupState = .ready
        session.agentState = .ready
        session.remoteSessionId = "remote"
        for (index, message) in rows.enumerated() {
            session.transcript.appendMessage(message)
            try store.appendMessage(
                sessionId: "s", id: "msg-s-\(index)", kind: message.kind, seq: Int64(index),
                payload: try ACPMessageCodec.encode(message), createdAt: Int64(index))
        }
        let mock = ACPMockClient()
        // An adapter fork before session/rewind: the replies are `_session/rewind`'s.
        mock.script(method: "session/rewind") { _ in
            throw ACPClientError.jsonrpc(.init(code: -32601, message: "Method not found", data: nil))
        }
        mock.script(method: "_session/rewind") { _ in Data(reply.utf8) }
        let runner = ACPSessionRunner(
            session: session, connection: ACPConnection(client: mock), store: store,
            sessionId: "s", worktreePath: FileManager.default.temporaryDirectory.path)
        runner.start()
        defer { runner.stop() }
        mock.emit(.init(sessionId: "s", update: .cursorUpdate(.init(
            cursorId: "before:second",
            anchor: .init(entity: .agentMessage("a1"), position: .after),
            canRewind: true))))
        #expect(await awaitCondition { session.cursor(beforeUserMessage: edited) != nil })

        #expect(await runner.rewind(beforeUserMessage: edited) == expected)

        let request = try #require(mock.sent.first { $0.method == "_session/rewind" })
        #expect(request.params as? ACPSessionRewindParams == .init(sessionId: "remote", cursorId: "before:second"))
        #expect(session.transcript.messages.count == rowsLeft)
        #expect(try store.loadMessages(sessionId: "s").count == rowsLeft)
        // The cursor went with its message; a refused rewind keeps it.
        #expect((session.cursor(beforeUserMessage: edited) == nil) == (expected == .rewound))
    }

    private func makeRunnerWithSession() throws -> (ACPSessionRunner, ACPSession, ACPMockClient) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-auth-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        let mock = ACPMockClient()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        session.setupState = .ready
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path
        )
        return (runner, session, mock)
    }

    private func makeRunner(
        onUserCancel: (() -> Void)? = nil,
        onCancelRequest: ((JSONRPCID) -> Bool)? = nil,
        onUnclaimedCancelRequest: ((JSONRPCID) -> Void)? = nil,
        onForegroundPromptEnded: ((Int) -> Void)? = nil,
        onCheckpointCapture: (@MainActor (_ prompt: String, _ hasAttachments: Bool) async -> CheckpointID?)? = nil,
        session suppliedSession: ACPSession? = nil,
        isConnectionCurrent: @escaping () -> Bool = { true },
        canWrite: (() -> Bool)? = nil,
        validateLease: (() async -> Bool)? = nil,
        onSuccessfulTurn: @escaping @MainActor (NextPromptCompletedTurn) -> Void = { _ in },
        onTurnCompleted: ((ACPTurnCompletion) -> Void)? = nil,
        onTurnUsage: ((ACPTurnCompletion) -> Void)? = nil,
        onPermissionBlocked: ((ACPChildBlocker) -> Void)? = nil,
        pluginContext: (@MainActor (_ sessionID: String) async -> [String])? = nil,
        incomingUpdateCoalesceNanos: UInt64 = 16_000_000,
        usageWaitSleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) throws -> (ACPSessionRunner, ACPMockClient) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        let mock = ACPMockClient()
        let session = suppliedSession
            ?? ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            onUserCancel: onUserCancel,
            onCancelRequest: onCancelRequest,
            onUnclaimedCancelRequest: onUnclaimedCancelRequest,
            onForegroundPromptEnded: onForegroundPromptEnded,
            onSuccessfulTurn: onSuccessfulTurn,
            onTurnCompleted: onTurnCompleted,
            onTurnUsage: onTurnUsage,
            onPermissionBlocked: onPermissionBlocked,
            onCheckpointCapture: onCheckpointCapture,
            pluginContext: pluginContext,
            isConnectionCurrent: isConnectionCurrent,
            incomingUpdateCoalesceNanos: incomingUpdateCoalesceNanos,
            usageWaitSleep: usageWaitSleep,
            canWrite: canWrite,
            validateLease: validateLease
        )
        return (runner, mock)
    }

    @Test("a cancelled prompt whose RPC still succeeds emits .cancelled, not .completed")
    func cancelledPromptThatSucceedsEmitsCancelled() async throws {
        var completions: [ACPTurnCompletion] = []
        let (runner, mock) = try makeRunner(onTurnCompleted: { completions.append($0) })

        let promptCanFinish = AsyncGate()
        let cancelStarted = AsyncGate()
        let cancelCanFinish = AsyncGate()
        let sendDone = AsyncGate()

        // The prompt RPC does succeed — this is the ACP-conformant reply an
        // adapter can still send after acknowledging a server-side cancel —
        // but only once the test lets it, so `activePromptID` stays pinned
        // to this prompt while `userCancel()` races it below.
        mock.scriptAsync(method: "session/prompt") { _ in
            await promptCanFinish.wait()
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }
        // `session/cancel` is a fire-and-forget notification. Gating it lets
        // the test hold `userCancel()` right after it has recorded the
        // prompt as cancelled but before it clears `activePromptID` —
        // exactly the window in which the real race occurs.
        mock.scriptNotifyAsync(method: "session/cancel") { _ in
            await cancelStarted.open()
            await cancelCanFinish.wait()
        }

        var sendSucceeded: Bool?
        runner.send(text: "hello", attachments: []) { succeeded in
            sendSucceeded = succeeded
            Task { await sendDone.open() }
        }

        let userCancelTask = Task { @MainActor in await runner.userCancel() }
        // Wait until userCancel() has inserted the prompt id into
        // `cancelledPromptIDs` and is blocked sending the cancel RPC.
        // `activePromptID` is still this prompt's id at this point.
        await cancelStarted.wait()

        // Let the original session/prompt RPC "win the race" and succeed
        // while the turn is still marked cancelled.
        await promptCanFinish.open()
        await sendDone.wait()

        await cancelCanFinish.open()
        await userCancelTask.value

        #expect(sendSucceeded == true)
        #expect(completions.count == 1)
        #expect(completions.first?.result == .cancelled)
    }

    @Test("delegated prompt completion carries its source and the trimmed last agent text")
    func delegatedPromptCompletionCarriesSource() async throws {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        var completions: [ACPTurnCompletion] = []
        let (runner, mock) = try makeRunner(session: session, onTurnCompleted: { completions.append($0) })
        let source = ACPDelegatedPromptSource(sessionId: "parent", messageId: "m1")
        // Produce the agent text DURING the turn, which is the only text the
        // completion may quote.
        mock.scriptAsync(method: "session/prompt") { _ in
            await MainActor.run { session.apply(.agentMessageChunk(.text("  Parser fixed. \n"))) }
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }

        _ = await withCheckedContinuation { continuation in
            runner.sendNow(
                blocks: ACPSessionRunner.blocks(text: "do it", attachments: []),
                queuedItemId: nil,
                delegatedSource: source,
                onPromptFinished: { _ in continuation.resume(returning: ()) }
            )
        }

        #expect(completions.count == 1)
        #expect(completions.first?.delegatedSource == source)
        #expect(completions.first?.lastAgentText == "Parser fixed.")
    }

    /// An agent that ends its turn right after its last words leaves them in
    /// the coalescing buffer. For a child on another Mac they are its whole report.
    @Test(arguments: [
        ([], [agentChunk("fixed.")], "fixed."),
        ([agentChunk("Parser ")], [agentChunk("fixed.")], "Parser fixed."),
        ([agentChunk("Parser "), .agentThoughtChunk(.text("Hm."))], [agentChunk("fixed.")], "Parser fixed."),
        // A late chunk for an older message does not take over from the last one.
        ([agentChunk("Note ", id: "m1"), agentChunk("All fixed.", id: "m2")], [agentChunk("more", id: "m1")], "All fixed."),
        ([agentChunk("Note ", id: "m1"), agentChunk("Parser ", id: "m2")], [agentChunk("more", id: "m1"), agentChunk("fixed.")], "Parser fixed."),
        ([agentChunk("Other.", id: "m1")], [agentChunk("fixed.", id: "m2")], "fixed."),
        // Continuing two messages at once: only the last one is the report.
        ([agentChunk("Note ", id: "m1"), agentChunk("Parser ", id: "m2")],
         [agentChunk("more", id: "m1"), agentChunk("fixed.", id: "m2")], "Parser fixed."),
        // A buffered tool call or new phase divides messages that have no ids.
        ([agentChunk("Note ")], [agentChunk("more"), bufferedToolCall, agentChunk("fixed.")], "fixed."),
        ([agentChunk("Note ", phase: "commentary")], [agentChunk("fixed.", phase: "final_answer")], "fixed."),
        ([], [agentChunk("Note", phase: "commentary"), agentChunk("fixed.", phase: "final_answer")], "fixed."),
        // A boundary with no text after it leaves the message as the report.
        ([], [agentChunk("All fixed."), bufferedToolCall], "All fixed."),
        // A chunk with no id continues the message before it, identified or not.
        ([agentChunk("Parser ", id: "m1")], [agentChunk("is ", id: "m1"), agentChunk("fixed.")], "Parser is fixed."),
        ([agentChunk("Parser ", id: "m1")], [agentChunk("is "), agentChunk("fixed.", id: "m1")], "Parser is fixed."),
        // Going back to an earlier message keeps what it already had.
        ([], [agentChunk("Note ", id: "m1"), agentChunk("All ", id: "m2"), agentChunk("more", id: "m1"), agentChunk("fixed.", id: "m2")], "All fixed."),
        // A chunk with no phase stays in the phase before it.
        ([], [agentChunk("Note ", phase: "commentary"), agentChunk("more"), agentChunk("All ", phase: "final_answer"), agentChunk("fixed.")], "All fixed."),
    ] as [([ACPSessionUpdate], [ACPSessionUpdate], String)])
    func completionQuotesAgentTextStillBuffered(applied: [ACPSessionUpdate], buffered: [ACPSessionUpdate], expected: String) async throws {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        var completions: [ACPTurnCompletion] = []
        // Long enough that the text is still waiting when the turn ends.
        let (runner, mock) = try makeRunner(
            session: session, onTurnCompleted: { completions.append($0) }, incomingUpdateCoalesceNanos: 30_000_000_000)
        runner.start()
        defer { runner.stop() }
        mock.scriptAsync(method: "session/prompt") { _ in
            await MainActor.run { applied.forEach { session.apply($0) } }
            for update in buffered { mock.emit(.init(sessionId: "s", update: update)) }
            _ = await awaitCondition { runner.pendingIncomingUpdateCountForTesting == buffered.count }
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }

        _ = await withCheckedContinuation { continuation in
            runner.sendNow(
                blocks: ACPSessionRunner.blocks(text: "do it", attachments: []),
                queuedItemId: nil,
                onPromptFinished: { _ in continuation.resume(returning: ()) }
            )
        }

        #expect(completions.first?.lastAgentText == expected)
    }

    enum DroppedOnApply: CaseIterable, Sendable { case loadReplay, completedOutput }

    /// Buffered text that `apply` will drop is not quoted either: a replayed
    /// chunk, or one that would reopen output already complete.
    @Test(arguments: DroppedOnApply.allCases)
    func completionDoesNotQuoteBufferedTextApplyWillDrop(_ dropped: DroppedOnApply) async throws {
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        var completions: [ACPTurnCompletion] = []
        let (runner, mock) = try makeRunner(
            session: session, onTurnCompleted: { completions.append($0) }, incomingUpdateCoalesceNanos: 30_000_000_000)
        runner.start()
        defer { runner.stop() }
        mock.scriptAsync(method: "session/prompt") { _ in
            await MainActor.run {
                session.apply(agentChunk("Parser done.", id: "m1"))
                switch dropped {
                case .loadReplay:
                    runner.suppressLoadReplay(throughYieldedUpdateCount: runner.observedUpdateCountForTesting + 1)
                case .completedOutput:
                    session.markCompletedOutputBoundary()
                    session.allowsStreamingBoundaryCrossing = false
                }
            }
            mock.emit(.init(sessionId: "s", update: agentChunk(" Parser done again.", id: "m1")))
            _ = await awaitCondition { runner.pendingIncomingUpdateCountForTesting == 1 }
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }

        _ = await withCheckedContinuation { continuation in
            runner.sendNow(
                blocks: ACPSessionRunner.blocks(text: "do it", attachments: []),
                queuedItemId: nil,
                onPromptFinished: { _ in continuation.resume(returning: ()) }
            )
        }

        #expect(completions.first?.lastAgentText == "Parser done.")
    }

    @Test("completion never quotes an agent message from an earlier turn")
    func completionDoesNotQuotePriorTurnText() async throws {
        var completions: [ACPTurnCompletion] = []
        let (runner, mock) = try makeRunner(onTurnCompleted: { completions.append($0) })
        mock.script(method: "session/prompt") { _ in Data(#"{"stopReason":"end_turn"}"#.utf8) }
        // Text from a PREVIOUS turn, already in the transcript. A turn whose
        // own output hasn't drained yet must report no text rather than
        // attributing this to itself.
        runner.session.apply(.agentMessageChunk(.text("answer from the previous turn")))

        _ = await withCheckedContinuation { continuation in
            runner.send(text: "next", attachments: []) { _ in continuation.resume(returning: ()) }
        }

        #expect(completions.count == 1)
        #expect(completions.first?.lastAgentText == nil)
    }

    @Test("awaited delegated notice reports success once the row is written")
    func awaitedDelegatedNoticeReportsSuccess() async throws {
        let (runner, _) = try makeRunner()
        let before = runner.session.transcript.messages.count

        let persisted = await runner.appendAndPersistSystemNoticeAwaitingResult(
            "Delegated session child (codex) finished its turn."
        )

        #expect(persisted)
        #expect(runner.session.transcript.messages.count == before + 1)
    }

    @Test("awaited delegated notice reports failure when its own row is rejected")
    func awaitedDelegatedNoticeIgnoresUnrelatedPersistedCount() async throws {
        // The answer must come from this notice's own write, not from the
        // global persisted high-water mark, which any later index can
        // advance. Here the store already holds rows this transcript never
        // replayed, so the mark starts ahead of the notice's index while the
        // notice's write is rejected by a stale fence. Reporting `true` would
        // make the caller delete the inbox row holding the only other copy.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-awaited-notice-rejected-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let sid = "s"
        try store.upsertSession(.init(id: sid, agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        try store.seizeLease(
            sessionId: sid,
            instanceId: "ME",
            pid: Int64(getpid()),
            now: Int64(Date().timeIntervalSince1970),
            leaseToken: "new"
        )

        let session = ACPSession(id: sid, agentId: "claude", worktreeId: "wt", title: "t")
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: ACPMockClient()),
            store: store,
            sessionId: sid,
            worktreePath: FileManager.default.temporaryDirectory.path,
            ownerInstanceId: "ME",
            persistedMessageCount: 5,
            canWrite: { true },
            leaseFenceProvider: {
                ACPSessionLeaseFence(sessionId: sid, ownerInstance: "ME", token: "old")
            }
        )

        let persisted = await runner.appendAndPersistSystemNoticeAwaitingResult(
            "Delegated session child (codex) finished its turn."
        )

        #expect(persisted == false)
        #expect(try store.messageCount(sessionId: sid) == 0)
    }

    @Test("awaited delegated notice reports failure when the runner cannot write")
    func awaitedDelegatedNoticeReportsFailureWithoutLease() async throws {
        // Without the write lease nothing can be persisted, so the caller —
        // which deletes its durable inbox row on `true` — must be told `false`
        // and keep that row for a later retry.
        let (runner, _) = try makeRunner(canWrite: { false })

        let persisted = await runner.appendAndPersistSystemNoticeAwaitingResult(
            "Delegated session child (codex) finished its turn."
        )

        #expect(persisted == false)
    }

    @Test("system notice appended while streaming still lands and persists")
    func noticeWhileStreamingLands() async throws {
        let (runner, _) = try makeRunner()
        runner.session.transcript.streamingState = .streaming
        let before = runner.session.transcript.messages.count

        runner.appendAndPersistSystemNotice("Delegated session child (codex) finished its turn.")

        #expect(runner.session.transcript.messages.count == before + 1)
        guard case .systemNotice(_, let text) = runner.session.transcript.messages.last else {
            Issue.record("Expected a system notice at the tail")
            return
        }
        #expect(text == "Delegated session child (codex) finished its turn.")
    }

    private func createLongRunningTerminal(id: JSONRPCID, using mock: ACPMockClient) async throws -> String? {
        mock.emitTerminal(.create(id: id, params: .init(
            sessionId: "s", command: "/bin/sleep", args: ["60"],
            env: nil, cwd: nil, outputByteLimit: nil
        )))
        try await waitUntil { mock.terminalResponses[id] != nil }
        guard case .success(let body)? = mock.terminalResponses[id] else {
            Issue.record("expected terminal/create to start a live process")
            return nil
        }
        return try JSONDecoder().decode(ACPTerminalCreateResult.self, from: body).terminalId
    }

    // MARK: - onPersist callback tests

    @Test("onPersist and onMessageActivity fire after a message write lands")
    func onPersistFiresAfterPersistFromIndex() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-onpersist-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        var posts = 0
        var activityFired = 0
        var observedStoredMessage = false
        let mock = ACPMockClient()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            onPersist: {
                posts += 1
                observedStoredMessage = (try? store.loadMessages(sessionId: "s").isEmpty == false) == true
            },
            onMessageActivity: { activityFired += 1 }
        )

        session.appendSystemNotice("hello")
        runner.persistFromIndex(0)
        await runner.flushPersistence()
        #expect(posts >= 1)
        #expect(activityFired >= 1)
        #expect(observedStoredMessage)
    }

    /// Row 1's write fails while row 2's lands, leaving a gap at seq 1. A
    /// runner over a transcript reloaded from that store must not let its
    /// next append overwrite row 2; one over the original transcript, which
    /// still holds row 1, must not move stored rows under it.
    @Test("a sequence gap left by a failed row write never makes a later append overwrite a stored row",
          arguments: [true, false])
    func sequenceGapDoesNotOverwriteStoredRows(reloadedFromStore: Bool) async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-seq-gap-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        func makeRunner(_ session: ACPSession) -> ACPSessionRunner {
            ACPSessionRunner(
                session: session,
                connection: ACPConnection(client: ACPMockClient()),
                store: store,
                sessionId: "s",
                worktreePath: FileManager.default.temporaryDirectory.path,
                persistedMessageCount: session.transcript.messages.count
            )
        }

        let original = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        let first = makeRunner(original)
        try store.db.exec("""
        CREATE TRIGGER reject_seq_1 BEFORE INSERT ON messages WHEN NEW.seq = 1
        BEGIN SELECT RAISE(ABORT, 'rejected'); END
        """)
        for text in ["zero", "one", "two"] { first.appendAndPersistSystemNotice(text) }
        await first.flushPersistence()
        try store.db.exec("DROP TRIGGER reject_seq_1")
        #expect(try store.loadMessages(sessionId: "s").map(\.seq) == [0, 2])
        // A submitted draft recorded after "two" must still name that row.
        try store.upsertComposerDraft(sessionId: "s", draft: .empty, updatedAt: 0,
                                      submittedRecovery: true, submittedAfterSeq: 2)
        // So must a caption saved for it.
        try store.saveTurnCaption(sessionId: "s", .init(answerIndex: 2, filesDigest: "d", caption: "Two"))

        let session: ACPSession
        if reloadedFromStore {
            session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
            session.replaceTranscriptMessages(try store.loadMessages(sessionId: "s").map {
                try ACPMessageCodec.decode(kind: $0.kind, payload: $0.payload)
            })
        } else {
            session = original
        }
        let next = makeRunner(session)
        next.appendAndPersistSystemNotice("three")
        await next.flushPersistence()

        let stored = try store.loadMessages(sessionId: "s").map { row -> String in
            guard case .systemNotice(_, let text) = try ACPMessageCodec.decode(kind: row.kind, payload: row.payload)
            else { return "" }
            return "\(row.seq):\(text)"
        }
        #expect(stored == (reloadedFromStore
            ? ["0:zero", "1:two", "2:three"]
            : ["0:zero", "2:two", "3:three"]))
        #expect(try store.loadComposerDraftRecord(sessionId: "s")?.submittedAfterSeq == (reloadedFromStore ? 1 : 2))
        #expect(try store.loadTurnCaptions(sessionId: "s").map(\.answerIndex) == [reloadedFromStore ? 1 : 2])
    }

    @Test("onChipsObserved fires when a live availableModelsUpdate names new models")
    func onChipsObservedFiresOnLiveAvailableModelsUpdate() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-models-live-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        var observed: (agentId: String, chips: ACPChipState)?
        let mock = ACPMockClient()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            onChipsObserved: { agentId, chips in
                observed = (agentId, chips)
            }
        )
        runner.start()

        mock.emit(.init(sessionId: "s", update: .availableModelsUpdate([
            .init(id: "opus", name: "Opus"),
            .init(id: "sonnet", name: "Sonnet"),
        ])))
        try await waitUntil { observed != nil }
        #expect(observed?.agentId == "claude")
        #expect(observed?.chips.models?.options.map(\.id) == ["opus", "sonnet"])
        #expect(runner.session === session)
    }

    @Test("persistIndices preserves stored full tool content after metadata-only update")
    func persistIndicesPreservesStoredFullToolContentAfterMetadataOnlyUpdate() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-persist-truncated-tool-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        let mock = ACPMockClient()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path
        )

        let fullContent = String(repeating: "full-content-line\n", count: 400)
        let original = ACPMessage.toolCall(.init(
            toolCallId: "tool-1",
            title: "Run",
            kind: "execute",
            status: "completed",
            content: fullContent
        ))
        session.replaceTranscriptMessages([original])
        runner.persistIndices([0])

        session.transcript.setVisibleHead(1)
        guard case .toolCall(let truncated) = session.transcript.messages[0] else {
            Issue.record("expected tool call")
            return
        }
        #expect(truncated.isContentTruncated)
        #expect(truncated.content.count < fullContent.count)

        let dirty = session.apply(.toolCallUpdate(.init(
            toolCallId: "tool-1",
            metadata: AnyCodable([
                "terminal_output_delta": AnyCodable([
                    "terminal_id": AnyCodable("term-1"),
                    "data": AnyCodable("tail\n")
                ])
            ])
        )))
        runner.persistIndices(dirty)
        await runner.flushPersistence()

        let rows = try store.loadMessages(sessionId: "s")
        let row = try #require(rows.first(where: { $0.kind == "tool_call" }))
        let decoded = try ACPMessageCodec.decode(kind: row.kind, payload: row.payload)
        guard case .toolCall(let persisted) = decoded else {
            Issue.record("expected persisted tool call")
            return
        }
        #expect(persisted.content == fullContent)
        #expect(persisted.terminalIds == ["term-1"])
    }

    @Test("persistIndices stores replacement tool content after truncation")
    func persistIndicesStoresReplacementToolContentAfterTruncation() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-persist-replacement-tool-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        let mock = ACPMockClient()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path
        )

        let originalContent = String(repeating: "old-content-line\n", count: 400)
        let replacementContent = String(repeating: "new-content-line\n", count: 350)
        let original = ACPMessage.toolCall(.init(
            toolCallId: "tool-1",
            title: "Run",
            kind: "execute",
            status: "completed",
            content: originalContent
        ))
        session.replaceTranscriptMessages([original])
        runner.persistIndices([0])

        session.transcript.setVisibleHead(1)
        let dirty = session.apply(.toolCallUpdate(.init(
            toolCallId: "tool-1",
            status: "completed",
            content: [.content(.text(replacementContent))]
        )))
        runner.persistIndices(dirty)
        await runner.flushPersistence()

        let rows = try store.loadMessages(sessionId: "s")
        let row = try #require(rows.first(where: { $0.kind == "tool_call" }))
        let decoded = try ACPMessageCodec.decode(kind: row.kind, payload: row.payload)
        guard case .toolCall(let persisted) = decoded else {
            Issue.record("expected persisted tool call")
            return
        }
        #expect(persisted.content == replacementContent)
        #expect(persisted.isContentTruncated == false)
    }

    @Test("persistIndices updates deterministic row kind that appeared after runner initialization")
    func persistIndicesUpdatesLateDeterministicRowCollisionKind() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-persist-collision-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        let mock = ACPMockClient()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path
        )

        let stale = ACPMessage.agent(id: UUID(), StreamingText("stale"))
        try store.appendMessage(
            sessionId: "s",
            id: "msg-s-0",
            kind: stale.kind,
            seq: 0,
            payload: ACPMessageCodec.encode(stale),
            createdAt: 0
        )

        session.appendSystemNotice("fresh")
        runner.persistIndices([0])
        await runner.flushPersistence()

        let rows = try store.loadMessages(sessionId: "s")
        let row = try #require(rows.first(where: { $0.id == "msg-s-0" }))
        #expect(row.kind == "system")
        let decoded = try ACPMessageCodec.decode(kind: row.kind, payload: row.payload)
        guard case .systemNotice(_, let text) = decoded else {
            Issue.record("expected system notice")
            return
        }
        #expect(text == "fresh")
    }

    @Test("onPersist fires on stop(), but onMessageActivity does not when nothing was persisted")
    func onMessageActivityDoesNotFireOnNoOpStop() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-onactivity-stop-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        var posts = 0
        var activityFired = 0
        let mock = ACPMockClient()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            onPersist: { posts += 1 },
            onMessageActivity: { activityFired += 1 }
        )

        runner.stop()
        // onPersist keeps firing unconditionally (existing cross-process
        // notification contract) — onMessageActivity must not, since
        // nothing was written.
        #expect(posts >= 1)
        #expect(activityFired == 0)
    }

    @Test("a permission decision is not merged into the transcript when the runner has lost the write lease")
    func permissionDecisionSkippedWhenLeaseLost() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-perm-lease-lost-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let sid = "s"
        try store.upsertSession(.init(id: sid, agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        // Seize the lease for a DIFFERENT instance than the runner's ownerInstanceId —
        // this runner is a stale/superseded owner (e.g. after a cross-window takeover).
        let now = Int64(Date().timeIntervalSince1970)
        try store.seizeLease(sessionId: sid, instanceId: "OTHER", pid: Int64(getpid()), now: now)

        let mock = ACPMockClient()
        let session = ACPSession(id: sid, agentId: "claude", worktreeId: "wt", title: "t")
        session.autoRunEnabled = true
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: sid,
            worktreePath: FileManager.default.temporaryDirectory.path,
            ownerInstanceId: "ME"
        )
        runner.start()
        defer { runner.stop() }

        let toolCall = ACPPermissionToolCall(
            toolCallId: "call_1", title: "Run", kind: "execute", status: nil,
            content: nil, locations: nil, rawInput: nil, rawOutput: nil)
        let params = ACPPermissionRequestParams(
            sessionId: sid,
            toolCall: toolCall,
            options: [ACPPermissionOption(optionId: "allow", name: "Allow", kind: "allow_once")],
            metadata: AnyCodable([
                "permission": AnyCodable([
                    "version": AnyCodable(1),
                    "title": AnyCodable("Run command?"),
                ] as [String: AnyCodable]),
            ] as [String: AnyCodable])
        )
        let requestId = JSONRPCID.number(7)
        mock.emitPermission(id: requestId, params: params)

        // auto-run still answers the agent — that part is unaffected by lease
        // ownership — but the shared session transcript must stay untouched.
        try await waitUntil { mock.permissionResponses[requestId] != nil }
        #expect(mock.permissionResponses[requestId]?.outcome == .selected(optionId: "allow"))
        #expect(session.transcript.messages.isEmpty)
    }

    @Test(
        "runner persists messages only while it holds the session lease",
        arguments: [("ME", 1), ("OTHER", 0)] as [(String, Int)]
    )
    func persistRequiresSessionLease(leaseOwner: String, expectedCount: Int) async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-lease-persist-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let sid = "s"
        try store.upsertSession(.init(id: sid, agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        let now = Int64(Date().timeIntervalSince1970)
        try store.seizeLease(sessionId: sid, instanceId: leaseOwner, pid: Int64(getpid()), now: now)

        let mock = ACPMockClient()
        let session = ACPSession(id: sid, agentId: "claude", worktreeId: "wt", title: "t")
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: sid,
            worktreePath: FileManager.default.temporaryDirectory.path,
            ownerInstanceId: "ME"
        )

        session.appendSystemNotice("notice")
        runner.persistFromIndex(0)
        await runner.flushPersistence()

        #expect(try store.messageCount(sessionId: sid) == expectedCount)
    }

    @Test("persistQueue skipped when lease is held by another instance")
    func persistQueueSkippedWhenLeaseHeldByOther() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-queue-lease-lost-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let sid = "s"
        try store.upsertSession(.init(id: sid, agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        // Seize the lease for a DIFFERENT instance.
        let now = Int64(Date().timeIntervalSince1970)
        try store.seizeLease(sessionId: sid, instanceId: "OTHER", pid: Int64(getpid()), now: now)

        let mock = ACPMockClient()
        let session = ACPSession(id: sid, agentId: "claude", worktreeId: "wt", title: "t")
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: sid,
            worktreePath: FileManager.default.temporaryDirectory.path,
            ownerInstanceId: "ME"
        )

        // Enqueue a prompt item on the in-memory session and attempt to persist it.
        session.queue.append(QueuedPrompt(id: UUID(), blocks: [], status: .pending))
        runner.persistQueue()

        // The lease is held by "OTHER", so nothing must have been written.
        #expect(try store.loadQueue(sessionId: sid).isEmpty)
    }

    // MARK: - Fix 3 (P2): Terminal-create lease gate

    @Test("terminal create requires an authoritative lease check")
    func terminalCreateDeniedWhenAuthoritativeLeaseCheckFails() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-terminal-lease-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let sid = "s"
        try store.upsertSession(.init(id: sid, agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        // The cache still says this runner owns the lease, but the authoritative
        // check represents a takeover that landed before the side effect.
        let now = Int64(Date().timeIntervalSince1970)
        try store.seizeLease(sessionId: sid, instanceId: "ME", pid: Int64(getpid()), now: now)

        let mock = ACPMockClient()
        let session = ACPSession(id: sid, agentId: "claude", worktreeId: "wt", title: "t")
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: sid,
            worktreePath: FileManager.default.temporaryDirectory.path,
            ownerInstanceId: "ME",
            canWrite: { true },
            validateLease: { false }
        )
        runner.start()
        defer { runner.stop() }

        // Request a terminal/create after the authoritative check has rejected
        // the stale cached authority.
        let params = ACPTerminalCreateParams(
            sessionId: sid, command: "/bin/echo",
            args: ["hi"], env: nil, cwd: nil, outputByteLimit: nil)
        mock.emitTerminal(.create(id: .number(99), params: params))

        // Wait for a response.
        for _ in 0..<50 {
            if mock.terminalResponses[.number(99)] != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        guard case .failure(let err)? = mock.terminalResponses[.number(99)] else {
            Issue.record("expected a failure response from the terminal-create gate")
            return
        }
        // Must be denied with the lease-lost error code, not a spawn error.
        #expect(err.code == -32003,
                "terminal create must respond with code -32003 (lease lost) not a spawn error")
        // No terminal must have been created on the host.
        #expect(runner.session.terminalHost.terminals.isEmpty,
                "no terminal must be created when the lease is held by another instance")
    }

    @Test("terminal create is cancelled when its runner is superseded during lease validation")
    func terminalCreateStopsWhenRunnerIsSupersededDuringLeaseValidation() async throws {
        let validationStarted = AsyncGate()
        let validationCanFinish = AsyncGate()
        var connectionIsCurrent = true
        let (runner, mock) = try makeRunner(
            isConnectionCurrent: { connectionIsCurrent },
            canWrite: { true },
            validateLease: {
                await validationStarted.open()
                await validationCanFinish.wait()
                return true
            }
        )
        runner.start()
        defer { runner.stop() }

        let requestID = JSONRPCID.number(100)
        mock.emitTerminal(.create(id: requestID, params: .init(
            sessionId: "s", command: "/bin/sleep", args: ["60"],
            env: nil, cwd: nil, outputByteLimit: nil
        )))
        await validationStarted.wait()

        connectionIsCurrent = false
        runner.stop()
        await validationCanFinish.open()

        try await waitUntil { mock.terminalResponses[requestID] != nil }
        guard case .failure(let error)? = mock.terminalResponses[requestID] else {
            Issue.record("expected a superseded terminal/create request to be cancelled")
            return
        }
        #expect(error.code == -32800)
        #expect(runner.session.terminalHost.terminals.isEmpty)
    }

    @Test("terminal kill is cancelled when its runner is superseded during lease validation")
    func terminalKillStopsWhenRunnerIsSupersededDuringLeaseValidation() async throws {
        let validationStarted = AsyncGate()
        let validationCanFinish = AsyncGate()
        var connectionIsCurrent = true
        let (runner, mock) = try makeRunner(
            isConnectionCurrent: { connectionIsCurrent },
            canWrite: { true },
            validateLease: {
                await validationStarted.open()
                await validationCanFinish.wait()
                return true
            }
        )
        runner.start()
        let (replacementRunner, replacementMock) = try makeRunner(session: runner.session)
        replacementRunner.start()
        defer {
            runner.stop()
            replacementRunner.stop()
        }

        guard let terminalID = try await createLongRunningTerminal(
            id: .number(101), using: replacementMock
        ), let terminal = runner.session.terminalHost.terminal(id: terminalID) else { return }

        let requestID = JSONRPCID.number(102)
        mock.emitTerminal(.kill(id: requestID, params: .init(
            sessionId: "s", terminalId: terminalID
        )))
        await validationStarted.wait()

        connectionIsCurrent = false
        await validationCanFinish.open()

        try await waitUntil { mock.terminalResponses[requestID] != nil }
        try await Task.sleep(nanoseconds: 100_000_000)
        guard case .failure(let error)? = mock.terminalResponses[requestID] else {
            Issue.record("expected a superseded terminal/kill request to be cancelled")
            return
        }
        #expect(error.code == -32800)
        #expect(terminal.exitStatus == nil)
    }

    @Test("terminal release is cancelled when its runner is superseded during lease validation")
    func terminalReleaseStopsWhenRunnerIsSupersededDuringLeaseValidation() async throws {
        let validationStarted = AsyncGate()
        let validationCanFinish = AsyncGate()
        var connectionIsCurrent = true
        let (runner, mock) = try makeRunner(
            isConnectionCurrent: { connectionIsCurrent },
            canWrite: { true },
            validateLease: {
                await validationStarted.open()
                await validationCanFinish.wait()
                return true
            }
        )
        runner.start()
        let (replacementRunner, replacementMock) = try makeRunner(session: runner.session)
        replacementRunner.start()
        defer {
            runner.stop()
            replacementRunner.stop()
        }

        guard let terminalID = try await createLongRunningTerminal(
            id: .number(103), using: replacementMock
        ), let terminal = runner.session.terminalHost.terminal(id: terminalID) else { return }

        let requestID = JSONRPCID.number(104)
        mock.emitTerminal(.release(id: requestID, params: .init(
            sessionId: "s", terminalId: terminalID
        )))
        await validationStarted.wait()

        connectionIsCurrent = false
        await validationCanFinish.open()

        try await waitUntil { mock.terminalResponses[requestID] != nil }
        guard case .failure(let error)? = mock.terminalResponses[requestID] else {
            Issue.record("expected a superseded terminal/release request to be cancelled")
            return
        }
        #expect(error.code == -32800)
        #expect(!terminal.released)
    }

    // MARK: - Fix 2 (P2): cancel RPC gated on lease

    @Test("userCancel does not send session/cancel when lease is held by another instance")
    func userCancelSkipsCancelRPCWhenLeaseLost() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-cancel-gate-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let sid = "s"
        try store.upsertSession(.init(id: sid, agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        // Seize the lease for a DIFFERENT instance than the runner's ownerInstanceId.
        let now = Int64(Date().timeIntervalSince1970)
        try store.seizeLease(sessionId: sid, instanceId: "OTHER", pid: Int64(getpid()), now: now)

        let mock = ACPMockClient()
        let session = ACPSession(id: sid, agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: sid,
            worktreePath: FileManager.default.temporaryDirectory.path,
            ownerInstanceId: "ME"
        )
        runner.start()
        defer { runner.stop() }

        // userCancel must return without sending session/cancel.
        await runner.userCancel()

        // No session/cancel must have been sent.
        #expect(!mock.sent.contains { $0.method == "session/cancel" },
                "userCancel must not send session/cancel when the lease is held by another instance")
    }

    @Test("a prompt dropped when its connection is replaced ends its card's loading state")
    func droppedPromptEndsItsCardLoadingState() async throws {
        let validationStarted = AsyncGate()
        let validationCanFinish = AsyncGate()
        var connectionIsCurrent = true
        let (runner, _) = try makeRunner(
            isConnectionCurrent: { connectionIsCurrent },
            canWrite: { true },
            validateLease: {
                await validationStarted.open()
                await validationCanFinish.wait()
                return true
            }
        )
        runner.start()
        defer { runner.stop() }
        let cardID = UUID()
        runner.session.preparingAppAction = .init(id: cardID, status: "Preparing to ship…")

        var finished: Bool?
        runner.sendNow(
            blocks: [.text("Ship it")],
            queuedItemId: nil,
            delegatedSource: .shipCreate(kind: .github, branch: "b", messageID: cardID),
            onPromptFinished: { finished = $0 }
        )
        await validationStarted.wait()
        connectionIsCurrent = false
        await validationCanFinish.open()

        try await waitUntil { runner.session.preparingAppAction == nil }
        #expect(finished == nil)
        #expect(!runner.session.transcript.messages.contains { if case .user = $0 { true } else { false } })
    }

    @Test("userCancel stops before sending cancellation when its runner is superseded during lease validation")
    func userCancelStopsAfterRunnerSupersededDuringLeaseValidation() async throws {
        let validationStarted = AsyncGate()
        let validationCanFinish = AsyncGate()
        var connectionIsCurrent = true
        let (runner, mock) = try makeRunner(
            isConnectionCurrent: { connectionIsCurrent },
            canWrite: { true },
            validateLease: {
                await validationStarted.open()
                await validationCanFinish.wait()
                return true
            }
        )
        runner.start()
        defer { runner.stop() }

        runner.session.transcript.streamingState = .streaming
        let userCancelTask = Task { @MainActor in await runner.userCancel() }
        await validationStarted.wait()

        connectionIsCurrent = false
        runner.stop()
        let created = try runner.session.terminalHost.create(.init(
            sessionId: "s", command: "/bin/sleep", args: ["60"],
            env: nil, cwd: nil, outputByteLimit: nil
        ))
        let terminal = try #require(runner.session.terminalHost.terminal(id: created.terminalId))
        runner.session.transcript.streamingState = .sending

        await validationCanFinish.open()
        await userCancelTask.value
        try await Task.sleep(nanoseconds: 100_000_000)

        #expect(!mock.sent.contains { $0.method == "session/cancel" })
        #expect(runner.session.transcript.streamingState == .sending)
        #expect(terminal.exitStatus == nil)
    }

    @Test("userCancel ignores completion after its runner is superseded during the cancel RPC")
    func userCancelIgnoresCompletionAfterRunnerSupersededDuringCancelRPC() async throws {
        let cancelStarted = AsyncGate()
        let cancelCanFinish = AsyncGate()
        var connectionIsCurrent = true
        let (runner, mock) = try makeRunner(
            isConnectionCurrent: { connectionIsCurrent },
            canWrite: { true },
            validateLease: { true }
        )
        runner.start()
        defer { runner.stop() }

        mock.scriptNotifyAsync(method: "session/cancel") { _ in
            await cancelStarted.open()
            await cancelCanFinish.wait()
        }
        runner.session.transcript.streamingState = .streaming
        let userCancelTask = Task { @MainActor in await runner.userCancel() }
        await cancelStarted.wait()

        connectionIsCurrent = false
        runner.stop()
        let created = try runner.session.terminalHost.create(.init(
            sessionId: "s", command: "/bin/sleep", args: ["60"],
            env: nil, cwd: nil, outputByteLimit: nil
        ))
        let terminal = try #require(runner.session.terminalHost.terminal(id: created.terminalId))
        runner.session.transcript.streamingState = .sending

        await cancelCanFinish.open()
        await userCancelTask.value
        try await Task.sleep(nanoseconds: 100_000_000)

        #expect(mock.sent.contains { $0.method == "session/cancel" })
        #expect(runner.session.transcript.streamingState == .sending)
        #expect(terminal.exitStatus == nil)
    }

    @Test("cancelSubagent stops before notifying when its runner is superseded during lease validation")
    func cancelSubagentStopsAfterRunnerSupersededDuringLeaseValidation() async throws {
        let validationStarted = AsyncGate()
        let validationCanFinish = AsyncGate()
        var connectionIsCurrent = true
        let (runner, mock) = try makeRunner(
            isConnectionCurrent: { connectionIsCurrent },
            canWrite: { true },
            validateLease: {
                await validationStarted.open()
                await validationCanFinish.wait()
                return true
            }
        )
        runner.start()
        defer { runner.stop() }
        runner.applyIncomingUpdateForTesting(.init(
            sessionId: "remote-parent",
            update: .subagentSpawned(.init(
                subagentSessionId: "child-1", capabilities: .cancellable
            ))
        ))

        let cancelTask = Task { @MainActor in
            await runner.cancelSubagent(subagentSessionId: "child-1")
        }
        await validationStarted.wait()

        connectionIsCurrent = false
        runner.stop()
        await validationCanFinish.open()
        await cancelTask.value

        #expect(!mock.sent.contains { $0.method == "session/cancel" })
    }

    /// A turn that settled at its result leaves a child running; the child's
    /// permission (or out-of-turn plan review) parks and is answered without
    /// inventing a turn, and the prompt queued meanwhile drains. A permission
    /// parked before the parent's result outlives the turn ending.
    @Test("a background child's permission settles back to idle once answered",
          arguments: [("ExitPlanMode", false), ("Bash", true)])
    func outOfTurnPermissionRestoresIdle(tool: String, parksBeforeResult: Bool) async throws {
        var completions: [ACPTurnCompletion] = []
        var blockers: [ACPChildBlocker] = []
        let (runner, mock) = try makeRunner(
            onTurnCompleted: { completions.append($0) },
            onPermissionBlocked: { blockers.append($0) })
        runner.turnPublicationTasksForTesting = [:]
        let session = runner.session
        session.agentState = .ready
        session.settlesAtResult = true
        runner.start()
        defer { runner.stop() }
        let options: [ACPPermissionOption] = tool == "ExitPlanMode"
            ? [.init(optionId: "default", name: "Yes", kind: "allow_once"),
               .init(optionId: "plan", name: "No, keep planning", kind: "reject_once")]
            : [.init(optionId: "allow", name: "Allow", kind: "allow_once"),
               .init(optionId: "reject", name: "Reject", kind: "reject_once")]
        let permission = ACPPermissionRequestParams(
            sessionId: "child-1",
            toolCall: .init(toolCallId: "child-call", title: tool, kind: nil, status: nil,
                            content: nil, locations: nil, rawInput: nil, rawOutput: nil),
            options: options)
        let permissionParked = AsyncGate()
        mock.scriptAsync(method: "session/prompt") { _ in
            mock.emit(.init(sessionId: "s", update: .subagentSpawned(.init(subagentSessionId: "child-1"))))
            if parksBeforeResult {
                mock.emitPermission(id: .number(21), params: permission)
                await permissionParked.wait()
            }
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }
        let sent = Task { @MainActor in
            await withCheckedContinuation { continuation in
                runner.send(text: "go", attachments: []) { continuation.resume(returning: $0) }
            }
        }
        if parksBeforeResult {
            try await waitUntil { session.transcript.pendingPermission != nil }
            await permissionParked.open()
        }
        _ = await sent.value
        await runner.waitForTurnPublicationForTesting(promptID: 0)
        try await waitUntil { session.subagentRun("child-1") != nil }

        if parksBeforeResult {
            #expect(completions.count == 1)
        } else {
            #expect(session.transcript.streamingState == .idle)
            mock.emitPermission(id: .number(21), params: permission)
            try await waitUntil { session.transcript.pendingPermission != nil }
        }
        #expect(blockers.count == 1)
        #expect(session.transcript.streamingState == .awaitingPermission)
        runner.send(text: "next", attachments: [])
        try await waitUntil { session.queue.count == 1 }

        await runner.policy.userDecided(
            scopeKey: "tool:\(tool)", optionId: options[0].optionId, decision: .allow, persistScope: nil)

        #expect(session.transcript.streamingState == .idle)
        #expect(runner.activePromptIDForTesting == nil)
        #expect(completions.count == 1)
        try await waitUntil { mock.permissionResponses[.number(21)] != nil }
        #expect(mock.permissionResponses[.number(21)]?.outcome == .selected(optionId: options[0].optionId))
        try await waitUntil { mock.sent.filter { $0.method == "session/prompt" }.count == 2 }
    }

    /// Stop while a child's permission is parked after the turn settled: no
    /// prompt exists, so the root cancel path answers the permission without
    /// completing a turn.
    @Test("Stop with a background child's permission parked cancels it and ends idle")
    func stopWithParkedChildPermission() async throws {
        var completions: [ACPTurnCompletion] = []
        let (runner, mock) = try makeRunner(onTurnCompleted: { completions.append($0) })
        runner.turnPublicationTasksForTesting = [:]
        let session = runner.session
        session.agentState = .ready
        session.settlesAtResult = true
        runner.start()
        defer { runner.stop() }
        mock.scriptAsync(method: "session/prompt") { _ in
            mock.emit(.init(sessionId: "s", update: .subagentSpawned(.init(subagentSessionId: "child-1"))))
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }
        _ = await withCheckedContinuation { continuation in
            runner.send(text: "go", attachments: []) { continuation.resume(returning: $0) }
        }
        await runner.waitForTurnPublicationForTesting(promptID: 0)
        try await waitUntil { session.subagentRun("child-1") != nil }
        mock.emitPermission(id: .number(41), params: .init(
            sessionId: "child-1",
            toolCall: .init(toolCallId: "child-call", title: "Bash", kind: nil, status: nil,
                            content: nil, locations: nil, rawInput: nil, rawOutput: nil),
            options: [.init(optionId: "allow", name: "Allow", kind: "allow_once")]))
        try await waitUntil { session.transcript.pendingPermission != nil }
        let before = completions.count

        await runner.userCancel()

        #expect(mock.sent.contains { $0.method == "session/cancel" })
        try await waitUntil { mock.permissionResponses[.number(41)] != nil }
        #expect(mock.permissionResponses[.number(41)]?.outcome == .cancelled)
        #expect(session.transcript.streamingState == .idle)
        #expect(completions.count == before)
    }

    /// One child's question and another child's permission overlap after the
    /// turn settled. Whatever order they park and are answered in, the state
    /// shows what is still waiting, ends idle, and the queued prompt drains.
    @Test("an out-of-turn child question and permission settle back to idle in any order",
          arguments: [(true, true), (true, false), (false, true), (false, false)])
    func outOfTurnPermissionOverChildQuestionRestoresIdle(questionParksFirst: Bool, questionAnsweredFirst: Bool) async throws {
        let (runner, mock) = try makeRunner()
        runner.turnPublicationTasksForTesting = [:]
        let session = runner.session
        session.agentState = .ready
        session.settlesAtResult = true
        session.remoteSessionId = "remote-parent"
        let coordinator = ACPElicitationCoordinator(
            session: session, client: mock, onInputResolved: { runner.flushQueueIfIdle() })
        coordinator.start()
        runner.start()
        defer {
            coordinator.stop()
            runner.stop()
        }
        mock.scriptAsync(method: "session/prompt") { _ in
            mock.emit(.init(sessionId: "s", update: .subagentSpawned(.init(subagentSessionId: "child-1"))))
            mock.emit(.init(sessionId: "s", update: .subagentSpawned(.init(subagentSessionId: "child-2"))))
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }
        _ = await withCheckedContinuation { continuation in
            runner.send(text: "go", attachments: []) { continuation.resume(returning: $0) }
        }
        await runner.waitForTurnPublicationForTesting(promptID: 0)
        try await waitUntil { session.subagentRun("child-2") != nil }

        func parkQuestion() async throws {
            mock.emitElicitation(id: .number(31), params: try JSONDecoder().decode(
                ACPElicitationRequestParams.self,
                from: Data(#"{"sessionId":"child-1","mode":"form","message":"Pick","requestedSchema":{"type":"object","properties":{"choice":{"type":"string"}}}}"#.utf8)))
            try await waitUntil { !session.transcript.pendingUserInputs.isEmpty }
        }
        func parkPermission() async throws {
            mock.emitPermission(id: .number(32), params: .init(
                sessionId: "child-2",
                toolCall: .init(toolCallId: "child-call", title: "Bash", kind: nil, status: nil,
                                content: nil, locations: nil, rawInput: nil, rawOutput: nil),
                options: [.init(optionId: "allow", name: "Allow", kind: "allow_once")]))
            try await waitUntil { session.transcript.pendingPermission != nil }
        }
        func answerQuestion() throws {
            let question = try #require(session.transcript.pendingUserInputs.first)
            coordinator.respond(to: question.id, action: .submit(["choice": .string("a")]))
        }
        func answerPermission() async {
            await runner.policy.userDecided(scopeKey: "tool:Bash", optionId: "allow", decision: .allow, persistScope: nil)
        }

        if questionParksFirst {
            try await parkQuestion()
            try await parkPermission()
        } else {
            try await parkPermission()
            try await parkQuestion()
        }
        #expect(session.transcript.streamingState == .awaitingPermission)
        runner.send(text: "next", attachments: [])
        try await waitUntil { session.queue.count == 1 }

        if questionAnsweredFirst {
            try answerQuestion()
            #expect(session.transcript.streamingState == .awaitingPermission)
            await answerPermission()
        } else {
            await answerPermission()
            #expect(session.transcript.streamingState == .awaitingInput)
            try answerQuestion()
        }

        #expect(session.transcript.streamingState == .idle)
        try await waitUntil { mock.sent.filter { $0.method == "session/prompt" }.count == 2 }
    }

    /// A Codex async question leaves the idle session sendable: the next
    /// prompt goes out at once and the question stays open beside it.
    @Test("an optional question does not hold the queue")
    func optionalInputDoesNotHoldQueue() async throws {
        let (runner, mock) = try makeRunner()
        let session = runner.session
        session.agentState = .ready
        let coordinator = ACPElicitationCoordinator(
            session: session, client: mock, onInputResolved: { runner.flushQueueIfIdle() })
        coordinator.start()
        runner.start()
        defer {
            coordinator.stop()
            runner.stop()
        }
        mock.script(method: "session/prompt") { _ in Data(#"{"stopReason":"end_turn"}"#.utf8) }
        mock.emitElicitation(id: .number(31), params: try codexAsyncForm())
        try await waitUntil { !session.transcript.pendingUserInputs.isEmpty }
        #expect(session.transcript.streamingState == .idle)
        #expect(session.transcript.pendingUserInputs.count == 1)

        runner.send(text: "next", attachments: [])

        try await waitUntil { mock.sent.contains { $0.method == "session/prompt" } }
        #expect(session.transcript.pendingUserInputs.count == 1)
    }

    /// An optional answer sent after its turn would land in the next one, so
    /// the form goes with the turn it was asked in.
    @Test("an optional form expires with its turn")
    func optionalFormExpiresWithItsTurn() async throws {
        let (runner, mock, coordinator) = try makeRunnerWithQuestions()
        defer {
            coordinator.stop()
            runner.stop()
        }
        let session = runner.session
        let form = try codexAsyncForm()
        let turnCanEnd = AsyncGate()
        mock.scriptAsync(method: "session/prompt") { _ in
            mock.emitElicitation(id: .number(70), params: form)
            await turnCanEnd.wait()
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }
        runner.send(text: "go", attachments: [])
        try await waitUntil { !session.transcript.pendingUserInputs.isEmpty }
        let request = try #require(session.transcript.pendingUserInputs.first)

        await turnCanEnd.open()

        try await waitUntil { mock.elicitationResponses[.number(70)] != nil }
        #expect(mock.elicitationResponses[.number(70)] == .success(.cancel))
        #expect(session.transcript.pendingUserInputs.isEmpty)
        coordinator.respond(to: request.id, action: .submit(["question_1": .string("late")]))
        #expect(mock.elicitationResponses[.number(70)] == .success(.cancel))
    }

    /// A native steer keeps the turn, so its form stays. The fallback ends
    /// the turn and expires the form while the redirect is still in flight,
    /// without dropping the session to idle in between.
    @Test("an optional form follows its turn across a steer", arguments: [true, false])
    func optionalFormAcrossSteer(native: Bool) async throws {
        let (runner, mock, coordinator) = try makeRunnerWithQuestions()
        defer {
            coordinator.stop()
            runner.stop()
        }
        let session = runner.session
        session.supportsSteering = native
        let form = try codexAsyncForm()
        let first = AsyncGate()
        let second = AsyncGate()
        var entered = 0
        mock.scriptAsync(method: "session/prompt") { _ in
            let call = await MainActor.run {
                entered += 1
                return entered
            }
            if call == 1 { mock.emitElicitation(id: .number(80), params: form) }
            await (call == 1 ? first : second).wait()
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }
        mock.script(method: "_session/steering") { _ in Data(#"{"outcome":"injected"}"#.utf8) }
        runner.send(text: "go", attachments: [])
        try await waitUntil {
            !session.transcript.pendingUserInputs.isEmpty && session.transcript.streamingState == .streaming
        }

        runner.steer(blocks: [.text("instead")])

        if native {
            try await waitUntil { mock.sent.contains { $0.method == "_session/steering" } }
            #expect(mock.elicitationResponses[.number(80)] == nil)
            #expect(session.transcript.pendingUserInputs.count == 1)
        } else {
            #expect(mock.elicitationResponses[.number(80)] == .success(.cancel))
            #expect(session.transcript.pendingUserInputs.isEmpty)
            #expect(session.transcript.streamingState != .idle)
        }
        await first.open()
        await second.open()
    }

    enum MidTurnHistoryRow: CaseIterable, Sendable { case questionAnswer, outcomeCard }

    @Test("resolved questions and outcome cards follow buffered output, split the running message and survive hydration",
          arguments: MidTurnHistoryRow.allCases)
    func historyRowFollowsBufferedOutputAndSurvivesHydration(row: MidTurnHistoryRow) async throws {
        let (runner, mock) = try makeRunner(incomingUpdateCoalesceNanos: 60_000_000_000)
        defer { runner.stop() }
        runner.start()
        runner.session.transcript.streamingState = .streaming
        runner.session.foregroundTurnActive = { true }
        mock.emit(.init(sessionId: "s", update: agentChunk("Before the row", id: "m1")))
        try await waitUntil { runner.pendingIncomingUpdateCountForTesting == 1 }
        let expected: ACPMessage
        switch row {
        case .questionAnswer:
            let request = ACPUserInputRequest.cursor(.init(id: .number(1), params: .stub(title: "Choose")))
            let answer = ACPAnsweredQuestion(request: request, action: .submit(["q1": .string("o1")]))
            runner.recordQuestionAnswer(answer)
            expected = .questionAnswer(answer)
        case .outcomeCard:
            let card = ACPOutcomeCard(card: ACPPromptCard(origin: .merged, title: "GitHub #7 · Fix login"), text: "Merged")
            #expect(runner.appendAndPersistOutcomeCard(card))
            expected = .outcomeCard(card)
        }

        #expect(runner.session.transcript.messages.map(\.kind) == ["agent", "system"])
        #expect(runner.session.transcript.messages.last == expected)
        runner.applyIncomingUpdateForTesting(.init(sessionId: "s", update: agentChunk("After the row", id: "m1")))
        #expect(runner.session.transcript.messages.map(\.kind) == ["agent", "system", "agent"])
        await runner.flushPersistence()
        let hydrated = try await runner.persistence.hydrate(sessionId: "s")
        let restored = hydrated.wireMessages.map { $0.toMessage() }
        #expect(restored.map(\.kind) == ["agent", "system", "agent"])
        try #require(restored.count == 3)
        #expect(restored[1] == expected)
        let text = restored.compactMap { message -> String? in
            if case .agent(_, _, let buffer) = message { return buffer.value }
            return nil
        }
        #expect(text == ["Before the row", "After the row"])
    }

    /// An answered optional question is recorded the way the adapter replays
    /// it: a user row that is not a new prompt, so the title stays. During a
    /// turn it splits the agent's running message like a native steer; at
    /// idle there is nothing to split, so a restored session's late-replay
    /// guard stays closed and the finished turn's rows stay untouched. A
    /// session parked on a blocking wait with no foreground turn is not live.
    @Test("an optional answer row splits only a running agent message", arguments: [
        ACPSession.StreamingState.streaming, .idle, .awaitingInput,
    ])
    func optionalAnswerRowSplitsStream(state: ACPSession.StreamingState) async throws {
        let streaming = state == .streaming
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: ACPMockClient()),
            store: store,
            sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path
        )
        _ = session.recordUserPrompt(text: "go", attachments: [])
        runner.persistFromIndex(0)
        // A prompt would claim a placeholder title; the answer must not.
        session.titleSource = .placeholder
        let title = session.title
        session.transcript.streamingState = .streaming
        func chunk(_ text: String) {
            runner.applyIncomingUpdateForTesting(.init(sessionId: "s", update: .agentMessageChunk(.init(
                messageId: "m1", content: .text(text)))))
        }

        chunk("Before")
        if streaming {
            session.foregroundTurnActive = { true }
        } else {
            // The turn ended (or parked with no foreground turn), and a
            // restored session's replay closed the guard.
            session.transcript.streamingState = state
            session.allowsStreamingBoundaryCrossing = false
        }
        runner.recordOptionalAnswer("> Q\n\nA")
        if streaming { chunk(" after") }

        func timeline(_ messages: [ACPMessage]) -> [String] {
            messages.compactMap {
                switch $0 {
                case .user(_, _, let text, _, _, _): "user:\(text)"
                case .agent(_, _, let text): "agent:\(text.value)"
                default: nil
                }
            }
        }
        let expected = ["user:go", "agent:Before", "user:> Q\n\nA"] + (streaming ? ["agent: after"] : [])
        #expect(timeline(session.transcript.messages) == expected)
        #expect(session.title == title)
        #expect(session.allowsStreamingBoundaryCrossing == streaming)
        await runner.flushPersistence()
        let restored = try store.loadMessages(sessionId: "s").map {
            try ACPMessageCodec.decode(kind: $0.kind, payload: $0.payload)
        }
        #expect(timeline(restored) == expected)
        if !streaming {
            let finished = restored.compactMap { message -> StreamingText? in
                if case .agent(_, _, let text) = message { return text }
                return nil
            }
            #expect(finished.count == 1)
            #expect(finished.allSatisfy { $0.metadata == nil })
        }
    }

    /// A started runner with a started question coordinator wired the way
    /// the manager wires them.
    private func makeRunnerWithQuestions() throws -> (ACPSessionRunner, ACPMockClient, ACPElicitationCoordinator) {
        var coordinator: ACPElicitationCoordinator?
        let (runner, mock) = try makeRunner(
            onCancelRequest: { coordinator?.cancelRequest(id: $0) ?? false },
            onUnclaimedCancelRequest: { coordinator?.rememberWithdrawn(id: $0) },
            onForegroundPromptEnded: { coordinator?.foregroundPromptEnded($0) })
        runner.session.agentState = .ready
        let wired = ACPElicitationCoordinator(session: runner.session, client: mock)
        coordinator = wired
        wired.start()
        runner.start()
        return (runner, mock, wired)
    }

    private func codexAsyncForm() throws -> ACPElicitationRequestParams {
        try JSONDecoder().decode(
            ACPElicitationRequestParams.self,
            from: Data(codexAsyncFormJSON(meta: #"{"codex":{"delivery":"async"}}"#).utf8))
    }

    /// Older brokers report awaiting input for a background child's request
    /// after the parent settled; only an unanswered prompt makes that a turn,
    /// unless the adapter does not settle at result (a steering turn held for
    /// recovery).
    @Test("a broker turn counts as foreground only while it really runs", arguments: [
        // broker state, prompt in flight, settles, foreground
        (ACPBrokerTurnState.awaitingInput, false, true, false),
        (.awaitingInput, true, true, true),
        (.awaitingInput, false, false, true),
        (.streaming, false, true, true),
        (.completed, false, true, false),
    ])
    func brokerForegroundTurn(turnState: ACPBrokerTurnState, promptInFlight: Bool, settles: Bool,
                              expected: Bool) async throws {
        let prompt = ACPBrokerOperationSnapshot(
            operationKey: .init(rawValue: "prompt"), adapterRequestId: .init(rawValue: 1),
            method: "session/prompt", terminalOutcome: nil)
        let broker = ACPBrokerClient(
            service: ForkSourceBrokerService(
                remoteSessionID: "remote", turnState: turnState, operations: promptInFlight ? [prompt] : []),
            brokerId: ACPBrokerID(rawValue: "broker-1"), sessionId: "s", command: "mock", args: [],
            cwd: "/tmp/wt", env: [:], operationKeyPrefix: "op")
        _ = try await broker.start()
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt", title: "t")
        session.settlesAtResult = settles
        let store = try ACPSessionStore(
            path: FileManager.default.temporaryDirectory.appendingPathComponent("rn-\(UUID()).sqlite").path)
        let runner = ACPSessionRunner(
            session: session, connection: ACPConnection(client: broker), store: store,
            sessionId: "s", worktreePath: FileManager.default.temporaryDirectory.path)

        withExtendedLifetime(runner) {
            #expect(session.foregroundTurnActive() == expected)
        }
        await broker.shutdown()
    }

    /// The adapter's autonomous follow-up cycle, announced as a root-owned `turn` async task.
    private func followUpCycle(_ kind: String, state: String, canStop: Bool? = nil) -> ACPSessionUpdateParams {
        var update = ACPAsyncTaskUpdate(
            sessionUpdate: kind, asyncTaskId: "cycle", name: "Follow-up", state: state, canStop: canStop)
        update.taskType = "turn"
        return .init(sessionId: "s", update: .asyncTask(update))
    }

    private func usageUpdate(_ amount: Double) -> ACPSessionUpdateParams {
        .init(sessionId: "s", update: .usageUpdate(.init(used: 1, size: 10, cost: .init(amount: amount, currency: "USD"))))
    }

    /// A settling session whose prompts answer `end_turn`, the second only once `second` opens.
    private func makeSettlingRunner(
        onTurnCompleted: ((ACPTurnCompletion) -> Void)? = nil,
        onTurnUsage: ((ACPTurnCompletion) -> Void)? = nil,
        second: AsyncGate = AsyncGate(),
        usageWaitSleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        incomingUpdateCoalesceNanos: UInt64 = 16_000_000,
        pluginContext: (@MainActor (_ sessionID: String) async -> [String])? = nil,
        duringPrompt: @escaping @MainActor (_ call: Int, _ mock: ACPMockClient) -> Void = { _, _ in }
    ) throws -> (ACPSessionRunner, ACPMockClient, () -> Int) {
        let (runner, mock) = try makeRunner(
            onTurnCompleted: onTurnCompleted, onTurnUsage: onTurnUsage, pluginContext: pluginContext,
            incomingUpdateCoalesceNanos: incomingUpdateCoalesceNanos, usageWaitSleep: usageWaitSleep)
        runner.turnPublicationTasksForTesting = [:]
        runner.session.agentState = .ready
        runner.session.settlesAtResult = true
        var prompts = 0
        mock.scriptAsync(method: "session/prompt") { _ in
            let call = await MainActor.run {
                prompts += 1
                duringPrompt(prompts, mock)
                return prompts
            }
            if call == 2 { await second.wait() }
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }
        return (runner, mock, { prompts })
    }

    /// A turn that settled at its result leaves its child running: the child's later output lands in its own
    /// transcript, background work shows until the child ends, and no second turn is reported. The turn reports
    /// only once the updates sent before its result are applied, so a spawn still coalescing then already shows.
    @Test func childSurvivesParentResult() async throws {
        var completions: [ACPTurnCompletion] = []
        var workingAtCompletion: [Bool] = []
        var observed: ACPSession?
        let (runner, mock, _) = try makeSettlingRunner(
            onTurnCompleted: {
                completions.append($0)
                workingAtCompletion.append(observed?.activity.backgroundWorking == true)
            },
            incomingUpdateCoalesceNanos: 100_000_000,
            duringPrompt: { _, mock in
                mock.emit(.init(sessionId: "s", update: .subagentSpawned(.init(subagentSessionId: "child-1"))))
            })
        let session = runner.session
        observed = session
        runner.start()
        defer { runner.stop() }
        _ = await withCheckedContinuation { continuation in
            runner.send(text: "go", attachments: []) { continuation.resume(returning: $0) }
        }
        await runner.waitForTurnPublicationForTesting(promptID: 0)
        try await waitUntil { session.subagentRun("child-1") != nil && completions.count == 1 }
        #expect(session.activity == .init(foreground: .idle, backgroundWorking: true))
        #expect(workingAtCompletion == [true])

        mock.emit(.init(sessionId: "child-1", update: .agentMessageChunk(.text("still digging"))))
        mock.emit(.init(sessionId: "s", update: .subagentStateUpdate(.init(subagentSessionId: "child-1", state: .completed))))
        try await waitUntil { !session.activity.backgroundWorking }
        #expect(session.subagentRun("child-1")?.messages.count == 1)
        #expect(session.transcript.streamingState == .idle)
        #expect(completions.count == 1)
    }

    /// A prompt sent while an autonomous cycle runs takes it over: the cycle finishing and its cost arriving leave
    /// the prompt in charge, and only the prompt's own result completes its turn.
    @Test func promptDuringFollowUpKeepsOwnership() async throws {
        var completions: [ACPTurnCompletion] = []
        var usage: [ACPTurnCompletion] = []
        let second = AsyncGate()
        let (runner, mock, prompts) = try makeSettlingRunner(
            onTurnCompleted: { completions.append($0) }, onTurnUsage: { usage.append($0) }, second: second)
        let session = runner.session
        runner.start()
        defer { runner.stop() }
        _ = await withCheckedContinuation { continuation in
            runner.send(text: "first", attachments: []) { continuation.resume(returning: $0) }
        }
        await runner.waitForTurnPublicationForTesting(promptID: 0)
        mock.emit(followUpCycle("async_task_spawned", state: "running"))
        try await waitUntil { session.activity.backgroundWorking }

        session.enqueue(blocks: [.text("second")])
        runner.flushQueueIfIdle()
        try await waitUntil { prompts() == 2 && session.transcript.streamingState == .streaming }
        mock.emit(followUpCycle("async_task_state_update", state: "completed"))
        mock.emit(usageUpdate(2.0))
        try await waitUntil { !session.activity.backgroundWorking && runner.pendingIncomingUpdateCountForTesting == 0 }
        #expect(runner.activePromptIDForTesting == 1)
        #expect(session.transcript.streamingState == .streaming)
        #expect(session.queue.first?.status == .sending)
        #expect(completions.count == 1)
        let secondStartedAt = try #require(session.queue.first?.turnStartedAt)

        await second.open()
        try await waitUntil { completions.count == 2 }
        #expect(completions.last?.startedAt == secondStartedAt)
        #expect(await completions.last?.cost?.resolve() == .init(amount: 2.0, currency: "USD"))
        // The cycle the prompt took over is no background usage of its own.
        try await waitUntil { usage.count == 2 }
        #expect(usage.map(\.background) == [false, false])
    }

    /// A prompt that took a cycle over and is then stopped keeps the cycle's spend: the cycle ending after the stop
    /// is no background usage, and the stopped prompt's row gets the cost once its result comes.
    @Test func aStoppedTakeoverKeepsTheCyclesSpend() async throws {
        var usage: [ACPTurnCompletion] = []
        let second = AsyncGate()
        let never = AsyncGate()
        let (runner, mock, prompts) = try makeSettlingRunner(
            onTurnUsage: { usage.append($0) }, second: second, usageWaitSleep: { _ in await never.wait() })
        let session = runner.session
        runner.start()
        defer { runner.stop() }
        _ = await withCheckedContinuation { continuation in
            runner.send(text: "first", attachments: []) { continuation.resume(returning: $0) }
        }
        await runner.waitForTurnPublicationForTesting(promptID: 0)
        try await waitUntil { usage.count == 1 }
        mock.emit(followUpCycle("async_task_spawned", state: "running"))
        try await waitUntil { session.activity.backgroundWorking }
        session.enqueue(blocks: [.text("second")])
        runner.flushQueueIfIdle()
        try await waitUntil { prompts() == 2 && session.transcript.streamingState == .streaming }

        await runner.userCancel()
        mock.emit(followUpCycle("async_task_state_update", state: "failed"))
        mock.emit(usageUpdate(2.0))
        try await waitUntil { !session.activity.backgroundWorking }
        await second.open()
        try await waitUntil { usage.count == 2 }
        #expect(usage.map(\.background) == [false, false])
        #expect(await usage.last?.cost?.resolve() == .init(amount: 2.0, currency: "USD"))
    }

    /// The cost of an autonomous cycle, sent after its task finished, is reported as a background usage row of its
    /// own, never charged to the prompt before or after it, whether the cycle ended on its own or was stopped, even
    /// when Stop's reply is applied before the cycle's own stopped notice, or the cycle ends while the next prompt
    /// still prepares. An adapter that does not settle at its result has no such cycles: its prompts keep every cost.
    @Test(arguments: [
        (true, "completed"), (true, "stopped"), (true, "stopped locally"), (true, "completed in preflight"),
        (false, "completed"),
    ])
    func autonomousUsageIsReportedApart(settles: Bool, cycleEnd: String) async throws {
        var usage: [ACPTurnCompletion] = []
        var completions: [ACPTurnCompletion] = []
        let second = AsyncGate()
        await second.open()
        let preflight = AsyncGate()
        if cycleEnd != "completed in preflight" { await preflight.open() }
        var contextCalls = 0
        let (runner, mock, _) = try makeSettlingRunner(
            onTurnCompleted: { completions.append($0) }, onTurnUsage: { usage.append($0) }, second: second,
            pluginContext: { _ in
                contextCalls += 1
                if contextCalls == 2 { await preflight.wait() }
                return []
            },
            duringPrompt: { call, mock in mock.emit(self.usageUpdate(call == 1 ? 1.0 : 3.5)) })
        runner.session.settlesAtResult = settles
        runner.start()
        defer { runner.stop() }
        _ = await withCheckedContinuation { continuation in
            runner.send(text: "first", attachments: []) { continuation.resume(returning: $0) }
        }
        await runner.waitForTurnPublicationForTesting(promptID: 0)
        try await waitUntil { usage.count == 1 }

        if cycleEnd == "stopped locally" {
            runner.session.backgroundTaskStopSupported = true
            mock.script(method: "_session/async_task/stop") { _ in Data(#"{"stopped":true}"#.utf8) }
            mock.emit(followUpCycle("async_task_spawned", state: "running", canStop: true))
            try await waitUntil { runner.session.activity.backgroundWorking }
            #expect(await runner.stopBackgroundTask(id: runner.session.backgroundTasks[0].id))
            mock.emit(followUpCycle("async_task_state_update", state: "stopped"))
        } else if cycleEnd == "completed in preflight" {
            mock.emit(followUpCycle("async_task_spawned", state: "running"))
            try await waitUntil { runner.session.activity.backgroundWorking }
            runner.send(text: "second", attachments: []) { _ in }
            try await waitUntil { contextCalls == 2 }
            mock.emit(followUpCycle("async_task_state_update", state: "completed"))
        } else {
            mock.emit(followUpCycle("async_task_spawned", state: "running"))
            mock.emit(followUpCycle("async_task_state_update", state: cycleEnd))
        }
        mock.emit(usageUpdate(3.0))
        if settles {
            try await waitUntil { usage.count == 2 }
            #expect(usage.last?.result == .completed)
            #expect(await usage.last?.cost?.resolve() == .init(amount: 3.0, currency: "USD"))
        } else {
            try await waitUntil { runner.session.backgroundTasks.first?.state == cycleEnd }
        }
        #expect(completions.count == 1)

        if cycleEnd == "completed in preflight" {
            await preflight.open()
        } else {
            _ = await withCheckedContinuation { continuation in
                runner.send(text: "second", attachments: []) { continuation.resume(returning: $0) }
            }
        }
        try await waitUntil { usage.count == (settles ? 3 : 2) }
        #expect(usage.map(\.background) == (settles ? [false, true, false] : [false, false]))
        #expect(await usage.last?.cost?.resolve() == .init(amount: 3.5, currency: "USD"))
    }

    /// After a reattach's replay ends, an autonomous cycle's text is live output even when it repeats part of an
    /// earlier message: a new agent row, not a held replay candidate. A late replayed start of a cycle already known,
    /// or an adapter that does not settle at its result, keeps such text held.
    @Test(arguments: [
        // settles, cycle known before the replay, new row
        (true, false, true),
        (true, true, false),
        (false, false, false),
    ])
    func autonomousTextShowsAfterReplay(settles: Bool, known: Bool, showsRow: Bool) async throws {
        let (runner, _) = try makeRunner()
        defer { runner.stop() }
        let session = runner.session
        session.agentState = .ready
        session.settlesAtResult = settles
        if known { runner.applyIncomingUpdateForTesting(followUpCycle("async_task_spawned", state: "running")) }
        func chunk(_ messageId: String, _ text: String) -> ACPSessionUpdateParams {
            .init(sessionId: "s", update: .agentMessageChunk(.init(messageId: messageId, content: .text(text))))
        }
        session.apply(chunk("earlier", "Checking the build again").update)
        // The replay is the one update after any applied above.
        let replayEnd = known ? 2 : 1
        runner.suppressLoadReplay(throughYieldedUpdateCount: replayEnd)
        runner.applyIncomingUpdateForTesting(chunk("earlier", "Checking the build again"))
        runner.finishSuppressingLoadReplay(throughYieldedUpdateCount: replayEnd)

        runner.applyIncomingUpdateForTesting(followUpCycle("async_task_spawned", state: "running"))
        runner.applyIncomingUpdateForTesting(chunk("cycle", "the build"))

        #expect(session.transcript.messages.count == (showsRow ? 3 : 2))
        guard showsRow else { return }
        guard case .agent(_, _, let text) = session.transcript.messages.last else {
            Issue.record("The cycle's text did not get a row")
            return
        }
        #expect(text.value == "the build")
    }

    @Test("persistSessionRow skipped when lease is held by another instance")
    func persistSessionRowSkippedWhenLeaseHeldByOther() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-session-row-lease-lost-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let sid = "s"
        let seedTitle = "original-title"
        try store.upsertSession(.init(id: sid, agentId: "claude", title: seedTitle,
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        // Seize the lease for a DIFFERENT instance.
        let now = Int64(Date().timeIntervalSince1970)
        try store.seizeLease(sessionId: sid, instanceId: "OTHER", pid: Int64(getpid()), now: now)

        let mock = ACPMockClient()
        let session = ACPSession(id: sid, agentId: "claude", worktreeId: "wt", title: seedTitle)
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: sid,
            worktreePath: FileManager.default.temporaryDirectory.path,
            ownerInstanceId: "ME"
        )

        // Mutate the in-memory title and attempt to flush it to the store.
        session.title = "new-title-should-not-land"
        runner.persistSessionRow()

        // The stored row must still have the original title.
        let row = try store.loadSession(id: sid)
        #expect(row?.title == seedTitle)
    }

    @Test("persistSessionRow reports failure when fence rejects queued write")
    func persistSessionRowReportsFenceRejection() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-session-row-fence-rejected-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let sid = "s"
        try store.upsertSession(.init(id: sid, agentId: "claude", title: "original",
            currentModel: "old", currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        try store.seizeLease(
            sessionId: sid,
            instanceId: "ME",
            pid: Int64(getpid()),
            now: Int64(Date().timeIntervalSince1970),
            leaseToken: "new"
        )

        let mock = ACPMockClient()
        let session = ACPSession(id: sid, agentId: "claude", worktreeId: "wt", title: "original")
        session.currentModel = "new"
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: sid,
            worktreePath: FileManager.default.temporaryDirectory.path,
            ownerInstanceId: "ME",
            canWrite: { true },
            leaseFenceProvider: {
                ACPSessionLeaseFence(sessionId: sid, ownerInstance: "ME", token: "old")
            }
        )

        var persisted = true
        runner.persistSessionRow { persisted = $0 }
        await runner.flushPersistence()

        #expect(persisted == false)
        #expect(try store.loadSession(id: sid)?.currentModel == "old")
    }

    @Test("generated prompt title does not overwrite stored manual title")
    func generatedPromptTitleDoesNotOverwriteStoredManualTitle() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-generated-title-preserve-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let sid = "s"
        try store.upsertSession(.init(id: sid, agentId: "claude", title: "Remote Title",
            titleSource: .manual,
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))

        let mock = ACPMockClient()
        mock.script(method: "session/prompt") { _ in Data(#"{"stopReason":"end_turn"}"#.utf8) }
        let session = ACPSession(id: sid, agentId: "claude", worktreeId: "wt", title: "New session")
        let runner = ACPSessionRunner(
            session: session,
            connection: ACPConnection(client: mock),
            store: store,
            sessionId: sid,
            worktreePath: FileManager.default.temporaryDirectory.path
        )

        let succeeded = await withCheckedContinuation { continuation in
            runner.send(text: "Generated from stale writer", attachments: []) { succeeded in
                continuation.resume(returning: succeeded)
            }
        }

        #expect(succeeded)
        await runner.flushPersistence()
        let row = try #require(try store.loadSession(id: sid))
        #expect(row.title == "Remote Title")
        #expect(row.titleSource == .manual)
        #expect(session.title == "Remote Title")
        #expect(session.titleSource == .manual)
    }

    @Test("first prompt prepends pending MCP preamble wire-only once and clears it")
    func firstPromptPrependsPreamble() async throws {
        let (runner, mock) = try makeRunner()
        runner.session.pendingMCPPreamble = "<alas-workspace-context>ctx</alas-workspace-context>"
        mock.script(method: "session/prompt") { _ in Data(#"{"stopReason":"end_turn"}"#.utf8) }

        let ok = await withCheckedContinuation { c in
            runner.send(text: "hello", attachments: []) { c.resume(returning: $0) }
        }
        #expect(ok == true)

        let params = try #require(
            mock.sent.first { $0.method == "session/prompt" }?.params as? ACPSessionPromptParams)
        #expect(params.prompt.count == 2)
        guard case let .text(first) = params.prompt[0] else {
            Issue.record("expected leading text block")
            return
        }
        #expect(first == "<alas-workspace-context>ctx</alas-workspace-context>")
        guard case let .text(second) = params.prompt[1] else {
            Issue.record("expected user text block")
            return
        }
        #expect(second == "hello")

        // Cleared + marked sent; transcript shows only the typed text.
        #expect(runner.session.pendingMCPPreamble == nil)
        #expect(runner.session.mcpPreambleSent == true)
        #expect(runner.session.transcript.messages.contains {
            if case .user(_, _, let text, _, _, _) = $0 {
                return text.contains("alas-workspace-context")
            }
            return false
        } == false)

        // The next prompt goes out without the preamble.
        _ = await withCheckedContinuation { c in
            runner.send(text: "again", attachments: []) { c.resume(returning: $0) }
        }
        let prompts = mock.sent.filter { $0.method == "session/prompt" }
            .compactMap { $0.params as? ACPSessionPromptParams }
        #expect(prompts.count == 2)
        #expect(prompts.last?.prompt.count == 1)
    }

    @Test("failed prompt keeps the MCP preamble pending")
    func failedPromptKeepsPreamblePending() async throws {
        let (runner, _) = try makeRunner() // no session/prompt script → send fails
        runner.session.pendingMCPPreamble = "<ctx>"

        let ok = await withCheckedContinuation { c in
            runner.send(text: "hello", attachments: []) { c.resume(returning: $0) }
        }
        #expect(ok == false)
        #expect(runner.session.pendingMCPPreamble == "<ctx>")
        #expect(runner.session.mcpPreambleSent == false)
    }

    private func makeLocalTitleRunner(
        generate: @escaping @Sendable (String) async -> String?,
        onTitle: @escaping (String) -> Void = { _ in },
        enabled: @escaping @MainActor () -> Bool = { true }
    ) throws -> (ACPSessionRunner, ACPMockClient, ACPSessionStore) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-local-title-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(
            id: "s", agentId: "claude", title: "New session", titleSource: .placeholder,
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 1, updatedAt: 1, lastOpenedAt: 1, archived: false
        ))
        let mock = ACPMockClient()
        mock.script(method: "session/prompt") { _ in Data(#"{"stopReason":"end_turn"}"#.utf8) }
        let session = ACPSession(id: "s", agentId: "claude", worktreeId: "wt",
                                 title: "New session", titleSource: .placeholder)
        session.agentState = .ready
        let runner = ACPSessionRunner(
            session: session, connection: ACPConnection(client: mock),
            store: store, sessionId: "s",
            worktreePath: FileManager.default.temporaryDirectory.path,
            onSessionTitleUpdated: onTitle,
            localTitlesEnabled: enabled,
            localTitleGenerator: generate
        )
        return (runner, mock, store)
    }

    private func waitUntil(
        timeoutNanoseconds: UInt64 = 1_000_000_000,
        _ condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while !condition() {
            if DispatchTime.now().uptimeNanoseconds >= deadline { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(condition())
    }

    @Test("runner exposes no blocked permission key when nothing is parked")
    func noBlockedPermissionKeyWhenIdle() throws {
        let (runner, _) = try makeRunner()
        #expect(runner.blockedPermissionRequestKey == nil)
    }
}

private final class PermissionOrderingClient: ACPClient {
    private let updatesCont: AsyncStream<ACPSessionUpdateParams>.Continuation
    private let permissionsCont: AsyncStream<(id: JSONRPCID, params: ACPPermissionRequestParams)>.Continuation
    private let updateCountLock = NSLock()
    private var _yieldedUpdateCount = 0
    private(set) var permissionResponses: [JSONRPCID: ACPPermissionResponse] = [:]

    let incomingUpdates: AsyncStream<ACPSessionUpdateParams>
    let permissionRequests: AsyncStream<(id: JSONRPCID, params: ACPPermissionRequestParams)>
    let fileRequests = AsyncStream<ACPFileRequest> { $0.finish() }
    let terminalRequests = AsyncStream<ACPTerminalRequest> { $0.finish() }
    let questionRequests = AsyncStream<ACPQuestionRequest> { $0.finish() }

    var yieldedUpdateCount: Int {
        updateCountLock.lock()
        defer { updateCountLock.unlock() }
        return _yieldedUpdateCount
    }

    init() {
        var updatesCont: AsyncStream<ACPSessionUpdateParams>.Continuation!
        incomingUpdates = AsyncStream { updatesCont = $0 }
        self.updatesCont = updatesCont

        var permissionsCont: AsyncStream<(id: JSONRPCID, params: ACPPermissionRequestParams)>.Continuation!
        permissionRequests = AsyncStream { permissionsCont = $0 }
        self.permissionsCont = permissionsCont
    }

    func emit(_ update: ACPSessionUpdate) {
        updateCountLock.lock()
        _yieldedUpdateCount += 1
        updateCountLock.unlock()
        updatesCont.yield(.init(sessionId: "s", update: update))
    }

    func emitPermission(metadata: AnyCodable? = nil, optionMetadata: AnyCodable? = nil) {
        let params = ACPPermissionRequestParams(
            sessionId: "s",
            toolCall: .init(
                toolCallId: "tc-permission",
                title: "Run command",
                kind: "execute",
                status: "pending",
                content: nil,
                locations: nil,
                rawInput: nil,
                rawOutput: nil
            ),
            options: [
                .init(optionId: "allow", name: "Allow", kind: "allow_once", metadata: optionMetadata),
                .init(optionId: "reject", name: "Reject", kind: "reject_once")
            ],
            metadata: metadata
        )
        permissionsCont.yield((id: .number(11), params: params))
    }

    func send(_ request: ACPRequest) async throws -> ACPResponse {
        throw ACPClientError.noScript(method: request.method)
    }

    func notify(_ request: ACPRequest) async throws {}
    func respondToPermission(id: JSONRPCID, response: ACPPermissionResponse) {
        permissionResponses[id] = response
    }
    func respondToFileRequest(id: JSONRPCID, result: Result<Data, JSONRPCError>) {}
    func respondToTerminalRequest(id: JSONRPCID, result: Result<Data, JSONRPCError>) {}
    func respondToQuestion(id: JSONRPCID, response: ACPQuestionResponse) {}

    func shutdown() async {
        updatesCont.finish()
        permissionsCont.finish()
    }
}

private final class BoundaryRaceClient: ACPClient, @unchecked Sendable {
    private let updatesCont: AsyncStream<ACPSessionUpdateParams>.Continuation
    private let updateCountLock = NSLock()
    private var _yieldedUpdateCount = 0
    private var promptCount = 0
    private var secondPromptGate: AsyncGate?
    private(set) var sent: [ACPRequest] = []

    let incomingUpdates: AsyncStream<ACPSessionUpdateParams>
    let permissionRequests = AsyncStream<(id: JSONRPCID, params: ACPPermissionRequestParams)> { $0.finish() }
    let fileRequests = AsyncStream<ACPFileRequest> { $0.finish() }
    let terminalRequests = AsyncStream<ACPTerminalRequest> { $0.finish() }
    let questionRequests = AsyncStream<ACPQuestionRequest> { $0.finish() }

    var yieldedUpdateCount: Int {
        updateCountLock.lock()
        defer { updateCountLock.unlock() }
        return _yieldedUpdateCount
    }

    init() {
        var updatesCont: AsyncStream<ACPSessionUpdateParams>.Continuation!
        incomingUpdates = AsyncStream { updatesCont = $0 }
        self.updatesCont = updatesCont
    }

    func send(_ request: ACPRequest) async throws -> ACPResponse {
        sent.append(request)
        guard request.method == "session/prompt" else {
            throw ACPClientError.noScript(method: request.method)
        }
        let (currentPromptCount, secondPromptGate) = updateCountLock.withLock { () -> (Int, AsyncGate?) in
            promptCount += 1
            _yieldedUpdateCount += 2
            return (promptCount, self.secondPromptGate)
        }
        updatesCont.yield(.init(sessionId: "s", update: .agentMessageChunk(.text("first"))))
        if currentPromptCount == 2 {
            await secondPromptGate?.wait()
        }
        return ACPResponse(body: Data(#"{"stopReason":"end_turn"}"#.utf8))
    }

    func notify(_ request: ACPRequest) async throws {
        sent.append(request)
    }

    func emitReserved(_ update: ACPSessionUpdate) {
        updatesCont.yield(.init(sessionId: "s", update: update))
    }

    func emitFresh(_ update: ACPSessionUpdate) {
        updateCountLock.lock()
        _yieldedUpdateCount += 1
        updateCountLock.unlock()
        updatesCont.yield(.init(sessionId: "s", update: update))
    }

    func holdSecondPrompt(until gate: AsyncGate) {
        updateCountLock.lock()
        secondPromptGate = gate
        updateCountLock.unlock()
    }

    func respondToPermission(id: JSONRPCID, response: ACPPermissionResponse) {}
    func respondToFileRequest(id: JSONRPCID, result: Result<Data, JSONRPCError>) {}
    func respondToTerminalRequest(id: JSONRPCID, result: Result<Data, JSONRPCError>) {}
    func respondToQuestion(id: JSONRPCID, response: ACPQuestionResponse) {}

    func shutdown() async {
        updatesCont.finish()
    }
}

private final class StreamingBatchACPClient: ACPClient {
    private let updatesCont: AsyncStream<ACPSessionUpdateParams>.Continuation
    private let chunksEmitted = AsyncGate()
    private let promptCanFinish = AsyncGate()
    private let chunkAcknowledgementRecorder: DurableAcknowledgementRecorder?

    let incomingUpdates: AsyncStream<ACPSessionUpdateParams>
    let permissionRequests = AsyncStream<(id: JSONRPCID, params: ACPPermissionRequestParams)> { $0.finish() }
    let fileRequests = AsyncStream<ACPFileRequest> { $0.finish() }
    let terminalRequests = AsyncStream<ACPTerminalRequest> { $0.finish() }
    let questionRequests = AsyncStream<ACPQuestionRequest> { $0.finish() }
    var yieldedUpdateCount: Int { 2 }

    init(chunkAcknowledgementRecorder: DurableAcknowledgementRecorder? = nil) {
        self.chunkAcknowledgementRecorder = chunkAcknowledgementRecorder
        var updatesCont: AsyncStream<ACPSessionUpdateParams>.Continuation!
        incomingUpdates = AsyncStream { updatesCont = $0 }
        self.updatesCont = updatesCont
    }

    private func chunkAcknowledgement() -> ACPDurableConsumptionAcknowledgement? {
        guard let chunkAcknowledgementRecorder else { return nil }
        return { chunkAcknowledgementRecorder.record() }
    }

    func send(_ request: ACPRequest) async throws -> ACPResponse {
        guard request.method == "session/prompt" else {
            throw ACPClientError.noScript(method: request.method)
        }
        updatesCont.yield(.init(
            sessionId: "s",
            update: .agentMessageChunk(.text("hello ")),
            durableConsumptionAcknowledgement: chunkAcknowledgement()
        ))
        updatesCont.yield(.init(
            sessionId: "s",
            update: .agentMessageChunk(.text("world")),
            durableConsumptionAcknowledgement: chunkAcknowledgement()
        ))
        await chunksEmitted.open()
        await promptCanFinish.wait()
        return ACPResponse(body: Data(#"{"stopReason":"end_turn"}"#.utf8))
    }

    func waitForChunks() async {
        await chunksEmitted.wait()
    }

    func finishPrompt() async {
        await promptCanFinish.open()
    }

    func emitUsageUpdate() {
        updatesCont.yield(.init(
            sessionId: "s",
            update: .usageUpdate(.init(used: 1, size: 100, cost: nil))
        ))
    }

    func emitAgentChunk(_ text: String) {
        updatesCont.yield(.init(sessionId: "s", update: .agentMessageChunk(.text(text))))
    }

    func emitToolCallUpdate(_ update: ACPToolCallUpdate) {
        updatesCont.yield(.init(sessionId: "s", update: .toolCallUpdate(update)))
    }

    func notify(_ request: ACPRequest) async throws {}
    func respondToPermission(id: JSONRPCID, response: ACPPermissionResponse) {}
    func respondToFileRequest(id: JSONRPCID, result: Result<Data, JSONRPCError>) {}
    func respondToTerminalRequest(id: JSONRPCID, result: Result<Data, JSONRPCError>) {}
    func respondToQuestion(id: JSONRPCID, response: ACPQuestionResponse) {}
    func shutdown() async {
        updatesCont.finish()
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let continuations = waiters
        waiters.removeAll()
        for continuation in continuations {
            continuation.resume()
        }
    }
}

private actor AsyncCounter {
    private var value = 0

    func next() -> Int {
        value += 1
        return value
    }

    func current() -> Int { value }
}

private final class DurableAcknowledgementRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var wasRecorded: Bool {
        recordedCount > 0
    }

    var recordedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func record() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

extension ACPSessionUpdate {
    /// The adapter's client-neutral end of a `session/load` replay.
    static func loadReplayEnd(id: String?) -> ACPSessionUpdate {
        var end: [String: Any] = ["version": 1]
        if let id { end["id"] = id }
        return .sessionInfoUpdate(.init(metadata: AnyCodable(["loadReplayEnd": end])))
    }
}

/// The bodies an MCP backend received, in order.
private final class MCPRequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [Data] = []
    var count: Int { lock.withLock { bodies.count } }
    func append(_ body: Data) { lock.withLock { bodies.append(body) } }
}
