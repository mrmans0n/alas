import AlasRemoteKit
import SwiftUI

/// The session's pull request as the Mac's Ship popover shows it: the request's header, checks and
/// threads, or a stack's entries, the shepherd's state and switches; Ship with Agent without one.
/// A session shipping several branches opens on their list, as the Mac's popover does.
struct ShepherdSheet: View {
    let workspace: SessionWorkspace
    let isBusy: Bool
    @Environment(\.dismiss) private var dismiss
    /// Shows a refusal on the pill, which outlives this sheet.
    let reportError: (String) -> Void
    @State private var path: [Route] = []

    enum Route: Hashable {
        /// One of the session's ships, by request number.
        case ship(Int)
        /// Ship with Agent for the checked-out branch, which ships nothing yet.
        case checkedOut
    }

    var body: some View {
        let shepherd = workspace.shepherd
        NavigationStack(path: $path) {
            Group {
                if let ships = shepherd?.ships {
                    ShipsList(ships: ships, workspace: workspace, run: run)
                } else if let shepherd {
                    ShipForm(shepherd: shepherd, workspace: workspace, run: run)
                        .navigationTitle(shepherd.number ?? "Ship")
                } else {
                    unbound
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .ship(let number):
                    if let ship = workspace.shepherd?.ships?.first(where: { $0.requestNumber == number }) {
                        ShipForm(shepherd: ship, workspace: workspace, run: run)
                            .navigationTitle(ship.number ?? "Ship")
                    } else {
                        // Stopped or finished since: the list no longer carries it.
                        ContentUnavailableView("No Longer Shipping", systemImage: "checkmark.circle")
                    }
                case .checkedOut:
                    unbound
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear { workspace.refreshShepherd() }
    }

    private var unbound: some View {
        UnboundShipForm(workspace: workspace, isBusy: isBusy, ship: ship)
            .navigationTitle(workspace.shipsStack ? "Ship Stack" : "Ship")
    }

    private func run(_ action: RemoteShepherdAction, _ ship: RemoteShepherd) {
        Task {
            if let refusal = await workspace.shepherd(action, requestNumber: ship.requestNumber) { reportError(refusal) }
        }
    }

    private func ship() {
        Task {
            if let refusal = await workspace.shepherd(.ship) {
                reportError(refusal)
            } else {
                dismiss()
            }
        }
    }
}

// MARK: - Ships list

/// The session's ships, most urgent first; a row opens its Ship, and offers Resume inline when it can.
private struct ShipsList: View {
    let ships: [RemoteShepherd]
    let workspace: SessionWorkspace
    let run: (RemoteShepherdAction, RemoteShepherd) -> Void

    var body: some View {
        Form {
            Section {
                ForEach(ships, id: \.requestNumber) { ship in
                    if let number = ship.requestNumber {
                        NavigationLink(value: ShepherdSheet.Route.ship(number)) { row(ship) }
                    }
                }
            }
            if !ships.contains(where: { $0.isCheckedOut == true }) {
                Section {
                    NavigationLink(value: ShepherdSheet.Route.checkedOut) {
                        Label("Ship the Checked-Out Branch",
                              systemImage: workspace.shipsStack ? "square.stack.3d.up.fill" : "paperplane.fill")
                    }
                }
            }
        }
        .navigationTitle("Ships · \(ships.count)")
    }

    private func row(_ ship: RemoteShepherd) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: ShepherdPill.badgeSymbol(ship.badge))
                .foregroundStyle(ShepherdPill.color(ship.badge))
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(ship.number ?? "").font(.body.monospaced().weight(.semibold))
                    if let title = ship.detail?.title { Text(title).lineLimit(1) }
                }
                Text(ship.phaseLine ?? ship.tooltip)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if ship.isCheckedOut == true {
                    // Text, not a Label: a Form spaces a Label's icon as a row's.
                    (Text(Image(systemName: "arrow.triangle.branch")) + Text(" Checked out"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 0)
            if ship.resumable == true, !ship.isFinished {
                Button("Resume") { run(.resume, ship) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(workspace.shepherdRunning != nil)
            }
        }
    }
}

// MARK: - One ship

/// A request's header, checks, threads, state and switches, or a stack's entries.
private struct ShipForm: View {
    let shepherd: RemoteShepherd
    let workspace: SessionWorkspace
    let run: (RemoteShepherdAction, RemoteShepherd) -> Void

    var body: some View {
        Form {
            if let detail = shepherd.detail, let entries = detail.stackEntries {
                stackHeader(detail)
                StackEntriesSection(entries: entries)
                statusSection(detail: detail, isStack: true)
            } else if let detail = shepherd.detail {
                RequestHeaderSection(detail: detail)
                ChecksSection(checks: detail.checks)
                if detail.openThreads != nil { reviewsSection(detail) }
                statusSection(detail: detail, isStack: false)
            } else {
                statusSection(detail: nil, isStack: false)
            }
            actionsSection
        }
    }

    private func stackHeader(_ detail: RemoteShepherd.Detail) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 2) {
                Text(detail.branch ?? "Stack").font(.headline)
                Text(detail.provider).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func reviewsSection(_ detail: RemoteShepherd.Detail) -> some View {
        Section("Reviews") {
            Label(Self.reviewLine(open: detail.openThreads ?? 0, trusted: detail.trustedThreads ?? 0),
                  systemImage: "text.bubble")
        }
    }

    /// `ShepherdPopover.reviewLines`' wording.
    private static func reviewLine(open: Int, trusted: Int) -> String {
        open == 0
            ? "No open review threads"
            : "\(open) open thread\(open == 1 ? "" : "s"), \(trusted) from trusted reviewers"
    }

    @ViewBuilder
    private func statusSection(detail: RemoteShepherd.Detail?, isStack: Bool) -> some View {
        let disabled = shepherd.isFinished || workspace.shepherdRunning != nil
        Section {
            Label {
                Text(shepherd.phaseLine ?? shepherd.tooltip)
            } icon: {
                Image(systemName: ShepherdPill.badgeSymbol(shepherd.badge))
                    .foregroundStyle(ShepherdPill.color(shepherd.badge))
            }
            if let detail, detail.fixAttempts > 0, detail.fixAttemptBudget > 0 {
                Text("Attempt \(detail.fixAttempts) of \(detail.fixAttemptBudget)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if detail == nil, shepherd.phaseLine != nil, !shepherd.tooltip.isEmpty {
                Text(shepherd.tooltip).font(.subheadline).foregroundStyle(.secondary)
            }
        } header: {
            Text("Status")
        } footer: {
            if isStack {
                Text("The stack lands with Land in the stack drawer; the shepherd never merges it.")
            }
        }
        if shepherd.autoFix != nil || shepherd.autoMerge != nil {
            Section {
                if let autoFix = shepherd.autoFix {
                    Toggle("Auto-fix", isOn: Binding(
                        get: { autoFix }, set: { run($0 ? .enableAutoFix : .disableAutoFix, shepherd) }))
                        .disabled(disabled)
                }
                if let autoMerge = shepherd.autoMerge {
                    Toggle("Auto-merge", isOn: Binding(
                        get: { autoMerge }, set: { run($0 ? .enableAutoMerge : .disableAutoMerge, shepherd) }))
                        .disabled(disabled)
                }
            } footer: {
                Text("Auto-fix sends CI failures, conflicts and reviewer threads back to this session. "
                    + "Auto-merge squash-merges once checks, reviewers and the head are settled.")
            }
        }
    }

    @ViewBuilder
    private var actionsSection: some View {
        let actions = RemoteShepherd.offered(for: shepherd)
        if !actions.isEmpty {
            Section {
                ForEach(actions, id: \.self) { action in
                    Button(role: action == .stop ? .destructive : nil) { run(action, shepherd) } label: {
                        Label(action == .stop ? "Stop Shepherding" : "Resume",
                              systemImage: action == .stop ? "stop" : "play")
                    }
                    .disabled(workspace.shepherdRunning != nil)
                }
            }
        }
    }
}

/// Ship with Agent, for a session or branch that ships nothing yet.
private struct UnboundShipForm: View {
    let workspace: SessionWorkspace
    let isBusy: Bool
    let ship: () -> Void

    var body: some View {
        let invites = !isBusy
        Form {
            Section {
                Text(workspace.shipsStack
                    ? "The agent publishes every stack entry as its own pull request."
                    : "The agent writes the description and opens the pull request on the code host.")
                Text("Alas watches CI and reviews, and sends failures back to this session.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Button(action: ship) {
                    HStack {
                        Spacer()
                        if workspace.shepherdRunning == .ship {
                            ProgressView()
                        } else {
                            Label("Ship with Agent",
                                  systemImage: workspace.shipsStack ? "square.stack.3d.up.fill" : "paperplane.fill")
                                .fontWeight(.semibold)
                        }
                        Spacer()
                    }
                }
                .disabled(!invites || workspace.shepherdRunning != nil)
            } footer: {
                if isBusy { Text("Available after the current turn") }
            }
        }
    }
}

// MARK: - Sections

/// The request's title, route and a link to it; the number is the sheet's title.
private struct RequestHeaderSection: View {
    let detail: RemoteShepherd.Detail

    var body: some View {
        let caption = [detail.branch, detail.headSHA.map { String($0.prefix(7)) }, detail.provider]
            .compactMap { $0 }
            .joined(separator: " · ")
        Section {
            VStack(alignment: .leading, spacing: 4) {
                if let title = detail.title {
                    Text(title).font(.body.weight(.semibold))
                }
                Text(caption)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if let url = detail.url {
                Link(destination: url) {
                    Label("Open \(detail.requestLabel) in Browser", systemImage: "arrow.up.right.square")
                }
            }
        }
    }
}

/// The checks folded behind one summary line, which opens on them failing first. Folded from the
/// start, so a long list never pushes the status and switches out of sight.
private struct ChecksSection: View {
    let checks: [RemoteShepherd.Check]?
    @State private var expanded = false

    var body: some View {
        Section("Checks") {
            if let checks {
                if let summary = RemoteShepherd.summarize(checks) {
                    DisclosureGroup(isExpanded: $expanded) {
                        ForEach(Array(summary.ordered.enumerated()), id: \.offset) { _, check in
                            row(check)
                        }
                    } label: {
                        Label {
                            Text(summary.line)
                        } icon: {
                            Image(systemName: Self.symbol(summary.bucket)).foregroundStyle(Self.tint(summary.bucket))
                        }
                    }
                } else {
                    Label("No CI checks", systemImage: "checkmark.seal")
                }
            } else {
                Label("Waiting for the first status check.", systemImage: "hourglass")
            }
        }
    }

    @ViewBuilder
    private func row(_ check: RemoteShepherd.Check) -> some View {
        let label = HStack {
            Label {
                Text(check.name).foregroundStyle(.primary)
            } icon: {
                Image(systemName: Self.symbol(check.bucket)).foregroundStyle(Self.tint(check.bucket))
            }
            if check.url != nil {
                Spacer(minLength: 4)
                Image(systemName: "arrow.up.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        if let url = check.url {
            // The row's tint would color every check name as a link.
            Link(destination: url) { label }.tint(.primary)
        } else {
            label
        }
    }

    private static func symbol(_ bucket: String) -> String {
        switch bucket {
        case "pass": "checkmark.circle.fill"
        case "fail", "cancel": "xmark.circle.fill"
        case "pending", "unknown": "clock"
        default: "minus.circle"
        }
    }

    private static func tint(_ bucket: String) -> Color {
        switch bucket {
        case "pass": .green
        case "fail", "cancel": .red
        case "pending", "unknown": .yellow
        default: .secondary
        }
    }
}

/// A shepherded stack's entries, highest position first as the host sends them.
private struct StackEntriesSection: View {
    let entries: [RemoteShepherd.StackEntry]

    var body: some View {
        Section("Entries") {
            ForEach(entries, id: \.number) { entry in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: ShepherdPill.badgeSymbol(entry.badge))
                        .foregroundStyle(ShepherdPill.color(entry.badge))
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("\(entry.position)").foregroundStyle(.secondary).monospacedDigit()
                            if let url = entry.url {
                                Link(entry.number, destination: url).font(.body.monospaced())
                            } else {
                                Text(entry.number).font(.body.monospaced())
                            }
                            Text(entry.title).lineLimit(1)
                        }
                        Text(entry.phaseLine).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}
