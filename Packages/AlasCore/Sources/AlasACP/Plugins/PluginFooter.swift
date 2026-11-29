import Foundation

/// A plugin instance replaces its whole workspace footer in one delivery.
public struct PluginFooter: Decodable, Sendable {
    public struct Value: Decodable, Equatable, Sendable {
        public let label: String
        public let text: String
        /// Unix milliseconds. Alas updates the countdown without calling the plugin.
        public let deadline: Int64?
    }

    public struct Item: Decodable, Equatable, Identifiable, Sendable {
        public let id: String
        public let label: String
        public let symbol: String?
        public let meter: Double?
        public let tone: PluginViewNode.Tone?
        public let values: [Value]?
        public let command: String?
        public let trailing: Bool?
        public let help: String?
    }

    public let items: [Item]

    public func isValid(commands: Set<String>) -> Bool {
        func short(_ text: String, _ max: Int) -> Bool { !text.isEmpty && text.utf8.count <= max }
        guard items.count <= 8, Set(items.map(\.id)).count == items.count else { return false }
        return items.allSatisfy { item in
            let values = item.values ?? []
            return short(item.id, 64) && short(item.label, 80)
                && item.symbol.map { short($0, 100) } != false
                && item.help.map { short($0, 512) } != false
                && item.meter.map { (0...1).contains($0) } != false
                && item.command.map(commands.contains) != false
                && values.count <= 6 && Set(values.map(\.label)).count == values.count
                && values.allSatisfy { short($0.label, 32) && short($0.text, 80) }
        }
    }
}
