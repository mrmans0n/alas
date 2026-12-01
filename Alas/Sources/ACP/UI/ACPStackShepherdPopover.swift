import SwiftUI

/// What the toolbar knows about one session's gg stack: the session's own
/// stack record, another session's live one for the same worktree, and the
/// shepherd's latest reads of the entries' requests.
@MainActor
struct StackShepherdSessionContext {
    let record: StackShepherdRecord?
    /// A live record a different session owns in this worktree.
    let otherRecord: StackShepherdRecord?
    let requests: [Int: ReviewRequest]
    /// `StackShepherdPolicy`'s ready gate from the latest poll.
    let gatePasses: Bool

    init(sessionID: String, worktree: Worktree, state: AppState) {
        let shepherd = state.stackShepherd
        let currentStack = state.shepherdStackName(for: worktree)
        let own = shepherd.record(forSession: sessionID, worktreeID: worktree.id, currentStackName: currentStack)
        record = own
        // Only the stack the worktree is on can be taken over from here: the
        // button binds that stack, whatever else the worktree has records for.
        if own == nil, let currentStack,
           let other = shepherd.liveRecord(forWorktree: worktree.id, stackName: currentStack),
           other.sessionID != sessionID {
            otherRecord = other
        } else {
            otherRecord = nil
        }
        let bound = own ?? otherRecord
        requests = bound.flatMap { shepherd.requests[$0.id] } ?? [:]
        gatePasses = bound.flatMap { shepherd.gatePasses[$0.id] } ?? false
    }

    var presentation: ShepherdPresentation {
        .make(stack: record, requests: requests, gatePasses: gatePasses)
    }
}

/// The Ship popover for a gg stack worktree: every entry's request and the
/// shepherd's state once bound, else Ship stack or Shepherd stack.
struct StackShepherdPopover: View {
    @Environment(\.designScale) private var scale
    let session: ACPSession
    @ObservedObject var transcript: ACPTranscript
    let worktree: Worktree
    let state: AppState
    let onClose: () -> Void
    @Environment(\.theme) private var theme
    @State private var stack: GGStack?
    @State private var isLoading = true
    @State private var rules: ShepherdRules = .none
    @State private var rulesUnreadable = false
    /// Ship stack's line: ships through this position; `.max` ships it all.
    @State private var shipThrough = Int.max
    @State private var opensDrafts = false
    /// Ship more's line over the held-back entries.
    @State private var moreShipThrough = Int.max
    @State private var moreOpensDrafts = false
    @State private var isShippingMore = false
    /// This ship's review before push lever; nil until the user flips it,
    /// which reads the Settings default.
    @State private var shipReviewEnabled: Bool?
    /// This ship's reviewer; nil uses the project's or Settings' reviewer.
    @State private var shipReviewer: ReviewerChoice?

    private var isBusy: Bool { transcript.streamingState != .idle }

