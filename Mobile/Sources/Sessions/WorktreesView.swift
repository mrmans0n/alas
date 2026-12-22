import AlasRemoteKit
import SwiftUI

/// How the list groups worktrees once more than one machine is paired.
enum WorktreeGrouping: String, CaseIterable {
    /// Machine, then its projects: the machine's own sidebar.
    case machine
    /// Project, merging one repository's worktrees from every machine.
    case project
}

/// List choices shared by the Worktrees and Search tabs.
@MainActor @Observable
final class WorktreesModel {
    private static let groupingKey = "worktreesGrouping"
    private static let sortKey = "worktreesSort"

    var query = ""
    var filter = RemoteSessionFilter.all
    var selectedHost: RemoteSessionCatalog.HostID?
    var collapsedHosts: Set<RemoteSessionCatalog.HostID> = []
    var grouping = UserDefaults.standard.string(forKey: groupingKey).flatMap(WorktreeGrouping.init) ?? .machine {
        didSet { UserDefaults.standard.set(grouping.rawValue, forKey: Self.groupingKey) }
    }
    var sort = UserDefaults.standard.string(forKey: sortKey).flatMap(RemoteWorktreeSort.init) ?? .lastUpdateDesc {
        didSet { UserDefaults.standard.set(sort.rawValue, forKey: Self.sortKey) }
    }
}

/// Where a tapped session lives: enough to resolve it from the hub later.
struct SessionRoute: Hashable {
    let hostID: UUID
    let sessionId: String
}

private enum WorktreesDestination: Hashable {
    case session(SessionRoute)
    case creating

    var session: SessionRoute? {
        if case .session(let route) = self { return route }
        return nil
    }
}

/// Sessions grouped by their owning machine, then repo and worktree, or by
/// project across machines.
struct WorktreesView: View {
    let hub: HostHub
    @Bindable var model: WorktreesModel
    var title = "Worktrees"
    /// True while the Search tab is selected: the field is presented, and dismissed when it leaves.
    var searchActive = false
    var onPairMac: () -> Void = {}

    @State private var path: [WorktreesDestination] = []
    /// The session in the detail column, where there is room for one (iPad).
    @State private var selected: WorktreesDestination?
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var searchPresented: Bool
    @State private var newSessionPresented = false
    @State private var newSession: NewSessionModel?
    @State private var dismissingFormForCreation = false

    init(hub: HostHub, model: WorktreesModel, title: String = "Worktrees", searchActive: Bool = false,
         onPairMac: @escaping () -> Void = {}) {
        self.hub = hub
        self.model = model
        self.title = title
        self.searchActive = searchActive
        self.onPairMac = onPairMac
        // Only the first appearance presents the field; popping back must not.
        _searchPresented = State(initialValue: searchActive)
    }

    private var filter: RemoteSessionFilter { model.filter }
    /// Only the Search tab searches; Worktrees always lists everything, under its filter.
    private var isSearch: Bool { title == "Search" }
    private var query: String { isSearch ? model.query : "" }

    private struct HostGroup: Identifiable {
        let host: RemoteSessionCatalog.Host
        let sections: [RemoteRepoSection]
        var id: RemoteSessionCatalog.HostID { host.id }
    }

    /// What the list shows, under the grouping in effect.
    private enum Listing {
        case machines([HostGroup])
        case projects([RemoteSessionCatalog.ProjectGroup], hosts: [RemoteSessionCatalog.HostID: RemoteSessionCatalog.Host])

        var isEmpty: Bool {
            switch self {
            case .machines(let groups): groups.isEmpty
            case .projects(let groups, _): groups.isEmpty
            }
        }
    }

    private var allHosts: [RemoteSessionCatalog.Host] {
        RemoteSessionCatalog.hosts(from: hub.sessionSources)
    }

