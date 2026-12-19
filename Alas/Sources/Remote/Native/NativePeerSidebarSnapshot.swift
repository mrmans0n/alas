import Foundation

enum NativePeerState: Equatable {
    case online
    case connecting
    case offline
    case tokenRevoked
    case identityUnproven
    case identityMismatch
    case incompatible
    case idle
    case unavailable

    init(wireState: String) {
        switch wireState {
        case "online": self = .online
        case "connecting": self = .connecting
        case "offline": self = .offline
        case "unauthorized": self = .tokenRevoked
        case "unverified", "identityUnproven": self = .identityUnproven
        case "identityMismatch": self = .identityMismatch
        case "incompatible": self = .incompatible
        case "idle": self = .idle
        default: self = .unavailable
        }
    }

    var carriesSessions: Bool { self == .online }

    var label: String {
        switch self {
        case .online: "Online"
        case .connecting: "Connecting"
        case .offline: "Offline"
        case .tokenRevoked: "Token revoked"
        case .identityUnproven: "Identity unproven"
        case .identityMismatch: "Identity mismatch"
        case .incompatible: "Incompatible"
        case .idle: "Not connected"
        case .unavailable: "Unavailable"
        }
    }

    /// Theme token for the presence dot drawn beside the peer's icon.
    var presenceColorToken: String {
        switch self {
        case .online: "add"
        case .connecting: "mod"
        case .tokenRevoked, .identityMismatch, .incompatible: "del"
        case .offline, .identityUnproven, .idle, .unavailable: "fg-faint"
        }
    }

    /// Why a peer that does not carry sessions shows none, for its page and
    /// the center pane behind it.
    func unavailableDetail(peerName: String) -> String {
        switch self {
        case .connecting: "Connecting to \(peerName). Its worktrees show once it answers."
        case .tokenRevoked: "\(peerName) no longer accepts this Mac. Pair again in Remote settings."
        case .identityMismatch, .identityUnproven: "\(peerName) could not prove its identity. Pair again in Remote settings."
        case .incompatible: "\(peerName) runs a version of Alas this Mac can't talk to."
        case .online, .offline, .idle, .unavailable: "\(peerName) is offline. Its worktrees return when it reconnects."
        }
    }
}

struct NativePeerGroup: Identifiable, Equatable {
    let serverId: String
    let name: String
    /// The peer's own choice, as its `hello` advertised it.
    var icon: PeerIcon = .laptop
    let state: NativePeerState
    let sessions: [RemoteSessionSummary]
    var consoles: [PeerConsoleSummary] = []
    var projects: [RemoteProjectOption] = []
    /// The host's visible worktrees, or nil for a peer without the host
    /// channel, whose worktrees are only those its rows name.
    var hostWorktrees: [PeerHostWorktree]?
    /// The host's git metrics of its worktrees, by worktree id, for rows no
    /// session or console summarizes.
    var worktreeMetrics: [String: RemoteWorktreeOption] = [:]
    let attentionCount: Int

    var id: String { serverId }

    /// All peer projects, with sessions and consoles folded into worktrees.
    func repos(ordering: AppConfig.WorktreeSortMode) -> [NativePeerRepoGroup] {
        NativePeerRepoGroup.build(
            sessions: sessions, consoles: consoles, projects: projects, hostWorktrees: hostWorktrees,
            worktreeMetrics: worktreeMetrics, ordering: ordering
        )
    }
}

/// A peer as its pager item and page header draw it: no sessions or
/// inventory, so it stays equal across streamed session updates.
struct NativePeerPage: Identifiable, Equatable {
    let serverId: String
    let name: String
    let icon: PeerIcon
    let state: NativePeerState
    let attentionCount: Int

    var id: String { serverId }

    init(_ group: NativePeerGroup) {
        serverId = group.serverId
        name = group.name
        icon = group.icon
        state = group.state
        attentionCount = group.attentionCount
    }

    /// What VoiceOver reads after the name: the state, then any waiting sessions.
    var accessibilityValue: String {
        attentionCount > 0 ? "\(state.label), \(attentionCount) need attention" : state.label
    }
}