    var body: some View {
        let context = StackShepherdSessionContext(sessionID: session.id, worktree: worktree, state: state)
        let review = ShipReviewContext(sessionID: session.id, worktree: worktree, state: state, ownerAgentID: session.agentId)
        VStack(alignment: .leading, spacing: 0) {
            // A stack review held by a later Ship stack leads until it settles;
            // then the bound stack returns.
            if let held = review.heldShip(stack: true), context.record == nil || held.phase != .idle {
                reviewingContent(held: held, review: review)
            } else if let record = context.record {
                boundContent(record: record, context: context)
            } else {
                unboundContent(context: context, review: review)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 340)
        .background(theme.color("bg-1"))
        .task(id: session.id) { await load() }
    }

    /// Read-only: the UI never runs the shepherd policy.
    private func load() async {
        let settings = state.projectsManager.projects.first(where: { $0.id == worktree.projectId })?.shepherd
        do {
            rules = try await ShepherdRulesResolver.load(worktreePath: worktree.path, projectSettings: settings)
            rulesUnreadable = false
        } catch {
            rules = .none
            rulesUnreadable = true
        }
        stack = try? await state.stackShepherd.effects?.loadStack(worktree.path)
        isLoading = false
    }

    // MARK: Bound

    @ViewBuilder
    private func boundContent(record: StackShepherdRecord, context: StackShepherdSessionContext) -> some View {
        let presentation = context.presentation
        // Retained requests can reuse positions after landing. Only gg's
        // current entries have meaningful positions in the stack.
        let entries = StackShepherdPolicy.statusEntries(of: record, stack: stack, now: Date())
            .compactMap { entry -> StackShepherdEntry? in
                guard entry.requestNumber != nil, let shepherd = entry.shepherd else { return nil }
                guard stack?.name == record.id.stackName || !shepherd.phase.isTerminal else { return nil }
                return StackShepherdEntry(
                    entryID: entry.entryID, position: entry.position, title: entry.title, shepherd: shepherd
                )
            }
        header(name: record.id.stackName, detail: "\(record.base) · \(record.remote.kind.displayName)")
        Divider().background(theme.color("line"))
        VStack(alignment: .leading, spacing: scale.space[2]) {
            ForEach(entries.reversed(), id: \.requestNumber) { entry in
                entryRow(entry, record: record, context: context)
            }
        }
        .padding(.horizontal, scale.space[3])
        .padding(.vertical, scale.space[2])
        shipMoreSection(record: record)
        Divider().background(theme.color("line"))
        VStack(alignment: .leading, spacing: scale.space[2]) {
            HStack(alignment: .firstTextBaseline, spacing: scale.space[2]) {
                Image(systemName: presentation.badge.symbolName)
                    .font(scale.caption.font(weight: .semibold))
                    .foregroundStyle(presentation.badge.color(theme: theme))
                Text(presentation.phaseLine)
                    .font(scale.meta.font(weight: .medium))
                    .foregroundStyle(theme.color("fg"))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            HStack(spacing: scale.space[1]) {
                Text("Attempt \(record.fixAttempts) of \(record.fixAttemptBudget)")
                Stepper(
                    "Fix attempts",
                    value: Binding(
                        get: { record.fixAttemptBudget },
                        set: { state.stackShepherd.setMaxFixAttempts($0, for: record.id) }
                    ),
                    in: ShepherdDefaults.fixAttemptRange
                )
                .labelsHidden()
                .controlSize(.mini)
                .disabled(record.isFinished)
                .help("Fix prompts each entry gets before the shepherd stops and asks for you")
                Text("· Rules: \(rulesUnreadable ? "unreadable" : rules.sourceLabel ?? "none")")
            }
            .font(scale.caption.font(weight: .regular))
            .foregroundStyle(theme.color("fg-muted"))
            ShepherdSwitchRow(
                title: "Auto-fix",
                detail: "CI failures, conflicts and reviewer threads in any entry go back to this session as one turn",
                isOn: record.autoFix,
                isDisabled: record.isFinished
            ) { isOn in
                state.stackShepherd.setAutoFix(isOn, for: record.id)
            }
            Text("The stack lands with Land in the stack drawer; the shepherd never merges it.")
                .font(scale.caption.font(weight: .regular))
                .foregroundStyle(theme.color("fg-muted"))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, scale.space[3])
        .padding(.vertical, scale.space[2])
        Divider().background(theme.color("line"))
        footer(record: record)
    }

    /// The entries the shepherded stack holds back, with the same line as
    /// Ship stack. Ship more syncs them straight away: they are committed
    /// already, so no agent turn is needed.
    @ViewBuilder
    private func shipMoreSection(record: StackShepherdRecord) -> some View {
        if Self.canChooseEntries, let stack, stack.name == record.id.stackName,
           case let heldBack = (record.shipPlan ?? .wholeStack).heldBackEntries(of: stack), !heldBack.isEmpty {
            let through = StackShipPlan.snap(moreShipThrough, to: StackShipPlan.linePositions(in: heldBack))
            let shipped = heldBack.filter { $0.position <= through }.count
            Divider().background(theme.color("line"))
            VStack(alignment: .leading, spacing: scale.space[2]) {
                Text("Held back · \(heldBack.count)")
                    .font(scale.caption.font(weight: .semibold))
                    .foregroundStyle(theme.color("fg-dim"))
                    .textCase(.uppercase)
                StackShipLinePicker(entries: heldBack, kind: record.remote.kind, shipThrough: $moreShipThrough, opensDrafts: moreOpensDrafts)
                draftsSwitch(isOn: $moreOpensDrafts)
                AlasButton(
                    title: isShippingMore ? "Shipping…" : "Ship \(shipped) more",
                    icon: ACPShepherdButton.stackShipSymbol,
                    fillsWidth: true
                ) {
                    shipMore(stack: stack, through: through)
                }
                .disabled(isBusy || isShippingMore)
                .opacity(isBusy || isShippingMore ? 0.45 : 1)
                .help(isBusy
                    ? "Wait for this session's turn to end: the agent may still be changing the stack"
                    : "Publish these entries with gg sync now and shepherd them with the rest")
                .accessibilityLabel("Ship \(shipped) more entries")
            }
            .padding(.horizontal, scale.space[3])
            .padding(.vertical, scale.space[2])
        }
    }

    /// `through` is the line's position among the held-back rows, which is
    /// also where it can stop in the whole stack.
    private func shipMore(stack: GGStack, through: Int) {
        let plan = StackShipPlan(shipThroughPosition: through, of: stack, opensDrafts: moreOpensDrafts)
        isShippingMore = true
        Task {
            await state.shipMoreStack(sessionID: session.id, worktree: worktree, plan: plan)
            self.stack = try? await state.stackShepherd.effects?.loadStack(worktree.path)
            moreShipThrough = .max
            isShippingMore = false
        }
    }

    private func header(name: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: scale.space[1]) {
            HStack(spacing: scale.space[2]) {
                Image(systemName: GGStackIcon.systemName)
                    .font(scale.metaFont)
                    .foregroundStyle(theme.color("fg-muted"))
                Text(name)
                    .font(scale.meta.font(weight: .semibold, design: .monospaced))
                    .foregroundStyle(theme.color("fg"))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Text(detail)
                .font(scale.caption.font(weight: .regular, design: .monospaced))
                .foregroundStyle(theme.color("fg-muted"))
                .lineLimit(1)
        }
        .padding(.horizontal, scale.space[3])
        .padding(.vertical, scale.space[2])
        .accessibilityElement(children: .combine)
    }

    private func entryRow(_ entry: StackShepherdEntry, record: StackShepherdRecord, context: StackShepherdSessionContext) -> some View {
        let request = context.requests[entry.requestNumber]
        let kind = record.remote.kind
        let number = "\(kind.reviewRequestNumberPrefix)\(entry.requestNumber)"
        let url = request?.url ?? record.remote.reviewRequestURL(number: entry.requestNumber)
        let presentation = ShepherdPresentation.make(
            record: entry.shepherd,
            request: request,
            mergeGatePasses: context.gatePasses && !entry.shepherd.phase.isTerminal
        )
        return HStack(alignment: .firstTextBaseline, spacing: scale.space[2]) {
            Image(systemName: presentation.badge.symbolName)
                .font(scale.caption.font(weight: .semibold))
                .foregroundStyle(presentation.badge.color(theme: theme))
            Text("\(entry.position)")
                .font(scale.caption.font(weight: .regular, design: .monospaced))
                .foregroundStyle(theme.color("fg-muted"))
            Link(number, destination: url)
                .font(scale.meta.font(weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.color("accent"))
                .help("Open \(kind.reviewRequestLabel) \(number) in the browser")
            VStack(alignment: .leading, spacing: scale.space[0]) {
                Text(entry.title)
                    .font(scale.metaFont)
                    .foregroundStyle(theme.color("fg"))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(presentation.phaseLine)
                    .font(scale.caption.font(weight: .regular))
                    .foregroundStyle(theme.color("fg-muted"))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private func footer(record: StackShepherdRecord) -> some View {
        HStack(spacing: scale.space[2]) {
            Button("Show stack") {
                onClose()
                state.rightPaneStore.activeState(worktreeId: worktree.id)?.activeTab = .changes
                state.config.rightPaneVisible = true
            }
            .help("Show the stack drawer in Changes")
            if record.phase.isResumable {
                Button("Resume") {
                    state.stackShepherd.resume(record.id)
                }
                .help("Watch again and reset every entry's fix attempt count")
            }
            Spacer(minLength: 0)
            Button("Stop shepherding") {
                state.stackShepherd.stopShepherding(record.id)
            }
            .help("Stop watching. The requests stay open.")
        }
        .controlSize(.small)
        .font(scale.metaFont)
        .padding(scale.space[3])
    }

    // MARK: Reviewing

    /// A Ship stack whose sync waits on review before push.
    private func reviewingContent(held: ShipReviewRecord, review: ShipReviewContext) -> some View {
        let name = stack?.name ?? state.shepherdStackName(for: worktree) ?? worktree.branch
        let base = stack?.base ?? state.shepherdBaseBranch(for: worktree)
        return ShipReviewProgress(
            record: held,
            reviewerName: review.reviewerName(held.reviewer),
            route: "\(name) → \(base)",
            pushStep: "Publish the entries with gg sync",
            perform: { ShipReviewContext.perform($0, id: held.id, state: state) },
            shipWithoutReview: { state.shipWithoutReview(held.id) },
            stop: { state.stopShipReview(held.id) }
        )
    }

    // MARK: Unbound

    /// Entries listed before the rest fold into a "more" line.
    private static let maxListedEntries = 8

    /// The installed gg can publish part of a stack and open drafts.
    private static var canChooseEntries: Bool { GGAvailability.shared.capabilities.syncUntilDraft }

    @ViewBuilder
    private func unboundContent(context: StackShepherdSessionContext, review: ShipReviewContext) -> some View {
        let name = context.otherRecord?.id.stackName ?? stack?.name ?? state.shepherdStackName(for: worktree) ?? worktree.branch
        let entries = stack?.entries ?? []
        let published = entries.filter { $0.prNumber != nil }.count
        // The other session's record knows the host; else the Changes pane's
        // commit remote, which its stack chips use too.
        let kind = context.otherRecord?.remote.kind
            ?? state.rightPaneStore.activeState(worktreeId: worktree.id)?.commitRemote?.kind
        let action = StackShipAction.resolve(
            record: nil, otherRecord: context.otherRecord, stack: stack, isBusy: isBusy, isLoading: isLoading
        )
        let offersShip: Bool = switch action {
        case .create, .unavailable: true
        case .adopt, .shepherding: false
        }
        let picksEntries = offersShip && Self.canChooseEntries && !entries.isEmpty
        ShipPopoverHeader(
            symbol: ACPShepherdButton.stackShipSymbol,
            title: "Ship stack \(name)",
            detail: stack.map { "\($0.base) · \(entries.count) entr\(entries.count == 1 ? "y" : "ies"), \(published) published" }
                ?? (isLoading ? "Reading the stack…" : "gg lists no stack here")
        )
        if !entries.isEmpty {
            Divider().background(theme.color("line"))
            Group {
                if picksEntries {
                    StackShipLinePicker(entries: entries, kind: kind, shipThrough: $shipThrough, opensDrafts: opensDrafts)
                } else {
                    VStack(alignment: .leading, spacing: scale.space[1]) {
                        ForEach(entries.sorted { $0.position > $1.position }.prefix(Self.maxListedEntries)) { unboundEntryRow($0, kind: kind) }
                        if entries.count > Self.maxListedEntries {
                            Text("\(entries.count - Self.maxListedEntries) more")
                                .font(scale.caption.font(weight: .regular))
                                .foregroundStyle(theme.color("fg-dim"))
                        }
                    }
                }
            }
            .padding(.horizontal, scale.space[3])
            .padding(.vertical, scale.space[2])
        }
        Divider().background(theme.color("line"))
        switch action {
        case .adopt where context.otherRecord != nil:
            adoptRow(text: "The gg stack \(name) is shepherded by another session.", buttonTitle: "Move to this session")
        case .adopt:
            adoptRow(text: "Every entry has an open request.", buttonTitle: "Shepherd stack from this session")
        case .create:
            createContent(reason: nil, picksEntries: picksEntries, review: review)
        case .unavailable(let reason):
            createContent(reason: reason, picksEntries: picksEntries, review: review)
        case .shepherding:
            EmptyView()
        }
    }

    private func unboundEntryRow(_ entry: GGStackEntry, kind: CodeHostKind?) -> some View {
        HStack(spacing: scale.space[2]) {
            Text("\(entry.position)")
                .font(scale.caption.font(weight: .regular, design: .monospaced))
                .foregroundStyle(theme.color("fg-faint"))
                .frame(minWidth: 10, alignment: .trailing)
            Text(entry.title)
                .font(scale.metaFont)
                .foregroundStyle(theme.color("fg"))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            if let number = entry.prNumber {
                Text(verbatim: "\((kind ?? .github).reviewRequestNumberPrefix)\(number)")
                    .font(scale.caption.font(weight: .regular, design: .monospaced))
                    .foregroundStyle(theme.color("add"))
            } else {
                ShipPopoverChip(text: "unpublished")
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func adoptRow(text: String, buttonTitle: String) -> some View {
        VStack(alignment: .leading, spacing: scale.space[2]) {
            Text(text)
                .font(scale.metaFont)
                .foregroundStyle(theme.color("fg-muted"))
                .fixedSize(horizontal: false, vertical: true)
            AlasButton(title: buttonTitle, style: .primary, fillsWidth: true) {
                onClose()
                Task { await state.shepherdStackWithSession(session.id, worktree: worktree) }
            }
            .help("Watch every request in this stack from this session and send it the current problems")
            .accessibilityLabel(buttonTitle)
        }
        .padding(scale.space[3])
    }

    @ViewBuilder
    private func createContent(reason: String?, picksEntries: Bool, review: ShipReviewContext) -> some View {
        let entries = stack?.entries ?? []
        let top = entries.map(\.position).max() ?? 0
        let through = StackShipPlan.snap(shipThrough, to: StackShipPlan.linePositions(in: entries))
        let shipped = entries.filter { $0.position <= through }.count
        let shipsAll = !picksEntries || through >= top
        let plan = picksEntries
            ? stack.map { StackShipPlan(shipThroughPosition: shipThrough, of: $0, opensDrafts: opensDrafts) } ?? .wholeStack
            : .wholeStack
        let reviewsFirst = shipReviewEnabled ?? review.defaults.reviewBeforePush
        VStack(alignment: .leading, spacing: scale.space[2]) {
            if reviewsFirst {
                ShipPopoverStep(symbol: ShepherdBadgeState.reviewing.symbolName) {
                    Text("\(review.reviewerName(shipReviewer)) reviews the commits here first. Nothing is pushed until the review is clean.")
                }
            }
            ShipPopoverStep(symbol: "sparkles") {
                Text(shipsAll
                    ? "The agent folds its work into the stack and publishes every entry with gg sync; Alas shepherds them all."
                    : "The agent folds its work into the stack and publishes the entries below the line with gg sync; Alas shepherds them. Entries above it, and commits the agent adds on top, stay local.")
            }
            if picksEntries {
                draftsSwitch(isOn: $opensDrafts)
            }
            ShipReviewSwitchRow(lever: ShipReviewLever(
                isOn: reviewsFirst,
                reviewer: shipReviewer,
                inheritLabel: review.reviewerLabel(nil),
                agents: review.agents,
                modelCatalog: review.modelCatalog,
                detail: review.roundsDetail,
                isDisabled: false,
                setEnabled: { shipReviewEnabled = $0 },
                setReviewer: { shipReviewer = $0 },
                modelCuration: review.modelCuration
            ))
        }
        .padding(.horizontal, scale.space[3])
        .padding(.vertical, scale.space[2])
        Divider().background(theme.color("line"))
        ShipPopoverFooter(
            title: shipsAll ? "Ship stack with agent" : "Ship \(shipped) of \(entries.count) entries with agent",
            symbol: ACPShepherdButton.stackShipSymbol,
            reason: reason,
            isWaiting: isBusy || isLoading,
            help: shipsAll
                ? "Ask this session to publish every entry of the stack and shepherd them"
                : "Ask this session to publish the entries below the line and shepherd them"
        ) {
            onClose()
            state.requestShipStack(
                sessionID: session.id,
                worktree: worktree,
                plan: plan,
                review: (enabled: reviewsFirst, reviewer: shipReviewer)
            )
        }
    }

    private func draftsSwitch(isOn: Binding<Bool>) -> some View {
        ShepherdSwitchRow(
            title: "Open new requests as drafts",
            detail: "Entries that already have a request keep it as it is",
            isOn: isOn.wrappedValue,
            isDisabled: false
        ) { isOn.wrappedValue = $0 }
    }
}

/// The Ship stack entry list with one line: entries below it ship, entries
/// above it stay local. Dragged, the line follows the pointer and the rows
/// part at the stop nearest it, where it settles when let go. Clicking a row
/// ships through it; the focused line also moves with the arrow keys, and
/// VoiceOver adjusts it.
struct StackShipLinePicker: View {
    @Environment(\.designScale) private var scale
    /// Contiguous positions, in any order; listed top of the stack first.
    let entries: [GGStackEntry]
    /// Prefixes request numbers; nil reads as GitHub's `#`.
    let kind: CodeHostKind?
    /// Ships through this position; at or above the top row ships every row.
    @Binding var shipThrough: Int
    let opensDrafts: Bool
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The line's top while dragged, in the list's coordinate space.
    @State private var dragTop: CGFloat?
    /// The line's resting top when the drag began.
    @State private var dragStartTop: CGFloat?
    @State private var hovered: Int?
    @State private var lineHovered = false
    @FocusState private var lineFocused: Bool

    private static let rowHeight: CGFloat = 20 // design-literal: row pitch feeds height math
    private static let rowSpacing: CGFloat = 5 // design-literal: row pitch feeds height math
    private static let lineHeight: CGFloat = 14
    /// How far the line moves per row.
    private static let rowPitch = rowHeight + rowSpacing
    private static let maxVisibleRows = 8
    private static let space = "ship-line-picker"

    /// Top of the stack first.
    private var rows: [GGStackEntry] { entries.sorted { $0.position > $1.position } }
    private var top: Int { entries.map(\.position).max() ?? 0 }
    /// Where the line can stop: never below an entry that already has a
    /// request, and only where the boundary survives an amend
    /// (`StackShipPlan.linePositions`).
    private var stops: [Int] { StackShipPlan.linePositions(in: entries) }
    private var through: Int { StackShipPlan.snap(shipThrough, to: stops) }
    private var animation: Animation? { reduceMotion ? nil : .snappy(duration: 0.22) }

    /// The line's top resting above the row at `index` of `rows`: the rows
    /// above keep their place, and the rest move down to make room for it.
    private static func lineTop(atRow index: Int) -> CGFloat { CGFloat(index) * rowPitch }

    /// Each stop with the line's top resting on it.
    private func stopTops(in rows: [GGStackEntry]) -> [(position: Int, top: CGFloat)] {
        stops.compactMap { stop in
            rows.firstIndex { $0.position == stop }.map { (stop, Self.lineTop(atRow: $0)) }
        }
    }

    var body: some View {
        let rows = self.rows
        let through = self.through
        let restingTop = Self.lineTop(atRow: rows.firstIndex { $0.position == through } ?? 0)
        let list = VStack(alignment: .leading, spacing: Self.rowSpacing) {
            ForEach(rows) { entry in
                row(entry)
                    .padding(.top, entry.position == through ? Self.lineHeight + Self.rowSpacing : 0)
            }
        }
        .overlay(alignment: .topLeading) {
            line(rows: rows, restingTop: restingTop)
                .offset(y: dragTop ?? restingTop)
        }
        .coordinateSpace(.named(Self.space))
        .sensoryFeedback(.alignment, trigger: through) { _, _ in dragTop != nil }
        if entries.count > Self.maxVisibleRows {
            ScrollView { list }
                .frame(height: CGFloat(Self.maxVisibleRows) * Self.rowPitch + Self.lineHeight)
        } else {
            list
        }
    }

    private func row(_ entry: GGStackEntry) -> some View {
        let ships = entry.position <= through
        let state = Self.stateLabel(entry, prefix: (kind ?? .github).reviewRequestNumberPrefix, ships: ships, opensDrafts: opensDrafts)
        return Button {
            withAnimation(animation) { shipThrough = entry.position }
        } label: {
            HStack(spacing: scale.space[2]) {
                Text("\(entry.position)")
                    .font(scale.caption.font(weight: .regular, design: .monospaced))
                    .foregroundStyle(theme.color("fg-faint"))
                    .frame(minWidth: 10, alignment: .trailing)
                Text(entry.title)
                    .font(scale.metaFont)
                    .foregroundStyle(theme.color("fg"))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if entry.prNumber != nil {
                    Text(verbatim: state)
                        .font(scale.caption.font(weight: .regular, design: .monospaced))
                        .foregroundStyle(theme.color("add"))
                } else {
                    ShipPopoverChip(text: state, tone: ships ? (opensDrafts ? "warn" : "accent") : nil)
                }
            }
            .opacity(ships ? 1 : 0.5)
            .frame(height: Self.rowHeight)
            .padding(.horizontal, scale.space[1])
            .background(
                hovered == entry.position && dragTop == nil ? theme.color("bg-3") : .clear,
                in: RoundedRectangle(cornerRadius: scale.radius.small)
            )
            .padding(.horizontal, -4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hovered = entry.position } else if hovered == entry.position { hovered = nil }
        }
        .help("Ship through entry \(entry.position)")
        .accessibilityLabel("Entry \(entry.position), \(entry.title), \(state)")
        .accessibilityHint("Ships this entry and every entry below it")
    }

    private func line(rows: [GGStackEntry], restingTop: CGFloat) -> some View {
        // Focus shows on the line itself: the system ring would box the
        // whole row-wide hit area.
        let isActive = lineHovered || lineFocused || dragTop != nil
        let accent = theme.color("accent")
        return HStack(spacing: scale.space[2]) {
            Rectangle().frame(height: isActive ? 2 : 1.5)
            HStack(spacing: scale.space[1]) {
                Image(systemName: "arrow.up.and.down")
                    .font(scale.glyphFont)
                Text("ship below")
                    .font(scale.glyph.font(weight: .medium))
            }
            .padding(.horizontal, scale.space[2])
            .padding(.vertical, scale.space[0])
            // Opaque, so the label stays legible as it passes over rows.
            .background(Capsule().fill(theme.color("bg-1")))
            .background(Capsule().fill(accent.opacity(isActive ? 0.18 : 0)))
            .overlay(Capsule().strokeBorder(accent, lineWidth: 1))
            .scaleEffect(dragTop != nil ? 1.06 : 1)
            Rectangle().frame(height: isActive ? 2 : 1.5)
        }
        .foregroundStyle(accent)
        .frame(height: Self.lineHeight)
        .contentShape(Rectangle())
        .animation(animation, value: isActive)
        .onHover { lineHovered = $0 }
        .pointerStyle(.rowResize)
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .named(Self.space))
                .onChanged { value in drag(by: value.translation.height, rows: rows, restingTop: restingTop) }
                .onEnded { _ in
                    dragStartTop = nil
                    withAnimation(animation) { dragTop = nil }
                }
        )
        .focusable()
        .focused($lineFocused)
        .focusEffectDisabled()
        .onKeyPress(.upArrow) { move(1) }
        .onKeyPress(.downArrow) { move(-1) }
        .help("Drag to choose what ships: entries below the line ship, entries above it stay local")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Ship line")
        .accessibilityValue(Self.lineValue(through: through, bottom: entries.map(\.position).min() ?? 0, top: top))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: _ = move(1)
            case .decrement: _ = move(-1)
            @unknown default: break
            }
        }
    }

    /// Keeps the line under the pointer, within the highest and lowest stop,
    /// and parts the rows at the stop nearest it.
    private func drag(by translation: CGFloat, rows: [GGStackEntry], restingTop: CGFloat) {
        let stopTops = stopTops(in: rows)
        guard let highest = stopTops.map(\.top).min(), let lowest = stopTops.map(\.top).max() else { return }
        let start = dragStartTop ?? restingTop
        dragStartTop = start
        let lineTop = min(max(start + translation, highest), lowest)
        var tracking = Transaction()
        tracking.disablesAnimations = true
        withTransaction(tracking) { dragTop = lineTop }
        guard let nearest = stopTops.min(by: { abs($0.top - lineTop) < abs($1.top - lineTop) })?.position,
              nearest != through else { return }
        withAnimation(animation) { shipThrough = nearest }
    }

    /// Moves the line `stops` stops up (positive) or down.
    private func move(_ stops: Int) -> KeyPress.Result {
        let all = self.stops
        let index = all.firstIndex(of: through) ?? all.count - 1
        withAnimation(animation) { shipThrough = all[min(max(index + stops, 0), all.count - 1)] }
        return .handled
    }

    private static func stateLabel(_ entry: GGStackEntry, prefix: String, ships: Bool, opensDrafts: Bool) -> String {
        if let number = entry.prNumber { return "\(prefix)\(number)" }
        if !ships { return "held back" }
        return opensDrafts ? "draft" : "new"
    }

    private static func lineValue(through: Int, bottom: Int, top: Int) -> String {
        through >= top ? "Ships every entry" : "Ships entries \(bottom) to \(through), holds back \(through + 1) to \(top)"
    }
}
