import Foundation
import Observation
import SwiftUI

/// The transcripts of a peer session's expanded subagent rows, read from its
/// host with `readSubagent`: once on expand, then every 2 s while the child
/// runs, and once more after it finishes.
@MainActor @Observable
final class NativePeerSubagents {
    /// A child's transcript as the host last sent it.
    struct Transcript: Equatable {
        /// False when the session has no such child.
        let found: Bool
        let state: String?
        let messages: [RemoteWireMessage]
    }

    @ObservationIgnored let sessionId: String
    private(set) var expanded: Set<String> = []
    private(set) var transcripts: [String: Transcript] = [:]

    @ObservationIgnored private let parentStates: () -> [String: String]
    @ObservationIgnored private let read: (String) -> Bool
    @ObservationIgnored let canRead: () -> Bool
    /// Each child's state in the parent transcript when last refreshed.
    @ObservationIgnored private var seenParentStates: [String: String] = [:]
    /// Per child: the children's row ids repeat each other's and the parent's.
    @ObservationIgnored private var rowCaches: [String: NativePeerRowCache] = [:]
    @ObservationIgnored private var poll: Task<Void, Never>?

    /// `parentStates` maps each child to its state in the parent transcript;
    /// `read` asks the host for a child's transcript, false when it can't;
    /// `canRead` says whether the host serves `readSubagent` at all.
    init(
        sessionId: String, parentStates: @escaping () -> [String: String], canRead: @escaping () -> Bool,
        read: @escaping (String) -> Bool
    ) {
        self.sessionId = sessionId
        self.parentStates = parentStates
        self.canRead = canRead
        self.read = read
    }

    func setExpanded(_ subagentId: String, _ isExpanded: Bool) {
        if isExpanded {
            guard expanded.insert(subagentId).inserted else { return }
            // A running poll would read it only at its next tick.
            if poll != nil { _ = read(subagentId) }
        } else {
            guard expanded.remove(subagentId) != nil else { return }
        }
        refresh()
    }

    func rowCache(for subagentId: String) -> NativePeerRowCache {
        if let cache = rowCaches[subagentId] { return cache }
        let cache = NativePeerRowCache()
        rowCaches[subagentId] = cache
        return cache
    }

    /// The tool calls of the expanded children, whose terminals are read like the parent's.
    func toolCalls() -> [ACPToolCall] {
        expanded.flatMap { id in
            (transcripts[id]?.messages ?? []).compactMap { message -> ACPToolCall? in
                guard message.kind == "toolCall", case .toolCall(let call) = rowCache(for: id).row(for: message) else { return nil }
                return call
            }
        }
    }

    /// Reads what the parent transcript changed: a child whose row changed
    /// state, as one that resumed, is read again, and the live ones are polled.
    func refresh() {
        guard !expanded.isEmpty else { return stop() }
        let parents = parentStates()
        for id in expanded where transcripts[id] != nil && parents[id] != seenParentStates[id] {
            _ = read(id)
        }
        seenParentStates = parents
        guard poll == nil else { return }
        let live = Self.liveChildren(expanded: expanded, transcripts: transcripts, parentStates: parents)
        guard !live.isEmpty else { return }
        live.forEach { _ = read($0) }
        poll = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                // Ends with its owner, at the next tick.
                guard !Task.isCancelled, let self else { return }
                let live = Self.liveChildren(
                    expanded: self.expanded, transcripts: self.transcripts, parentStates: self.parentStates())
                guard !live.isEmpty else { return self.stop() }
                live.forEach { _ = self.read($0) }
            }
        }
    }

    /// A read sent on a lost link has no answer coming: ask again.
    func reconnected() {
        stop()
        refresh()
    }

    func stop() {
        poll?.cancel()
        poll = nil
    }

    func receive(subagentId: String, found: Bool, state: String?, messages: [RemoteWireMessage]) {
        let visible = messages.filter { $0.isHidden != true }
        rowCache(for: subagentId).sync(visible)
        let transcript = Transcript(found: found, state: state, messages: visible)
        if transcripts[subagentId] != transcript { transcripts[subagentId] = transcript }
    }

    /// The expanded children to keep reading: those with no reply yet, and
    /// found ones that the host or the parent row still shows running. A
    /// parent row that finished first gets one more read for the final rows.
    nonisolated static func liveChildren(
        expanded: Set<String>, transcripts: [String: Transcript], parentStates: [String: String]
    ) -> [String] {
        expanded.filter { id in
            guard let transcript = transcripts[id] else { return true }
            guard transcript.found else { return false }
            return [transcript.state, parentStates[id]].contains { state in
                state.map { !ACPSubagentState(rawValue: $0).isTerminal } ?? false
            }
        }.sorted()
    }
}