struct NativePeerRepoGroup: Identifiable, Equatable {
    /// Rows the peer sent without worktree metadata land here.
    static let unassignedName = "Other sessions"
    private static let unassignedKey = "unassigned"

    let id: String
    let name: String
    let worktrees: [NativePeerWorktreeGroup]

    var attentionCount: Int { worktrees.reduce(0) { $0 + $1.attentionCount } }
    /// Sessions mid-turn across the repo's worktrees, for its collapsed rollup.
    var runningCount: Int {
        worktrees.reduce(0) { $0 + $1.sessions.count { $0.isActive && $0.status == "streaming" } }
    }

    /// The folder project's one worktree, which the sidebar lists by its sessions; nil for a repository.
    var folder: NativePeerWorktreeGroup? {
        guard worktrees.count == 1, let only = worktrees.first, only.isFolder else { return nil }
        return only
    }

    /// The peer's project id, or nil for the "Other sessions" bucket.
    var projectId: String? {
        id.hasPrefix("id:") ? String(id.dropFirst(3)) : nil
    }

    /// The repos the sidebar filter leaves: worktrees whose title, branch or
    /// name match `query`, and only repos with a match left. An empty query
    /// keeps everything, as the local filter does.
    static func filtered(_ repos: [NativePeerRepoGroup], query: String) -> [NativePeerRepoGroup] {
        guard WorktreeSidebarFilter.isActive(query) else { return repos }
        let query = query.trimmingCharacters(in: .whitespaces)
        return repos.compactMap { repo in
            let matches = repo.worktrees.filter { worktree in
                [worktree.title, worktree.worktree?.branch, worktree.worktree?.worktreeName]
                    .compactMap { $0 }
                    .contains { !$0.isEmpty && FuzzyMatch.score(query: query, target: $0) != nil }
            }
            return matches.isEmpty ? nil : NativePeerRepoGroup(id: repo.id, name: repo.name, worktrees: matches)
        }
    }

    /// The project identity to group on. `projectName` is a display label a
    /// peer could reuse across two distinct projects (or after a rename), so
    /// grouping on it merges unrelated repos — group on `projectId` instead,
    /// falling back to a shared sentinel only for sessions with no project
    /// metadata at all.
    private static func repoKey(projectId: String?) -> String {
        // A console in a workspace checkout reports an empty id.
        guard let projectId, !projectId.isEmpty else { return unassignedKey }
        return "id:\(projectId)"
    }