    var body: some View {
        let hosts = allHosts
        // One machine has nothing to merge; its list reads the same either way.
        let scoped = hosts.filter { model.selectedHost == nil || $0.id == model.selectedHost }
        let all = scoped.flatMap(\.sections)
        let (counts, visible) = listing(scoped, grouping: hosts.count > 1 ? model.grouping : .machine)
        Group {
            if sizeClass == .regular {
                NavigationSplitView {
                    directory(hosts: hosts, all: all, counts: counts, visible: visible)
                        .disabled(showsCreation)
                } detail: {
                    // Its own stack, for the diffs and files a session pushes.
                    NavigationStack {
                        if let selected {
                            destination(selected).id(selected)
                        } else {
                            ContentUnavailableView("No session selected", systemImage: "bubble.left.and.bubble.right",
                                                   description: Text("Choose a session from the list."))
                        }
                    }
                }
            } else {
                NavigationStack(path: $path) {
                    directory(hosts: hosts, all: all, counts: counts, visible: visible)
                        .navigationDestination(for: WorktreesDestination.self, destination: destination)
                }
            }
        }
        .sheet(isPresented: $newSessionPresented, onDismiss: didDismissNewSessionForm) {
            if let newSession {
                NewSessionSheet(model: newSession, showCreatingWorktree: showCreatingWorktree)
            }
        }
        .onChange(of: newSession?.phase) { _, _ in restoreNewSessionFormIfNeeded() }
        .onChange(of: newSession?.createdRoute) { _, route in
            if let route { finishNewSession(route) }
        }
        // Split View resizes swap the hierarchy; the open session moves with it.
        .onChange(of: sizeClass) { _, size in
            if size == .regular {
                if let open = path.last { selected = open }
                path = []
            } else if let open = selected {
                path = [open]
                selected = nil
            }
        }
    }

    /// The scoped machines' worktrees under `grouping`, with the filter
    /// counts that grouping reports.
    private func listing(_ scoped: [RemoteSessionCatalog.Host],
                         grouping: WorktreeGrouping) -> ([RemoteSessionFilter: Int], Listing) {
        switch grouping {
        case .project:
            let projects = RemoteSessionCatalog.projects(from: scoped)
            return (RemoteSessionDirectory.counts(projects),
                    .projects(RemoteSessionDirectory.filter(projects, by: filter, query: query),
                              hosts: Dictionary(uniqueKeysWithValues: scoped.map { ($0.id, $0) })))
        case .machine:
            let sections = scoped.flatMap(\.sections)
            return (RemoteSessionDirectory.counts(sections), .machines(scoped.map {
                HostGroup(host: $0, sections: RemoteSessionDirectory.filter($0.sections, by: filter, query: query))
            }.filter { !$0.sections.isEmpty }))
        }
    }

    private func open(_ route: SessionRoute) {
        guard !showsCreation else { return }
        open(.session(route))
    }

    private func open(_ destination: WorktreesDestination) {
        if sizeClass == .regular {
            selected = destination
        } else if path.last != destination {
            // A double tap must not push the same transcript twice.
            path.append(destination)
        }
    }

    @ViewBuilder
    private func destination(_ destination: WorktreesDestination) -> some View {
        switch destination {
        case .session(let route):
            TranscriptScreen(hostID: route.hostID, sessionId: route.sessionId)
        case .creating:
            if let newSession {
                CreatingWorktreeTranscript(model: newSession)
            }
        }
    }

    private var showsCreation: Bool { selected == .creating || path.last == .creating }

    private func showCreatingWorktree() {
        dismissingFormForCreation = true
        open(.creating)
        newSessionPresented = false
    }

    private func didDismissNewSessionForm() {
        if dismissingFormForCreation {
            dismissingFormForCreation = false
            restoreNewSessionFormIfNeeded()
        } else if !newSessionPresented {
            newSession = nil
        }
    }

    private func restoreNewSessionFormIfNeeded() {
        guard showsCreation, !dismissingFormForCreation, let newSession,
              !newSession.isCreating, newSession.createdRoute == nil else { return }
        if selected == .creating { selected = nil }
        if path.last == .creating { path.removeLast() }
        newSessionPresented = true
    }

