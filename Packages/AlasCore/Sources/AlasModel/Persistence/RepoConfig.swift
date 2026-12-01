import Foundation
import AlasFoundation

/// Repo-local, team-shared Alas configuration decoded (read-only) from
/// `.alas/config.json`. See docs/plans/2026-09-17-repo-local-config-design.md.
public struct RepoConfig: Equatable, Sendable {
    public static let currentVersion = 1
    public static let relativePath = ".alas/config.json"

    public struct Icon: Equatable, Decodable, Sendable {
        /// Image path relative to `.alas/`.
        public var image: String

        public init(image: String) {
            self.image = image
        }
    }

    public var icon: Icon?
    public var defaultAgent: String?
    /// Servers get deterministic `repo:<name>` ids, so a server keeps its
    /// status identity across reloads. The trust-hash flow depends on the
    /// config, not this id; the presentation layer keys off the prefix.
    public var mcpServers: [ProjectMCPServer]
    /// Whether new worktrees get a macOS VM, unless the project says otherwise.
    public var vmForNewWorktrees: Bool?
    /// Steps a person completes in each worktree VM after its clean point.
    public var vmSignIn = VMSignInSteps()

    public static let repoServerIDPrefix = "repo:"
    /// The worktree VM guest setup script, read from the primary checkout.
    public static let vmSetupScriptPath = ".alas/vm-setup.sh"

    public var isEmpty: Bool {
        icon == nil && defaultAgent == nil && mcpServers.isEmpty && vmForNewWorktrees == nil && vmSignIn.isEmpty
    }

    public init(
        icon: Icon? = nil,
        defaultAgent: String? = nil,
        mcpServers: [ProjectMCPServer] = [],
        vmForNewWorktrees: Bool? = nil
    ) {
        self.icon = icon
        self.defaultAgent = defaultAgent
        self.mcpServers = mcpServers
        self.vmForNewWorktrees = vmForNewWorktrees
    }

    private enum CodingKeys: String, CodingKey {
        case icon, defaultAgent, mcpServers, vmForNewWorktrees, vmSignIn
    }

    private struct VersionProbe: Decodable {
        var version: Int

        public init(version: Int) {
            self.version = version
        }
    }

    /// Holds the raw keyed container so each key can be decoded on its own.
    private struct RawContainer: Decodable {
        let container: KeyedDecodingContainer<CodingKeys>

        init(from decoder: Decoder) throws {
            container = try decoder.container(keyedBy: CodingKeys.self)
        }
    }

    private struct Server: Decodable {
        var name: String
        var transport: ProjectMCPTransport

        public init(name: String, transport: ProjectMCPTransport) {
            self.name = name
            self.transport = transport
        }
    }

    private struct RawStep: Decodable {
        var id: String
        var title: String
        var check: String?
        var instructions: String?
    }

    private struct TolerantStep: Decodable {
        let step: RawStep?
        init(from decoder: Decoder) throws { step = try? RawStep(from: decoder) }
    }

    /// Each guest's list decodes on its own, so a bad `linux` keeps `macos`.
    private struct RawSignIn: Decodable {
        let steps: VMSignInSteps
        private enum Keys: String, CodingKey { case macos, linux }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            func list(_ key: Keys) -> [VMSignInStep] {
                let entries = (try? c.decodeIfPresent([TolerantStep].self, forKey: key)) ?? nil
                var seen = Set<String>()
                return (entries ?? []).compactMap { entry in
                    guard let raw = entry.step else { return nil }
                    func trimmed(_ value: String?) -> String? {
                        value.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
                    }
                    guard let id = trimmed(raw.id), let title = trimmed(raw.title), seen.insert(id).inserted else { return nil }
                    return VMSignInStep(id: id, title: title, check: trimmed(raw.check), instructions: trimmed(raw.instructions))
                }
            }
            steps = VMSignInSteps(macOS: list(.macos), linux: list(.linux))
        }
    }

    /// A malformed entry must not sink the whole file.
    private struct TolerantServer: Decodable {
        let server: Server?

        init(from decoder: Decoder) throws {
            server = try? Server(from: decoder)
        }
    }

    /// Tolerant decode: unparseable JSON, a missing/non-integer `version`, or a
    /// version mismatch yields nil (file treated as absent). Every other key is
    /// decoded on its own, so a type error in one key only drops that key and
    /// repo config can never break project display. Unknown keys are ignored.
    public init?(jsonData: Data) {
        let decoder = JSONDecoder()
        guard let probe = try? decoder.decode(VersionProbe.self, from: jsonData),
              probe.version == Self.currentVersion,
              let raw = try? decoder.decode(RawContainer.self, from: jsonData)
        else { return nil }

        let rawIcon = (try? raw.container.decodeIfPresent(Icon.self, forKey: .icon)) ?? nil
        if let image = rawIcon.flatMap({ Self.sanitizedIconPath($0.image) }) {
            icon = Icon(image: image)
        }

        let rawAgent = (try? raw.container.decodeIfPresent(String.self, forKey: .defaultAgent)) ?? nil
        let agent = rawAgent?.trimmingCharacters(in: .whitespacesAndNewlines)
        defaultAgent = agent.flatMap { $0.isEmpty ? nil : $0 }

        vmForNewWorktrees = (try? raw.container.decodeIfPresent(Bool.self, forKey: .vmForNewWorktrees)) ?? nil

        vmSignIn = (try? raw.container.decodeIfPresent(RawSignIn.self, forKey: .vmSignIn))?.steps ?? VMSignInSteps()

        let entries = (try? raw.container.decodeIfPresent([TolerantServer].self, forKey: .mcpServers)) ?? nil
        var seen = Set<String>()
        mcpServers = (entries ?? []).compactMap { entry in
            guard let server = entry.server else { return nil }
            let name = server.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name).inserted else { return nil }
            return ProjectMCPServer(
                id: Self.repoServerIDPrefix + name,
                name: name,
                transport: server.transport
            )
        }
    }

    /// Icon paths are resolved against `<checkout>/.alas/`, so absolute paths
    /// and `..` components are rejected rather than allowed to escape the
    /// repo. A rejected path just drops the icon. `RepoIconResolver` applies
    /// the same rule to hand-built configs that skipped decoding.
    public static func sanitizedIconPath(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/") else { return nil }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty, !components.contains("..") else { return nil }
        return trimmed
    }
}