    /// Groups sessions and consoles by project, then by worktree. Active
    /// repos retain session recency order; inventory-only projects follow
    /// in the peer's order. Inventory labels take precedence after a rename.
    /// Main worktrees are pinned first; `.manual` keeps arrival order.
    /// Every host worktree gets a row, joined by the rows naming its id;
    /// rows naming a worktree the host does not list keep their own.
    static func build(
        sessions: [RemoteSessionSummary],
        consoles: [PeerConsoleSummary] = [],
        projects: [RemoteProjectOption] = [],
        hostWorktrees: [PeerHostWorktree]? = nil,
        worktreeMetrics: [String: RemoteWorktreeOption] = [:],
        ordering: AppConfig.WorktreeSortMode = .lastUpdateDesc
    ) -> [NativePeerRepoGroup] {
        var repoOrder: [String] = []
        var repoNames: [String: String] = [:]
        var worktreeOrder: [String: [String]] = [:]
        var sessionBuckets: [String: [RemoteSessionSummary]] = [:]
        var consoleBuckets: [String: [PeerConsoleSummary]] = [:]
        var hostBuckets: [String: PeerHostWorktree] = [:]
        // A Machine checkout is listed under its local project, as on the owning Mac.
        var primaryOf = Dictionary(projects.compactMap { p in p.linkedProjectId.map { (p.id, $0) } }, uniquingKeysWith: { a, _ in a })
        for host in hostWorktrees ?? [] {
            if let primary = host.project.linkedProjectId { primaryOf[host.project.id] = primary }
        }
        func listed(_ projectId: String?) -> String? { projectId.map { primaryOf[$0] ?? $0 } }
        // Worktree keys are namespaced by repo identity too, so a worktree id
        // or path that happens to repeat across two differently-identified
        // projects still can't merge rows.
        func place(repo: String, worktreeKey: String, name: @autoclosure () -> String) -> String {
            let key = "\(repo)\u{1F}\(worktreeKey)"
            if repoNames[repo] == nil {
                repoOrder.append(repo)
                repoNames[repo] = name()
            }
            if sessionBuckets[key] == nil, consoleBuckets[key] == nil, hostBuckets[key] == nil {
                worktreeOrder[repo, default: []].append(key)
            }
            return key
        }
        for session in sessions {
            let key = place(
                repo: repoKey(projectId: session.worktree?.linkedProjectId ?? listed(session.projectId)),
                worktreeKey: NativePeerWorktreeGroup.key(for: session),
                name: session.worktree?.projectName ?? unassignedName
            )
            sessionBuckets[key, default: []].append(session)
        }
        for console in consoles {
            let key = place(
                repo: repoKey(projectId: listed(console.projectId)),
                worktreeKey: NativePeerWorktreeGroup.key(for: console),
                name: console.worktree?.projectName ?? console.projectName ?? unassignedName
            )
            consoleBuckets[key, default: []].append(console)
        }
        for host in hostWorktrees ?? [] {
            let repo = repoKey(projectId: listed(host.project.id))
            let key = place(repo: repo, worktreeKey: "id:\(host.snapshot.worktree.id)", name: host.project.name)
            hostBuckets[key] = host
            if host.project.linkedProjectId == nil { repoNames[repo] = host.project.name }
        }
        for project in projects where project.linkedProjectId == nil {
            let repo = repoKey(projectId: project.id)
            if repoNames[repo] == nil { repoOrder.append(repo) }
            repoNames[repo] = project.name
        }
        return repoOrder.map { repo in
            NativePeerRepoGroup(
                id: repo,
                name: repoNames[repo] ?? unassignedName,
                worktrees: NativePeerWorktreeGroup.sorted(
                    (worktreeOrder[repo] ?? []).map { key in
                        NativePeerWorktreeGroup(
                            id: key,
                            sessions: sessionBuckets[key] ?? [],
                            consoles: consoleBuckets[key] ?? [],
                            host: hostBuckets[key],
                            metrics: hostBuckets[key].flatMap { worktreeMetrics[$0.snapshot.worktree.id] }
                        )
                    },
                    ordering: ordering
                )
            )
        }
    }
}

/// One of a peer worktree's open tabs: a session or a console, by id.
enum NativePeerTab: Hashable {
    case session(String)
    case console(String)
}

/// A tab in the peer center strip: one the host owns, or one this Mac
/// opened over the worktree, as a local diff, file, history or review tab.
enum NativePeerCenterTab: Hashable {
    case host(NativePeerTab)
    case document(NativePeerWorkspace.Document)
    case fileHistory(path: String)
    case review(sessionID: String)
    case commit(sha: String)

    /// A commit tab's title, as the local commit tab names its own.
    static func commitTitle(_ commit: RemoteCommit) -> String {
        "\(commit.shortSha) \(commit.subject)"
    }

    /// `tabs` with `moved` dropped onto `target`'s place, as a local tab drag
    /// moves it; unchanged when either is not one of them.
    static func moving<Tab: Equatable>(_ moved: Tab, onto target: Tab, in tabs: [Tab]) -> [Tab] {
        guard moved != target, let from = tabs.firstIndex(of: moved), let to = tabs.firstIndex(of: target) else { return tabs }
        var reordered = tabs
        reordered.remove(at: from)
        reordered.insert(moved, at: to)
        return reordered
    }

    /// The host's `tabs` in the order this Mac dragged them to: the ones in
    /// `order` first, as ordered there, then the rest in the host's order.
    static func ordered<Tab: Hashable>(_ tabs: [Tab], by order: [Tab]?) -> [Tab] {
        guard let order else { return tabs }
        let present = Set(tabs)
        let kept = order.filter(present.contains)
        let keptSet = Set(kept)
        return kept + tabs.filter { !keptSet.contains($0) }
    }

    /// `tabs` with `tab` appended, unless it is already one of them.
    static func opening(_ tab: Self, in tabs: [Self]) -> [Self] {
        tabs.contains(tab) ? tabs : tabs + [tab]
    }