    private func finishNewSession(_ route: SessionRoute) {
        let formWasPresented = newSessionPresented
        newSessionPresented = false
        if showsCreation {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if selected == .creating { selected = .session(route) }
                if path.last == .creating { path[path.count - 1] = .session(route) }
            }
        } else {
            open(route)
        }
        if !formWasPresented { newSession = nil }
    }

    @ViewBuilder
    private func directory(hosts: [RemoteSessionCatalog.Host], all: [RemoteRepoSection],
                           counts: [RemoteSessionFilter: Int], visible: Listing) -> some View {
            Group {
                if hub.hosts.isEmpty {
                    ContentUnavailableView {
                        Label("No machines paired", systemImage: "laptopcomputer")
                    } description: {
                        Text("Pair a machine running Alas to see its worktrees and sessions here.")
                    } actions: {
                        Button("Pair a machine", action: onPairMac).buttonStyle(.borderedProminent)
                    }
                } else if all.isEmpty {
                    ContentUnavailableView("No sessions", systemImage: "folder",
                                           description: Text("Open sessions on your machines will show here."))
                        .safeAreaInset(edge: .top) { offlineNotice }
                } else if visible.isEmpty {
                    Group {
                        if query.trimmingCharacters(in: .whitespaces).isEmpty {
                            ContentUnavailableView(filter == .running ? "No running worktrees" : "No worktrees with changes",
                                                   systemImage: filter == .running ? "bolt.slash" : "checkmark.circle")
                        } else {
                            ContentUnavailableView.search(text: query)
                        }
                    }
                    .safeAreaInset(edge: .top) { offlineNotice }
                } else {
                    switch visible {
                    case .machines(let groups): list(groups)
                    case .projects(let groups, let hosts): projectList(groups, hosts: hosts)
                    }
                }
            }
            .navigationTitle(title)
            .modifier(SearchField(enabled: isSearch, text: $model.query, presented: $searchPresented))
            .toolbar {
                if !hosts.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        listOptions(hosts)
                    }
                }
                if !hub.hosts.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button("New session", systemImage: "plus") { startNewSession(in: []) }
                    }
                }
            }
            .onChange(of: searchActive) { _, active in searchPresented = active }
            // A forgotten Mac's transcripts pop instead of reading as ended.
            .onChange(of: hub.hosts.map(\.id)) { _, ids in
                path.removeAll { $0.session.map { !ids.contains($0.hostID) } ?? false }
                if let route = selected?.session, !ids.contains(route.hostID) { selected = nil }
            }
            .onChange(of: hosts.map(\.id), initial: true) { _, ids in
                if let selected = model.selectedHost, !ids.contains(selected) { model.selectedHost = nil }
                model.collapsedHosts.formIntersection(ids)
            }
            .safeAreaInset(edge: .bottom) {
                if !all.isEmpty { filterBar(counts) }
            }
    }

    private var revealingMatches: Bool {
        filter != .all || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func list(_ visible: [HostGroup]) -> some View {
        // One Mac needs no header of its own; with several, each gets a
        // collapsible one above its repos.
        let showsHosts = allHosts.count > 1
        let down = offline(besides: showsHosts ? Set(visible.map(\.host).filter(isOffline).map(\.id)) : [])
        return List {
            if !down.isEmpty { Section { OfflineRow(hub: hub, down: down) } }
            ForEach(visible) { group in
                let expanded = !showsHosts || revealingMatches || !model.collapsedHosts.contains(group.id)
                // The bar shares its first project's header, so the list leaves
                // no section gap between them; with no project shown it stands alone.
                if showsHosts, !expanded || group.sections.isEmpty {
                    Section { EmptyView() } header: { hostHeader(group) }
                }
                if expanded {
                    ForEach(group.sections) { section in
                        Section {
                            ForEach(RemoteSessionDirectory.attentionFirst(RemoteSessionDirectory.sorted(section.worktrees, by: model.sort))) { entry in
                                WorktreeRow(entry: entry,
                                            selectedSessionId: selectedSessionID(in: entry, on: group.host),
                                            showsAllSessions: !query.trimmingCharacters(in: .whitespaces).isEmpty,
                                            caption: { WorktreeRow.delegationCaption($0, in: group.host) }) { session in
                                    guard let target = group.host.route(for: session.id) else { return }
                                    open(SessionRoute(hostID: target.hostID, sessionId: target.sessionId))
                                }
                                .opacity(isOffline(group.host) ? 0.5 : 1)
                            }
                        } header: {
                            VStack(spacing: 0) {
                                if showsHosts, section.id == group.sections.first?.id { hostHeader(group) }
                                repoHeader(section, presets: section.isNoProject ? [] : presets([(hostID: group.host.id, projectId: section.worktrees.lazy.compactMap(\.projectId).first,
                                                                        projectName: section.title, worktreeId: section.worktrees.first?.id)]))
                            }
                            .listRowInsets(EdgeInsets())
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .contentMargins(.bottom, 56, for: .scrollContent)
    }

    private func projectList(_ groups: [RemoteSessionCatalog.ProjectGroup],
                             hosts: [RemoteSessionCatalog.HostID: RemoteSessionCatalog.Host]) -> some View {
        let down = offline(besides: [])
        // Every paired machine's icon, scoped or not: a row's mark must mean the same under any filter.
        let icons = allHosts.map(\.icon)
        return List {
            if !down.isEmpty { Section { OfflineRow(hub: hub, down: down) } }
            ForEach(groups) { group in
                // A project on one machine names it once, in its header; one
                // on several names each row's.
                let spansMachines = group.hostIDs.count > 1
                Section {
                    ForEach(RemoteSessionDirectory.attentionFirst(RemoteSessionDirectory.sorted(group.rows, by: model.sort))) { row in
                        let host = hosts[row.hostID]
                        WorktreeRow(entry: row.worktree,
                                    machine: spansMachines
                                        ? RemoteMachineMark.mark(icon: row.hostIcon, name: row.hostName, among: icons) : nil,
                                    selectedSessionId: host.flatMap { selectedSessionID(in: row.worktree, on: $0) },
                                    showsAllSessions: !query.trimmingCharacters(in: .whitespaces).isEmpty,
                                    caption: { WorktreeRow.delegationCaption($0, in: host) }) { session in
                            guard let target = host?.route(for: session.id) else { return }
                            open(SessionRoute(hostID: target.hostID, sessionId: target.sessionId))
                        }
                        .opacity(hosts[row.hostID].map(isOffline) == true ? 0.5 : 1)
                    }
                } header: {
                    repoHeader(group.title, icon: group.rows.lazy.compactMap { $0.worktree.summary?.projectIcon }.first,
                               worktrees: group.rows.map(\.worktree),
                               detail: spansMachines ? "\(group.hostIDs.count) machines" : group.rows.first?.hostName,
                               isNoProject: group.isNoProject,
                               presets: group.isNoProject ? [] : presets(group.placements.map { placement in
                                   (hostID: placement.hostID, projectId: Optional(placement.projectId),
                                    // That machine's name for the project, which may differ from the header's.
                                    projectName: group.rows.first { $0.hostID == placement.hostID }?.worktree.summary?.projectName ?? group.title,
                                    worktreeId: Optional(placement.worktreeId))
                               }))
                }
            }
        }
        .listStyle(.plain)
        .contentMargins(.bottom, 56, for: .scrollContent)
    }

    private func repoHeader(_ section: RemoteRepoSection, presets: [NewSessionPreset]) -> some View {
        repoHeader(section.title, icon: section.worktrees.lazy.compactMap { $0.summary?.projectIcon }.first,
                   worktrees: section.worktrees, detail: nil, isNoProject: section.isNoProject, presets: presets)
    }

    /// Every icon image the lists carry. A list sends each once, on one
    /// session, which need not be the one its worktree's summary came from.
    private var iconImages: [String: Data] {
        RemoteProjectIcon.images(in: allHosts.lazy.flatMap(\.sections).flatMap(\.worktrees)
            .flatMap { $0.activeSessions + $0.closedSessions }.compactMap(\.worktree))
    }

    private func startNewSession(in presets: [NewSessionPreset]) {
        guard newSession == nil else { return }
        newSession = NewSessionModel(hub: hub, presets: presets)
        newSessionPresented = true
    }

    /// A project's machines as the paired connections the sheet talks to;
    /// one reached only through a relay can't start sessions from here.
    private func presets(_ placements: [(hostID: RemoteSessionCatalog.HostID, projectId: String?, projectName: String,
                                         worktreeId: String?)]) -> [NewSessionPreset] {
        placements.compactMap { placement in
            guard let projectId = placement.projectId else { return nil }
            let paired: UUID? = switch placement.hostID {
            case .pairing(let id): hub.hosts.contains { $0.id == id } ? id : nil
            case .server(let serverId): hub.hosts.first { $0.serverId == serverId }?.id
            }
            return paired.map {
                NewSessionPreset(hostID: $0, projectId: projectId, projectName: placement.projectName,
                                 worktreeId: placement.worktreeId)
            }
        }
    }

    private func repoHeader(_ title: String, icon: RemoteProjectIcon?, worktrees: [RemoteWorktreeEntry], detail: String?,
                            isNoProject: Bool = false, presets: [NewSessionPreset]) -> some View {
        ProjectSectionHeader(title: title, icon: icon, images: iconImages, glance: RemoteProjectGlance(worktrees),
                             detail: detail, isNoProject: isNoProject, onNewSession: presets.isEmpty ? nil : { startNewSession(in: presets) })
    }

    /// The catalog's id for a paired machine: its server id once known.
    private func catalogID(_ host: PairedHost) -> RemoteSessionCatalog.HostID {
        host.serverId.map { .server($0) } ?? .pairing(host.id)
    }

    private func isOffline(_ host: RemoteSessionCatalog.Host) -> Bool {
        host.isUnreachable(pairingOffline: hub.hosts.contains { catalogID($0) == host.id && hub.state(of: $0.id) == .offline },
                           isOffline: { hub.state(of: $0) == .offline })
    }

    /// Paired machines whose connection is down, other than those whose own
    /// header already says so; a relayed one's pairing is still worth flagging.
    private func offline(besides headed: Set<RemoteSessionCatalog.HostID>) -> [PairedHost] {
        hub.hosts.filter { hub.state(of: $0.id) == .offline && !headed.contains(catalogID($0)) }
    }

    /// For an empty list, which has no rows to sit among.
    private var offlineNotice: some View {
        OfflineRow(hub: hub, down: offline(besides: [])).padding(.horizontal, 20).padding(.vertical, 8)
    }

    private func hostHeader(_ group: HostGroup) -> some View {
        let collapsed = model.collapsedHosts.contains(group.id) && !revealingMatches
        return MachineSectionHeader(
            icon: group.host.icon, name: group.host.name, offline: isOffline(group.host),
            // Every worktree on the machine, as its count is, whatever the filter shows.
            glance: RemoteProjectGlance(group.host.sections.flatMap(\.worktrees)),
            collapsed: collapsed, togglesDisabled: revealingMatches,
            onToggle: {
                if !model.collapsedHosts.insert(group.id).inserted {
                    model.collapsedHosts.remove(group.id)
                }
            },
            onReconnect: { hub.connectAll() })
    }

    /// How to sort and group, and which machines to show. One machine has
    /// nothing to group or pick, so it only sorts.
    private func listOptions(_ hosts: [RemoteSessionCatalog.Host]) -> some View {
        let several = hosts.count > 1
        let shown = hosts.first { $0.id == model.selectedHost }?.name ?? "All machines"
        return Menu {
            Picker("Sort by", systemImage: "arrow.up.arrow.down", selection: $model.sort) {
                ForEach(RemoteWorktreeSort.allCases, id: \.self) { Text(Self.title(for: $0)).tag($0) }
            }
            .pickerStyle(.menu)
            if several {
                Picker("Group by", selection: $model.grouping) {
                    Label("Machine", systemImage: "desktopcomputer").tag(WorktreeGrouping.machine)
                    Label("Project", systemImage: "folder").tag(WorktreeGrouping.project)
                }
                .pickerStyle(.inline)
                Picker("Show", selection: $model.selectedHost) {
                    Text("All machines").tag(RemoteSessionCatalog.HostID?.none)
                    ForEach(hosts) { host in
                        Label { Text(host.name) } icon: { PeerIconView(icon: host.icon) }
                            .tag(Optional(host.id))
                    }
                }
                .pickerStyle(.inline)
            }
        } label: {
            if several {
                Label(shown, systemImage: "line.3.horizontal.decrease")
                    .labelStyle(.titleAndIcon)
                    .lineLimit(1)
            } else {
                Label("Sort", systemImage: "arrow.up.arrow.down")
            }
        }
        .accessibilityLabel("List options")
        .accessibilityValue(several
            ? "Grouped by \(model.grouping == .machine ? "machine" : "project"), \(shown)"
            : Self.title(for: model.sort))
    }

    private static func title(for sort: RemoteWorktreeSort) -> String {
        switch sort {
        case .lastUpdateDesc: "Recently updated"
        case .lastUpdateAsc: "Least recently updated"
        case .creationDesc: "Newest"
        case .creationAsc: "Oldest"
        case .branchAsc: "Branch name"
        }
    }

    private func selectedSessionID(in entry: RemoteWorktreeEntry, on host: RemoteSessionCatalog.Host) -> String? {
        guard let selected = selected?.session else { return nil }
        return entry.activeSessions.first { session in
            guard let route = host.route(for: session.id) else { return false }
            return selected == SessionRoute(hostID: route.hostID, sessionId: route.sessionId)
        }?.id
    }

    private func filterBar(_ counts: [RemoteSessionFilter: Int]) -> some View {
        Picker("Filter", selection: $model.filter) {
            Text("All \(counts[.all] ?? 0)").tag(RemoteSessionFilter.all)
            Text("Running \(counts[.running] ?? 0)").tag(RemoteSessionFilter.running)
            Text("Dirty \(counts[.dirty] ?? 0)").tag(RemoteSessionFilter.dirty)
        }
        .pickerStyle(.segmented)
        .padding(4)
        .glassEffect(.regular, in: Capsule())
        .padding(.horizontal, 24)
        .padding(.bottom, 4)
    }
}

/// `searchable` on the Search tab only: the tab is the app's one search field.
private struct SearchField: ViewModifier {
    let enabled: Bool
    @Binding var text: String
    @Binding var presented: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.searchable(text: $text, isPresented: $presented)
        } else {
            content
        }
    }
}

/// A project's section header: its icon and name over a roll-up of its
/// worktrees, on a wash of the project's colour.
struct ProjectSectionHeader: View {
    let title: String
    let icon: RemoteProjectIcon?
    let images: [String: Data]
    let glance: RemoteProjectGlance
    /// The machine holding it, or how many do.
    let detail: String?
    /// The Mac's "No project" entry: its sessions start in the home folder, so it draws as one.
    var isNoProject = false
    let onNewSession: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if isNoProject {
                Image(systemName: "square.dashed")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.secondary)
                    .frame(width: 30, height: 30)
                    .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 30 * 0.29, style: .continuous))
                    .accessibilityHidden(true)
            } else {
                ProjectTile(icon: icon, name: title, images: images, size: 30)
            }
            VStack(alignment: .leading, spacing: 1) {
                // Concrete colours, not hierarchical styles: a section header dims those a level.
                Text(title)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                // A crowded line gives up the machine, then the review count, before it truncates.
                ViewThatFits(in: .horizontal) {
                    glanceLine(detail: detail, showsReview: true)
                    glanceLine(detail: nil, showsReview: true)
                    // The last resort truncates rather than spill over the button.
                    glanceLine(detail: nil, showsReview: false, fixed: false)
                }
                .font(.caption)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let onNewSession {
                Button("New session in \(title)", systemImage: "plus.circle", action: onNewSession)
                    .labelStyle(.iconOnly)
                    .font(.title3)
                    .foregroundStyle(.tint)
                    .buttonStyle(.borderless)
                    .padding(.top, 3)
                    // Offered as the header's action instead, since the header reads as one element.
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background {
            ProjectHeaderWash(tint: isNoProject ? .gray : ProjectTile.washColor(icon: icon, name: title, images: images))
        }
        .listRowInsets(EdgeInsets())
        .textCase(nil)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityActions {
            if let onNewSession {
                Button("New session in \(title)", action: onNewSession)
            }
        }
    }

    /// "3 worktrees · 1 working · 1 needs you · 1 in review · mini.local".
    private func glanceLine(detail: String?, showsReview: Bool, fixed: Bool = true) -> some View {
        HStack(spacing: 5) {
            if isNoProject {
                Text("~").monospaced().foregroundStyle(Color.secondary).accessibilityLabel("Home folder")
            } else {
                Text(glance.worktrees == 1 ? "1 worktree" : "\(glance.worktrees) worktrees")
                    .foregroundStyle(Color.secondary)
            }
            if glance.isIdle {
                separator
                Text("idle").foregroundStyle(Color.secondary)
            }
            if glance.working > 0 {
                separator
                term("\(glance.working) working", dot: .blue, color: Color.secondary)
            }
            if glance.needsYou > 0 {
                separator
                term("\(glance.needsYou) needs you", dot: .orange, color: .orange).fontWeight(.semibold)
                    // Kept whole longest: it's the term that asks for you.
                    .layoutPriority(1)
            }
            if showsReview, glance.inReview > 0 {
                separator
                Text("\(glance.inReview) in review").foregroundStyle(Color.secondary)
            }
            if let detail {
                separator
                Text(detail).foregroundStyle(Color.secondary)
            }
        }
        .lineLimit(1)
        .fixedSize(horizontal: fixed, vertical: false)
    }

    private var separator: some View {
        Text("·").foregroundStyle(Color(uiColor: .tertiaryLabel)).accessibilityHidden(true)
    }

    private func term(_ text: String, dot: Color, color: Color) -> some View {
        HStack(spacing: 3) {
            Circle().fill(dot).frame(width: 6, height: 6).accessibilityHidden(true)
            Text(text).foregroundStyle(color)
        }
    }
}

/// A machine's section header in Machine grouping: a neutral full-width
/// bar, the list's top level, with what needs you as counts on the right.
/// It takes no colour, so the project washes under it stay the colour.
struct MachineSectionHeader: View {
    let icon: PeerIcon
    let name: String
    let offline: Bool
    let glance: RemoteProjectGlance
    let collapsed: Bool
    let togglesDisabled: Bool
    let onToggle: () -> Void
    let onReconnect: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onToggle) {
                HStack(spacing: 8) {
                    PeerIconView(icon: icon)
                        .font(.title3)
                    Text(name)
                        .font(.title2.weight(.bold))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if offline {
                        Text("Offline").font(.caption).foregroundStyle(Color.secondary)
                    } else if glance.working == 0 && glance.needsYou == 0 {
                        Text(glance.worktrees == 1 ? "1 worktree" : "\(glance.worktrees) worktrees")
                            .font(.caption).foregroundStyle(Color.secondary)
                    } else {
                        if glance.working > 0 { chip(glance.working, color: .blue) }
                        if glance.needsYou > 0 { chip(glance.needsYou, color: .orange) }
                    }
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.secondary)
                }
                // Concrete colours: a section header dims hierarchical styles a level.
                .foregroundStyle(Color.primary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(togglesDisabled)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityValue(collapsed ? "Collapsed" : "Expanded")
            if offline {
                Button("Reconnect", action: onReconnect)
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background {
            // Opaque under the grey, since a pinned header floats over the rows.
            Rectangle().fill(Color(uiColor: .systemBackground))
                .overlay { Color(uiColor: .tertiarySystemFill) }
                .overlay(alignment: .top) { hairline }
                .overlay(alignment: .bottom) { hairline }
                .accessibilityHidden(true)
        }
        .listRowInsets(EdgeInsets())
        .textCase(nil)
        .accessibilityAddTraits(.isHeader)
    }

    private var hairline: some View {
        Rectangle().fill(Color(uiColor: .separator)).frame(height: 1 / 3)
    }

    private func chip(_ count: Int, color: Color) -> some View {
        HStack(spacing: 3) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text("\(count)").monospacedDigit()
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(color)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(color.opacity(0.16), in: Capsule())
        .accessibilityHidden(true)
    }

    private var accessibilityLabel: String {
        var parts = [name]
        if offline { parts.append("Offline") }
        parts.append(glance.worktrees == 1 ? "1 worktree" : "\(glance.worktrees) worktrees")
        if glance.working > 0 { parts.append("\(glance.working) working") }
        if glance.needsYou > 0 { parts.append("\(glance.needsYou) needs you") }
        return parts.joined(separator: ", ")
    }
}

/// A project header's wash: its colour behind the icon, fading out by
/// mid-row. Opaque underneath, since a pinned header floats over the rows.
private struct ProjectHeaderWash: View {
    let tint: Color
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        // A colour reads stronger on white than on black, so light mode takes less.
        let strength = colorScheme == .dark ? 0.26 : 0.16
        Rectangle()
            .fill(Color(uiColor: .systemBackground))
            .overlay {
                LinearGradient(stops: [.init(color: tint.opacity(strength), location: 0),
                                       .init(color: tint.opacity(0), location: 0.7)],
                               startPoint: .leading, endPoint: .trailing)
            }
            .accessibilityHidden(true)
    }
}
