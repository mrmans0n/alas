import AppKit
import SwiftUI

/// What a peer's `/btw` card shows of the side session: its own rows, from
/// `answerStart` on, the latest turn of which is expanded.
struct NativePeerSideAnswer: Equatable {
    /// The latest turn's rows: its question, then what the agent did.
    let latestTurn: [RemoteWireMessage]
    /// Questions asked before the latest one, oldest first.
    let earlierQuestions: [String]
    let hasOwnRows: Bool

    /// `answerStart` is nil from an older host, whose rows are all shown.
    init(messages: [RemoteWireMessage], answerStart: Int?) {
        let own = messages.filter { $0.index >= (answerStart ?? 0) && $0.isHidden != true }
        let lastPrompt = own.lastIndex { $0.kind == "user" }
        latestTurn = Array(own[(lastPrompt ?? own.startIndex)...]).filter { ["user", "agent", "toolCall"].contains($0.kind) }
        earlierQuestions = own[..<(lastPrompt ?? own.startIndex)].filter { $0.kind == "user" }.compactMap(\.text)
        hasOwnRows = !own.isEmpty
    }

    var hasPrompt: Bool { latestTurn.first?.kind == "user" }

    /// Anything the latest turn produced after its question.
    var hasOutput: Bool { latestTurn.contains { $0.kind != "user" } }

    /// Why a closed side transcript has no answer, even one closed before its
    /// first snapshot: a lost host comes back and is followed again.
    static func closureError(isClosed: Bool, hostName: String, hostOnline: Bool) -> String? {
        guard isClosed else { return nil }
        return hostOnline ? "The side session closed. Close and ask again." : "\(hostName) disconnected."
    }

    /// The latest answer, for Copy and Insert.
    var answer: String? {
        let text = latestTurn.filter { $0.kind == "agent" }.compactMap(\.text).joined(separator: "\n\n")
        return text.isEmpty ? nil : text
    }
}

/// A peer session's `/btw` card above the composer: the local card's chrome
/// over the side session the host forked for the question.
struct NativePeerSideQuestionCard: View {
    let client: NativePeerSessions
    let entry: NativePeerSessions.SideQuestion
    let typography: ACPChatTypography
    @Environment(\.designScale) private var scale
    @Environment(\.theme) private var theme

    private var side: NativePeerTranscript? { client.sideTranscript }

    private var enforcesReadOnly: Bool {
        client.row(for: entry.parentSessionId).map { ACPSideQuestionSupportPolicy.enforcesReadOnly(agentId: $0.agentId) }
            ?? true
    }

    private var modelName: String? {
        guard let model = side?.config?.chips?.model else { return nil }
        return model.options.first { $0.id == model.currentId }?.name
    }

    var body: some View {
        let answer = NativePeerSideAnswer(messages: side?.messages ?? [], answerStart: entry.answerStart)
        let isTurnActive = (side?.streamingState ?? "idle") != "idle"
        // The card has no view for the side agent's requests; it offers Cancel turn instead.
        let awaitsInput = ["awaitingInput", "awaitingPermission"].contains(side?.streamingState ?? "")
        let phase = ACPSideQuestionPhase.resolve(
            question: entry.question,
            creationError: entry.error,
            hasSession: side?.epoch != nil,
            sessionError: NativePeerSideAnswer.closureError(
                isClosed: side?.isClosed == true, hostName: client.selectedPeer?.name ?? "The host",
                hostOnline: client.selectedPeer?.state.carriesSessions == true),
            isTurnActive: isTurnActive,
            hasPrompt: answer.hasPrompt,
            hasOutput: answer.hasOutput
        )
        ACPSideQuestionCardChrome(
            question: entry.question,
            phase: phase,
            modelName: modelName,
            enforcesReadOnly: enforcesReadOnly,
            needsAttention: awaitsInput,
            hasPendingInput: awaitsInput,
            answer: answer.answer,
            hasContent: answer.hasOwnRows,
            // The host keeps one question per session: a new one replaces
            // it, so the field asks only before the first or after a failure.
            canAsk: entry.question.isEmpty || entry.error != nil,
            // The host doesn't report the calls it skipped.
            blocked: ACPSideQuestionBlockedSummary([]),
            onAsk: { text, completion in
                let sent = client.askSideQuestion(text)
                Task { @MainActor in completion(sent) }
                return sent
            },
            onDismiss: { client.dismissSideQuestion() },
            onInsert: { client.insertSideAnswer($0) },
            onKeep: entry.sideSessionId != nil && entry.error == nil && !entry.isKeeping
                ? { client.keepSideQuestion() } : nil,
            movesBetweenDocks: false
        ) {
            VStack(alignment: .leading, spacing: scale.space[2]) {
                ForEach(Array(answer.earlierQuestions.dropFirst().enumerated()), id: \.offset) { _, question in
                    followUpLine(question)
                }
                ForEach(Array(answer.latestTurn.enumerated()), id: \.element.stableId) { offset, message in
                    row(message, isFirstOfTurn: offset == 0, hasEarlier: !answer.earlierQuestions.isEmpty)
                }
                if phase == .answered, !answer.hasOutput {
                    Text("The side agent finished without an answer.")
                        .font(scale.metaFont)
                        .foregroundStyle(theme.color("fg-faint"))
                }
            }
        } prompt: {
            VStack(alignment: .leading, spacing: scale.space[1]) {
                Text("The side agent is waiting for input the card can't show.")
                    .font(scale.metaFont)
                    .foregroundStyle(theme.color("fg-muted"))
                Button("Cancel turn") { client.stopSideQuestion() }.controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private func row(_ message: RemoteWireMessage, isFirstOfTurn: Bool, hasEarlier: Bool) -> some View {
        switch message.kind {
        case "user":
            // The question that opened the card is already the header.
            if !(isFirstOfTurn && !hasEarlier) { followUpLine(message.text ?? "") }
        case "agent":
            ACPMarkdownText(raw: message.text ?? "", typography: typography)
                .textSelection(.enabled)
        default:
            if case .toolCall(let call) = RemoteTranscriptRow(message: message) {
                Text(call.title)
                    .font(scale.metaFont)
                    .foregroundStyle(theme.color("fg-faint"))
                    .lineLimit(1)
            }
        }
    }

    private func followUpLine(_ text: String) -> some View {
        Text("↳ \(text)")
            .font(scale.metaFont)
            .foregroundStyle(theme.color("fg-muted"))
            .lineLimit(2)
    }
}