    /// What shows once `tab` closes: the tab before it, else the new first
    /// one, else nothing (the session underneath).
    static func closing(_ tab: Self, in tabs: [Self]) -> (remaining: [Self], next: Self?) {
        guard let index = tabs.firstIndex(of: tab) else { return (tabs, nil) }
        var remaining = tabs
        remaining.remove(at: index)
        return (remaining, index > 0 ? remaining[index - 1] : remaining.first)
    }

    /// A tab context menu's batch close, as on a local tab.
    enum BatchClose: CaseIterable {
        case others, all, left, right
    }

    /// The tabs of `strip` a batch close around `tab` takes, in strip order.
    static func closing(_ batch: BatchClose, around tab: Self, in strip: [Self]) -> [Self] {
        guard let index = strip.firstIndex(of: tab) else { return batch == .all ? strip : [] }
        switch batch {
        case .all: return strip
        case .others: return strip.filter { $0 != tab }
        case .left: return Array(strip[..<index])
        case .right: return Array(strip[(index + 1)...])
        }
    }

    /// `tabs` and the `shown` tab after the host's stash list changed: a
    /// stash diff follows its stash to a new ref, and closes once the stash
    /// is gone.
    static func followingStashes(
        _ tabs: [Self], showing shown: Self?, listed: [GitStash]
    ) -> (tabs: [Self], shown: Self?) {
        following(tabs, showing: shown) { tab in
            guard case .document(.stashDiff(let file, let stash)) = tab else { return tab }
            return listed.first { $0.sha == stash.sha }.map { .document(.stashDiff(file: file, stash: HostStashRef($0))) }
        }
    }

    /// `tabs` and the `shown` tab after the host's checkpoints changed: a
    /// deleted checkpoint's diffs close.
    static func followingCheckpoints(
        _ tabs: [Self], showing shown: Self?, listed: Set<CheckpointID>
    ) -> (tabs: [Self], shown: Self?) {
        following(tabs, showing: shown) { tab in
            guard case .document(.checkpointDiff(_, let id)) = tab else { return tab }
            return listed.contains(id) ? tab : nil
        }
    }

    /// `tabs` and `shown`, each passed through `follow`, which moves a tab or
    /// drops it (nil). A dropped `shown` hands over as `closing` does, to a
    /// neighbour already followed; nil shows nothing.
    private static func following(
        _ tabs: [Self], showing shown: Self?, by follow: (Self) -> Self?
    ) -> (tabs: [Self], shown: Self?) {
        let followed = tabs.compactMap(follow)
        guard let shown else { return (followed, nil) }
        if let kept = follow(shown) { return (followed, kept) }
        guard let index = tabs.firstIndex(of: shown) else { return (followed, nil) }
        return (followed, tabs[..<index].compactMap(follow).last ?? followed.first)
    }
}

/// A peer worktree's tab with the session or console row it stands for.
enum NativePeerTabRow: Identifiable {
    case session(RemoteSessionSummary)
    case console(PeerConsoleSummary)

    var id: NativePeerTab {
        switch self {
        case .session(let session): .session(session.id)
        case .console(let console): .console(console.consoleId)
        }
    }

    var isConsole: Bool {
        if case .console = self { true } else { false }
    }
}

/// A peer worktree, by the peer's `serverId` and `NativePeerWorktreeGroup.id`.
struct NativePeerWorktreeSelection: Hashable {
    let serverId: String
    let worktreeId: String
}

/// A host worktree's draft review, opened over the peer center pane.
struct NativePeerReviewSelection: Equatable {
    let serverId: String
    let worktree: PeerHostWorktree
    let sessionID: String

    /// One review on one host worktree, which keys its view.
    var tabKey: String { "\(serverId)/\(worktree.snapshot.worktree.id)/\(sessionID)" }
}

/// A host worktree's commit, opened in the commit editor over the peer center
/// pane. `sha` follows the commit as edits rewrite it.
struct NativePeerCommitEditorSelection: Equatable {
    let serverId: String
    let worktree: PeerHostWorktree
    var sha: String
    let comparisonMode: AppConfig.Changes.ChangesComparisonMode
}

/// A host worktree's conflicted file, opened in the merge editor over the peer center pane.
struct NativePeerMergeConflictSelection: Equatable {
    let serverId: String
    let worktree: PeerHostWorktree
    let path: String
}

