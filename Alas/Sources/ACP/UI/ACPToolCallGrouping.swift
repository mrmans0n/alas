import Foundation

// The fold itself lives in AlasRemoteKit (`ACPTranscriptFold.swift`) over
// `ACPTranscriptFoldItem`s; these overloads keep the Mac's message-based
// signatures and build a lazy, memoized, fold-only source over `messages`
// (no verbs: the fold never reads them).

/// What the fold derives from each message, kept while `messages` is unchanged.
/// Paging back through history refolds the whole grown window per page, and a
/// tool call's facts take string searches and metadata decoding.
@MainActor
final class ACPTranscriptFoldFacts {
    private var generation: UInt64?
    private var hiddenToolCallIds: Set<String> = []
    private var toolCalls: [Int: ACPTranscriptFoldItem] = [:]

    /// The hidden ids of `messages`, dropping everything kept from another `generation`.
    func hiddenToolCallIds(in messages: [ACPMessage], generation: UInt64) -> Set<String> {
        if self.generation != generation {
            self.generation = generation
            toolCalls.removeAll(keepingCapacity: true)
            hiddenToolCallIds = ACPToolCallPresentation.hiddenToolCallIds(in: messages)
        }
        return hiddenToolCallIds
    }

    /// Only tool calls are kept: an agent row's phase changes in place,
    /// without a new generation, and the rest cost nothing to read.
    fileprivate func item(at index: Int, in messages: [ACPMessage], hiddenToolCallIds: Set<String>) -> ACPTranscriptFoldItem {
        if let item = toolCalls[index] { return item }
        let item = ACPTranscriptFoldItem(messages[index], hiddenToolCallIds: hiddenToolCallIds, foldOnly: true)
        if case .toolCall = item { toolCalls[index] = item }
        return item
    }
}

private extension ACPTranscriptFoldSource {
    @MainActor
    init(
        messages: [ACPMessage],
        hiddenToolCallIds: Set<String>,
        facts: ACPTranscriptFoldFacts,
        createdAt: @escaping (Int) -> Date?
    ) {
        self.init(
            count: messages.count,
            item: { facts.item(at: $0, in: messages, hiddenToolCallIds: hiddenToolCallIds) },
            createdAt: createdAt
        )
    }

    /// Only who wrote each message. The grouping options are rebuilt on every
    /// scroll tick and read nothing else.
    @MainActor
    init(authorsOf messages: [ACPMessage]) {
        self.init(count: messages.count, item: { index in
            switch messages[index] {
            case .user: .user
            case .agent(_, _, let buffer): .agent(isCommentary: buffer.phase == .commentary)
            default: .other
            }
        })
    }
}

extension ACPToolCallGrouping {
    @MainActor
    static func currentTurnAnswerIndex(
        messages: [ACPMessage],
        currentTurnUserIndex: Int?,
        isTurnActive: Bool
    ) -> Int? {
        currentTurnAnswerIndex(
            source: ACPTranscriptFoldSource(authorsOf: messages),
            currentTurnUserIndex: currentTurnUserIndex,
            isTurnActive: isTurnActive
        )
    }

    @MainActor
    static func priorCurrentTurnCommentaryIndices(
        messages: [ACPMessage],
        currentTurnUserIndex: Int?,
        visibleRange: Range<Int>
    ) -> Set<Int> {
        priorCurrentTurnCommentaryIndices(
            source: ACPTranscriptFoldSource(authorsOf: messages),
            currentTurnUserIndex: currentTurnUserIndex,
            visibleRange: visibleRange
        )
    }

    @MainActor
    static func isCollapsible(_ message: ACPMessage, hiddenToolCallIds: Set<String> = []) -> Bool {
        isCollapsible(ACPTranscriptFoldItem(message, hiddenToolCallIds: hiddenToolCallIds, foldOnly: true))
    }

    /// `hiddenToolCallIds` should be the set the rows were built with; when nil
    /// it is linked over the rows' span. `facts` carries tool-call facts between
    /// folds of the same messages and must have supplied `hiddenToolCallIds`.
    @MainActor
    static func fold(
        rows: [ACPTranscriptVisibleRow],
        messages: [ACPMessage],
        options: Options,
        hiddenToolCallIds: Set<String>? = nil,
        facts: ACPTranscriptFoldFacts = ACPTranscriptFoldFacts(),
        messageCreatedAt: (Int) -> Date? = { _ in nil },
        isExpanded: (ACPTranscriptToolCallGroup) -> Bool = { _ in false },
        memberLimit: (ACPTranscriptToolCallGroup) -> Int? = { _ in nil }
    ) -> [ACPTranscriptRenderRow] {
        guard options.enabled else { return rows.map(ACPTranscriptRenderRow.message) }

        let hiddenToolCallIds = hiddenToolCallIds ?? {
            guard let first = rows.first?.index, let last = rows.last?.index,
                  messages.indices.contains(first), messages.indices.contains(last), first <= last
            else { return [] }
            return ACPToolCallPresentation.hiddenToolCallIds(in: messages[first...last])
        }()
        return withoutActuallyEscaping(messageCreatedAt) { createdAt in
            fold(
                rows: rows,
                source: ACPTranscriptFoldSource(
                    messages: messages,
                    hiddenToolCallIds: hiddenToolCallIds,
                    facts: facts,
                    createdAt: createdAt
                ),
                options: options,
                isExpanded: isExpanded,
                memberLimit: memberLimit
            )
        }
    }
}

extension ACPToolCallGroupSummary {
    init(
        toolCalls: [ACPMessage.ToolCall],
        kind: ACPTranscriptToolCallGroup.Kind = .activity,
        isLive: Bool = false
    ) {
        self.init(
            toolCalls: toolCalls.map {
                ACPTranscriptFoldToolCall(
                    status: $0.status,
                    joins: true,
                    verb: Self.verb(forLabel: ACPToolCallPresentation.resolve($0).label)
                )
            },
            kind: kind,
            isLive: isLive
        )
    }

    static func verb(for presentation: ACPToolCallPresentation) -> Verb {
        verb(forLabel: presentation.label)
    }
}