/// A peer's subagent row, as `ACPSubagentRowView` shows a local one: the
/// child's name, state and task, expanding to its transcript read from the host.
struct NativePeerSubagentRow<ChildRow: View>: View {
    let subagent: RemoteWireMessage.Subagent
    let subagents: NativePeerSubagents?
    /// Renders one of the child's rows with the child's row cache; the flag
    /// says whether the child still runs.
    @ViewBuilder let childRow: (RemoteWireMessage, NativePeerRowCache, Bool) -> ChildRow

    @Environment(\.designScale) private var scale
    @Environment(\.theme) private var theme

    private var state: ACPSubagentState { ACPSubagentState(rawValue: subagent.state) }
    private var transcript: NativePeerSubagents.Transcript? { subagents?.transcripts[subagent.id] }
    private var canExpand: Bool { subagents?.canRead() == true }
    private var expanded: Bool { canExpand && subagents?.expanded.contains(subagent.id) == true }
    private var messageCount: Int { transcript?.messages.count ?? 0 }
    private var name: String { subagent.name.flatMap { $0.isEmpty ? nil : $0 } ?? "Subagent" }

    var body: some View {
        ACPToolCallGroupLane {
            VStack(alignment: .leading, spacing: scale.space[2]) {
                headerLine
                if let lastError = subagent.lastError, state == .failed {
                    // Often the only explanation a failed child leaves behind.
                    Text(lastError)
                        .font(scale.caption.font(weight: .regular))
                        .foregroundStyle(theme.color("fg-faint"))
                        .lineLimit(3)
                        .padding(.leading, scale.space[4])
                }
                if expanded {
                    childTranscript
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // A row that leaves the window comes back collapsed, and stops reading.
        .onDisappear { subagents?.setExpanded(subagent.id, false) }
    }

    @ViewBuilder
    private var headerLine: some View {
        if canExpand {
            Button {
                subagents?.setExpanded(subagent.id, !expanded)
            } label: {
                headerContent.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(ACPSubagentRowPolicy.disclosureLabel(expanded: expanded, messageCount: messageCount))
        } else {
            headerContent
        }
    }

    private var headerContent: some View {
        HStack(spacing: scale.space[2]) {
            Image(systemName: "person.2")
                .font(scale.caption.font(weight: .regular))
                .foregroundStyle(theme.color("fg-faint"))
            Text(name)
                .font(scale.meta.font(weight: .semibold))
                .foregroundStyle(theme.color("fg-muted"))
            Text(ACPSubagentRowPolicy.stateLabel(for: state))
                .font(scale.caption.font(weight: .regular))
                .foregroundStyle(theme.color("fg-faint"))
            if let summary = ACPSubagentRowPolicy.summary(task: subagent.task, messageCount: messageCount) {
                Text(summary)
                    .font(scale.metaFont)
                    .foregroundStyle(theme.color("fg-faint"))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            if ACPSubagentRowPolicy.showsSpinner(state: state) {
                Spinner(lineWidth: 1.5, duration: 0.7).frame(width: 11, height: 11)
            }
            if canExpand {
                Image(systemName: "chevron.down")
                    .font(scale.glyphFont)
                    .foregroundStyle(theme.color("fg-faint"))
                    .rotationEffect(.degrees(expanded ? 180 : 0))
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var childTranscript: some View {
        if let transcript, let subagents, !transcript.messages.isEmpty {
            let cache = subagents.rowCache(for: subagent.id)
            let isLive = !state.isTerminal
            VStack(alignment: .leading, spacing: scale.space[2]) {
                ForEach(transcript.messages, id: \.stableId) { message in
                    childRow(message, cache, isLive)
                }
            }
        } else {
            Text(Self.placeholder(transcript: transcript, state: state))
                .font(scale.metaFont)
                .foregroundStyle(theme.color("fg-faint"))
        }
    }

    /// What an expanded row with no rows to show says.
    static func placeholder(transcript: NativePeerSubagents.Transcript?, state: ACPSubagentState) -> String {
        guard let transcript else { return "Loading…" }
        guard transcript.found else { return "Subagent transcript not available." }
        let ended = transcript.state.map { ACPSubagentState(rawValue: $0).isTerminal } ?? state.isTerminal
        return ended ? "No output." : "Waiting for output…"
    }
}