/// A host file's history, opened over the peer center pane beside the selected commit's diff of the file.
struct NativePeerFileHistory: Equatable {
    struct Listing: Equatable {
        var entries: [HostFileHistoryEntry]
        var truncated: Bool
    }

    let worktreeId: String
    let path: String
    var listing: NativePeerWorkspace.Load<Listing> = .loading
    var selectedSha: String?
    /// The read whose answer this history takes.
    var load = UUID()
    /// The document open before, reopened on close.
    let previousDocument: NativePeerWorkspace.Document?

    /// The selected row's diff of the file, under the path it had in that commit.
    var selectedDocument: NativePeerWorkspace.Document? {
        guard case .loaded(let loaded) = listing,
              let entry = loaded.entries.first(where: { $0.commit.sha == selectedSha }) else { return nil }
        return .commitDiff(path: entry.pathAtCommit, sha: entry.commit.sha)
    }
}

/// A host commit opened as a center tab: its files, read as the Changes rail
/// reads them, beside the selected file's diff, which is the open document.
struct NativePeerCommit: Equatable {
    let sha: String
    var selectedPath: String?

    var selectedDocument: NativePeerWorkspace.Document? {
        selectedPath.map { .commitDiff(path: $0, sha: sha) }
    }

    /// The file to show once `files` are listed: the selected one while it is
    /// still listed, else the first.
    func fileToShow(in files: [ChangedFile]) -> String? {
        files.first { $0.path == selectedPath }?.path ?? files.first?.path
    }
}

/// A host worktree's text file, edited in the editor over the peer center pane.
/// Equal and hashed by server, worktree id and path only (by hand: `PeerHostWorktree` is only
/// Equatable), so a refreshed host snapshot neither re-keys the buffer nor re-ids the view.
struct NativePeerHostFile: Hashable {
    let serverId: String
    let worktree: PeerHostWorktree
    let path: String

    /// Namespaced so a host path that also exists on this Mac never shares a local worktree's stores.
    var editorWorktreeID: String { "peer:\(serverId):\(worktree.snapshot.worktree.id)" }
    var tabID: TabID { "peer-file:\(serverId):\(worktree.snapshot.worktree.id):\(path)" }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.serverId == rhs.serverId && lhs.worktree.snapshot.worktree.id == rhs.worktree.snapshot.worktree.id
            && lhs.path == rhs.path
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(serverId)
        hasher.combine(worktree.snapshot.worktree.id)
        hasher.combine(path)
    }
}

struct NativePeerWorktreeGroup: Identifiable, Equatable {
    let id: String
    /// Most recently updated first, history included.
    let sessions: [RemoteSessionSummary]
    /// In the order the peer listed them: tab order, then pane order.
    var consoles: [PeerConsoleSummary] = []
    /// The host's own record of the worktree, for a peer serving the host channel.
    var host: PeerHostWorktree?
    /// The host's git metrics of `host`, read with its worktree list.
    var metrics: RemoteWorktreeOption?

    static let running = WorktreeRowView.StatusPresentation(note: "running", colorToken: "add", pulses: true)
    static let waitingStatuses: Set<String> = ["awaitingPermission", "awaitingInput"]

    static func key(for session: RemoteSessionSummary) -> String {
        if let worktreeId = session.worktreeId, !worktreeId.isEmpty { return "id:\(worktreeId)" }
        if let path = session.worktree?.path, !path.isEmpty { return "path:\(path)" }
        return "session:\(session.id)"
    }

    /// Must agree with `key(for: RemoteSessionSummary)` so a console joins
    /// its worktree's session row instead of drawing a second one.
    static func key(for console: PeerConsoleSummary) -> String {
        if let worktreeId = console.worktreeId, !worktreeId.isEmpty { return "id:\(worktreeId)" }
        if let path = console.worktree?.path, !path.isEmpty { return "path:\(path)" }
        return "console:\(console.consoleId)"
    }

