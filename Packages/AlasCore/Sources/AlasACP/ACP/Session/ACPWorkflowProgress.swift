import Foundation

/// The phases and agents of a running Claude workflow, as the `workflow` field
/// of its `async_task_progress` reports them. Each report holds the full list.
public struct ACPWorkflowProgress: Codable, Equatable, Sendable {
    public struct Phase: Codable, Equatable, Sendable {
        public let index: Int
        public let title: String

        public init(index: Int, title: String) {
            self.index = index
            self.title = title
        }
    }

    public struct Agent: Codable, Equatable, Sendable {
        public let label: String
        /// `start` while the agent runs and `done` when it finished, as Claude Code names them.
        public let state: String
        public var phaseIndex: Int?
        public var attempt: Int?
        public var tokens: Int?
        public var toolCalls: Int?
        public var durationMs: Int?
        public var lastToolName: String?
        public var lastToolSummary: String?

        public var isRunning: Bool { state == "start" }

        public init(label: String, state: String, phaseIndex: Int? = nil) {
            self.label = label
            self.state = state
            self.phaseIndex = phaseIndex
        }
    }

    /// A phase with its agents. `title` is nil for the agents that name no known phase.
    public struct Section: Equatable, Sendable {
        public let title: String?
        public let agents: [Agent]
    }

    public let phases: [Phase]
    public let agents: [Agent]

    public init(phases: [Phase], agents: [Agent]) {
        self.phases = phases
        self.agents = agents
    }

    /// The agents grouped under their phases, in the order Claude Code lists
    /// them, after the agents with no known phase. A phase no agent reached
    /// yet has no agents.
    public var sections: [Section] {
        let known = Set(phases.map(\.index))
        let unphased = agents.filter { $0.phaseIndex.map { !known.contains($0) } ?? true }
        let phased = phases.map { phase in
            Section(title: phase.title, agents: agents.filter { $0.phaseIndex == phase.index })
        }
        return (unphased.isEmpty ? [] : [Section(title: nil, agents: unphased)]) + phased
    }
}