    /// Sessions' summaries come first. An idle host worktree gets one built
    /// from the host's record, with the metrics its worktree list carries.
    var worktree: RemoteWorktreeSummary? {
        sessions.lazy.compactMap(\.worktree).first ?? consoles.lazy.compactMap(\.worktree).first ?? host.map {
            Self.summary(of: $0, metrics: metrics)
        }
    }

    /// `host` as its row summarizes it: its git metrics when `metrics` carries them.
    static func summary(of host: PeerHostWorktree, metrics: RemoteWorktreeOption?) -> RemoteWorktreeSummary {
        let base = RemoteWorktreeSummaryBuilder.make(
            projectName: host.project.name, worktree: host.snapshot.worktree, isMain: host.isMain,
            isFolder: host.project.kind == .folder, metrics: .unavailable
        )
        guard let metrics, metrics.metricsAvailable else { return base }
        var summary = RemoteWorktreeSummary(
            projectName: base.projectName, worktreeName: base.worktreeName, branch: base.branch, path: base.path,
            metricsAvailable: true, comparisonRef: metrics.comparisonRef, commitCount: metrics.commitCount,
            changedFileCount: metrics.changedFileCount, addedLines: metrics.addedLines, deletedLines: metrics.deletedLines,
            conflictCount: metrics.conflictCount, isMain: base.isMain, createdAt: base.createdAt,
            lastActivity: base.lastActivity, isFolder: base.isFolder
        )
        summary.linkedProjectId = base.linkedProjectId
        summary.lineageID = base.lineageID
        summary.repositoryKey = base.repositoryKey
        return summary
    }
    var isMain: Bool { worktree?.isMain == true }
    var isFolder: Bool { worktree?.isFolder == true }
    /// The peer's own worktree id; nil when its rows carry none.
    var peerWorktreeId: String? {
        (sessions.map(\.worktreeId) + consoles.map(\.worktreeId)).lazy.compactMap { $0 }.first { !$0.isEmpty }
            ?? host?.snapshot.worktree.id
    }

    /// The execution project's ID, before linked worktrees are grouped under their local project.
    var owningProjectId: String? {
        host?.project.id
            ?? sessions.lazy.compactMap(\.projectId).first { !$0.isEmpty }
            ?? consoles.lazy.compactMap(\.projectId).first { !$0.isEmpty }
    }

    /// Main first, then `ordering` over the rest — the same shape as
    /// `ProjectsManager.sortedWorktrees`. Ties fall back to the id.
    static func sorted(_ groups: [NativePeerWorktreeGroup], ordering: AppConfig.WorktreeSortMode) -> [NativePeerWorktreeGroup] {
        let main = groups.filter(\.isMain)
        let others = groups.filter { !$0.isMain }
        func by<K: Comparable>(_ key: @escaping (NativePeerWorktreeGroup) -> K, descending: Bool = false) -> [NativePeerWorktreeGroup] {
            others.sorted { l, r in
                let (lk, rk) = (key(l), key(r))
                if lk != rk { return descending ? lk > rk : lk < rk }
                return l.id < r.id
            }
        }
        let sortedOthers: [NativePeerWorktreeGroup]
        switch ordering {
        case .manual: sortedOthers = others
        // A peer that predates `createdAt` sends none; keep arrival order
        // rather than letting the id tie-break reshuffle the list.
        case .creationDesc, .creationAsc:
            sortedOthers = others.allSatisfy({ $0.worktree?.createdAt != nil })
                ? by({ $0.worktree?.createdAt ?? 0 }, descending: ordering == .creationDesc)
                : others
        case .lastUpdateDesc: sortedOthers = by({ $0.worktree?.lastActivity ?? Double($0.updatedAt) }, descending: true)
        case .lastUpdateAsc: sortedOthers = by { $0.worktree?.lastActivity ?? Double($0.updatedAt) }
        case .branchAsc: sortedOthers = by { $0.title.localizedLowercase }
        }
        return main + sortedOthers
    }
    var tabs: [NativePeerTab] { Self.tabs(sessions: sessions, consoles: consoles) }

    /// `tabs` with their rows, in the same order.
    var tabRows: [NativePeerTabRow] {
        tabs.compactMap { tab in
            switch tab {
            case .session(let id): sessions.first { $0.id == id }.map(NativePeerTabRow.session)
            case .console(let id): consoles.first { $0.consoleId == id }.map(NativePeerTabRow.console)
            }
        }
    }

    /// The host's open tabs: active sessions and consoles, in the host's tab
    /// order. Panes of one split tab share an index and keep their listed
    /// order. Rows without an index (an older host) follow, sessions first.
    static func tabs(sessions: [RemoteSessionSummary], consoles: [PeerConsoleSummary]) -> [NativePeerTab] {
        let entries = sessions.filter(\.isActive).map { (tab: NativePeerTab.session($0.id), index: $0.tabIndex) }
            + consoles.map { (tab: NativePeerTab.console($0.consoleId), index: $0.tabIndex) }
        return entries.enumerated()
            .sorted { ($0.element.index ?? .max, $0.offset) < ($1.element.index ?? .max, $1.offset) }
            .map(\.element.tab)
    }

    /// What stays selected once the host's tabs change from `previous` to
    /// `current`: the same tab, or, when the host closed it, the neighbour a
    /// local close picks (the tab before it, else the new first one). A
    /// selection that was never one of `previous` is left alone.
    static func reconciledTab(
        _ selected: NativePeerTab?, previous: [NativePeerTab], current: [NativePeerTab]
    ) -> NativePeerTab? {
        guard let selected, !current.contains(selected),
              let index = previous.firstIndex(of: selected) else { return selected }
        return previous[..<index].reversed().first(where: current.contains) ?? current.first
    }

    /// The tab one step from `selected`, wrapping at either end as the local
    /// tab bar does; nil with a single tab or none selected.
    static func adjacentTab<Tab: Equatable>(
        to selected: Tab?, in tabs: [Tab], direction: CenterTabNavigationDirection
    ) -> Tab? {
        guard tabs.count > 1, let selected, let index = tabs.firstIndex(of: selected) else { return nil }
        let offset = direction == .next ? 1 : -1
        return tabs[(index + offset + tabs.count) % tabs.count]
    }

    var updatedAt: Int64 { sessions.map(\.updatedAt).max() ?? 0 }
    var attentionCount: Int { sessions.count { Self.waitingStatuses.contains($0.status) } }

    /// A detached HEAD, which the host records as the literal branch "(detached)".
    var isDetached: Bool { (host?.snapshot.worktree.branch ?? worktree?.branch) == "(detached)" }

    /// As `Worktree.title`: the branch, or the checkout's folder name when
    /// HEAD is detached, since every detached worktree shares that branch value.
    var title: String {
        if isDetached {
            if let host { return host.snapshot.worktree.title }
            if let path = worktree?.path, !path.isEmpty { return URL(fileURLWithPath: path).lastPathComponent }
        }
        if let branch = worktree?.branch, !branch.isEmpty { return branch }
        if let name = worktree?.worktreeName, !name.isEmpty { return name }
        if let session = sessions.first { return session.title }
        if let name = consoles.first?.worktreeName, !name.isEmpty { return name }
        return consoles.first?.title ?? ""
    }

    /// Mirrors `WorktreeRowView.StatusPresentation`: the host's operation
    /// outranks waiting, waiting outranks streaming, and an idle worktree
    /// draws no chip.
    var status: WorktreeRowView.StatusPresentation? {
        if let operation = host?.snapshot.operation { return Self.status(for: operation) }
        if sessions.contains(where: { $0.status == "awaitingPermission" }) {
            return .init(note: "needs permission", colorToken: "mod", pulses: false)
        }
        if sessions.contains(where: { $0.status == "awaitingInput" }) {
            return .init(note: "needs input", colorToken: "mod", pulses: false)
        }
        if sessions.contains(where: { $0.status == "streaming" }) { return Self.running }
        return nil
    }

    /// The working tree as the host last measured it. Only a session's or a
    /// console's summary carries metrics; an idle host record is unknown.
    var dirtyState: WorktreeDirtyState {
        guard let summary = worktree, summary.metricsAvailable else { return .unknown }
        return summary.changedFileCount > 0 || summary.conflictCount > 0
            ? .dirty(fileCount: summary.changedFileCount, conflictCount: summary.conflictCount)
            : .clean
    }

    /// The host is still working on the worktree, so the row dims as a local one does.
    var isPending: Bool {
        switch host?.snapshot.operation {
        case .creating, .preparingDelete, .deleting, .archiving: true
        case .createFailed, .launchFailed, .deleteFailed, nil: false
        }
    }

    /// The host's message for a create, launch or delete that failed.
    var operationError: String? {
        switch host?.snapshot.operation {
        case .createFailed(let message), .launchFailed(let message), .deleteFailed(let message): message
        case .creating, .preparingDelete, .deleting, .archiving, nil: nil
        }
    }

    /// The newer of the worktree's own activity and its sessions', in seconds.
    var lastActivity: Double? {
        let latest = max(worktree?.lastActivity ?? 0, Double(updatedAt))
        return latest > 0 ? latest : nil
    }

    /// The wording of `WorktreeRowView.statusText`.
    static func status(for operation: WorktreeOperation) -> WorktreeRowView.StatusPresentation {
        func failed(_ verb: String, _ message: String) -> WorktreeRowView.StatusPresentation {
            .init(note: "\(verb) failed: \(message.trimmingCharacters(in: .whitespacesAndNewlines))", colorToken: "del", pulses: false)
        }
        switch operation {
        case .creating: return .init(note: "Creating…", colorToken: "fg-muted", pulses: true)
        case .preparingDelete: return .init(note: "Preparing deletion…", colorToken: "fg-muted", pulses: true)
        case .deleting: return .init(note: "Deleting…", colorToken: "fg-muted", pulses: true)
        case .archiving: return .init(note: "Archiving…", colorToken: "fg-muted", pulses: true)
        case .createFailed(let message): return failed("Create", message)
        case .launchFailed(let message): return failed("Launch", message)
        case .deleteFailed(let message): return failed("Delete", message)
        }
    }
}

struct NativePeerSidebarSnapshot: Equatable {
    let groups: [NativePeerGroup]
    let attentionRows: [RemoteSessionSummary]

    var attentionCount: Int { attentionRows.count }

    /// Inventories are keyed by peer `serverId` and shown only online. Groups
    /// keep the roster's order, which is pairing order, so a new or renamed
    /// peer never moves another peer's page in the sidebar pager.
    static func build(
        peers: [RemoteHelloPeer],
        rows: [RemoteSessionSummary],
        consoles: [String: [PeerConsoleSummary]] = [:],
        projects: [String: [RemoteProjectOption]] = [:],
        hostWorktrees: [String: [PeerHostWorktree]] = [:],
        worktreeMetrics: [String: [String: RemoteWorktreeOption]] = [:]
    ) -> Self {
        var uniqueRows: [String: [String: RemoteSessionSummary]] = [:]
        for row in rows {
            guard let owner = row.serverId,
                  !owner.isEmpty,
                  row.id.hasPrefix(owner + ":"),
                  row.id.count > owner.count + 1 else { continue }
            if let previous = uniqueRows[owner]?[row.id], previous.updatedAt > row.updatedAt {
                continue
            }
            uniqueRows[owner, default: [:]][row.id] = row
        }

        let waitingStatuses: Set<String> = ["awaitingPermission", "awaitingInput"]
        let groups = peers.map { peer -> NativePeerGroup in
            let state = NativePeerState(wireState: peer.state)
            let sessions = state.carriesSessions
                ? (uniqueRows[peer.serverId]?.values.sorted {
                    if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
                    return $0.id < $1.id
                } ?? [])
                : []
            return NativePeerGroup(
                serverId: peer.serverId,
                name: peer.name,
                icon: peer.icon ?? .laptop,
                state: state,
                sessions: sessions,
                consoles: state.carriesSessions ? consoles[peer.serverId] ?? [] : [],
                projects: state.carriesSessions ? projects[peer.serverId] ?? [] : [],
                hostWorktrees: state.carriesSessions ? hostWorktrees[peer.serverId] : nil,
                worktreeMetrics: state.carriesSessions ? worktreeMetrics[peer.serverId] ?? [:] : [:],
                attentionCount: sessions.count { waitingStatuses.contains($0.status) }
            )
        }
        let attentionRows = groups.flatMap(\.sessions).filter { waitingStatuses.contains($0.status) }
        return .init(groups: groups, attentionRows: attentionRows)
    }
}
