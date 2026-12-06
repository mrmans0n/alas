import AlasHighlight
import AlasRemoteKit
import SwiftUI

/// Display helpers ported from the web client's `repo-filter.js`. They stay in
/// the app, untested: the hash and palette mirror the web so a repo keeps its
/// color, and the rest is formatting.
enum RepoDisplay {
    private static let hues: [Double] = [200, 230, 260, 300, 330, 15, 45, 85, 130, 165]

    static func tileColor(_ name: String) -> Color {
        var hash: Int32 = 0
        for unit in name.utf16 { hash = hash &* 31 &+ Int32(unit) }
        let hue = hues[Int(abs(Int64(hash))) % hues.count]
        return oklch(l: 0.5, c: 0.13, hue: hue)
    }

    static func initials(_ name: String) -> String {
        let cleaned = name.hasPrefix(".") ? String(name.dropFirst()) : name
        let parts = cleaned.split(whereSeparator: { $0.isWhitespace || $0 == "-" || $0 == "_" })
        switch parts.count {
        case 0: return "?"
        case 1: return String(parts[0].prefix(2)).uppercased()
        default: return "\(parts[0].prefix(1))\(parts[1].prefix(1))".uppercased()
        }
    }

    /// Line counts kept short enough to share a row: 1,284 reads as 1.3k.
    static func shortCount(_ n: Int) -> String {
        guard n >= 1000 else { return "\(n)" }
        let k = (Double(n) / 100).rounded() / 10
        return k == k.rounded() ? "\(Int(k))k" : "\(k)k"
    }

    /// `updatedAt` is Unix seconds.
    static func relativeTime(_ updatedAt: Int64, now: Date = .now) -> String {
        let seconds = max(0, Int(now.timeIntervalSince1970.rounded()) - Int(updatedAt))
        if seconds < 60 { return "now" }
        let minutes = Int((Double(seconds) / 60).rounded())
        if minutes < 60 { return "\(minutes) min" }
        let hours = Int((Double(minutes) / 60).rounded())
        if hours < 24 { return "\(hours) hr" }
        return "\(Int((Double(hours) / 24).rounded())) d"
    }

    private static func oklch(l: Double, c: Double, hue: Double) -> Color {
        let rgb = OKLCH(l: l, c: c, h: hue).linearSRGB()
        return Color(.sRGBLinear, red: rgb.red, green: rgb.green, blue: rgb.blue)
    }
}

struct RepoTile: View {
    let name: String
    var size: CGFloat = 28

    var body: some View {
        Text(RepoDisplay.initials(name))
            .font(.system(size: size * 0.43, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(RepoDisplay.tileColor(name), in: RoundedRectangle(cornerRadius: size * 0.29, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// A project's icon as its Mac draws it, or the initials tile when the Mac sent none.
struct ProjectTile: View {
    let icon: RemoteProjectIcon?
    let name: String
    /// Icon images by key, for an icon sent without its own.
    var images: [String: Data] = [:]
    var size: CGFloat = 28

    private static let decoded = NSCache<NSString, UIImage>()

    var body: some View {
        if let icon {
            content(icon)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.29, style: .continuous))
                .accessibilityHidden(true)
        } else {
            RepoTile(name: name, size: size)
        }
    }

    @ViewBuilder private func content(_ icon: RemoteProjectIcon) -> some View {
        let clear = icon.transparentBackground == true
        let tint = clear ? Self.color(icon.color) : Color.white
        switch icon.glyph(images: images, hasSymbol: { UIImage(systemName: $0) != nil }) {
        case .image(let data):
            if let image = Self.image(data, key: icon.imageKey) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                glyph(Text(icon.label).font(.system(size: size * 0.43, weight: .bold)), tint: tint, icon: icon)
            }
        case .symbol(let name):
            glyph(Image(systemName: name).font(.system(size: size * 0.5, weight: .medium)), tint: tint, icon: icon)
        case .emoji(let emoji):
            glyph(Text(emoji).font(.system(size: size * 0.55)), tint: tint, icon: icon)
        case .label(let label):
            glyph(Text(label).font(.system(size: size * 0.43, weight: .bold)), tint: tint, icon: icon)
        }
    }

    private func glyph(_ glyph: some View, tint: Color, icon: RemoteProjectIcon) -> some View {
        glyph
            .foregroundStyle(tint)
            .minimumScaleFactor(0.6)
            .lineLimit(1)
            .frame(width: size, height: size)
            .background { if icon.transparentBackground != true { Self.fill(icon) } }
    }

    /// The Mac's fills: `ProjectIconGradientFill`'s directions, else the colour.
    @ViewBuilder private static func fill(_ icon: RemoteProjectIcon) -> some View {
        if let stops = icon.gradient, stops.count > 1 {
            let colors = stops.map(color)
            switch icon.gradientDirection {
            case "radial":
                GeometryReader { proxy in
                    RadialGradient(colors: colors, center: UnitPoint(x: 0.3, y: 0.3), startRadius: 0,
                                   endRadius: max(proxy.size.width, proxy.size.height))
                }
            case "down": LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
            case "right": LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
            case "upRight": LinearGradient(colors: colors, startPoint: .bottomLeading, endPoint: .topTrailing)
            default: LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        } else {
            color(icon.color)
        }
    }

    private static func color(_ hex: String) -> Color {
        let value = UInt32(hex.dropFirst(hex.hasPrefix("#") ? 1 : 0), radix: 16) ?? 0x5fb7c4
        return Color(red: Double((value >> 16) & 0xff) / 255, green: Double((value >> 8) & 0xff) / 255, blue: Double(value & 0xff) / 255)
    }

    /// The colour a project header washes in: what the tile draws on, or an
    /// image's dominant colour. An image too plain to name one, like a grey
    /// mark on white, falls back to the icon's own colour.
    static func washColor(icon: RemoteProjectIcon?, name: String, images: [String: Data]) -> Color {
        guard let icon else { return RepoDisplay.tileColor(name) }
        if case .image(let data) = icon.glyph(images: images, hasSymbol: { _ in true }),
           let rgb = dominant(data, key: icon.imageKey) {
            return Color(.sRGB, red: rgb.red, green: rgb.green, blue: rgb.blue)
        }
        // A gradient's first stop sits on the leading edge, where the wash starts.
        if icon.transparentBackground != true, let first = icon.gradient?.first { return color(first) }
        return color(icon.color)
    }

    private final class PaletteEntry {
        let rgb: RemoteProjectIconPalette.RGB?
        init(_ rgb: RemoteProjectIconPalette.RGB?) { self.rgb = rgb }
    }

    private static let palettes = NSCache<NSString, PaletteEntry>()

    /// Drawn into a small sRGB RGBA buffer of our own, so every PNG format
    /// reads the same, then picked from. Remembered by key, misses included.
    private static func dominant(_ data: Data, key: String?) -> RemoteProjectIconPalette.RGB? {
        if let key, let cached = palettes.object(forKey: key as NSString) { return cached.rgb }
        var rgb: RemoteProjectIconPalette.RGB?
        if let cgImage = image(data, key: key)?.cgImage {
            let side = 24
            var pixels = [UInt8](repeating: 0, count: side * side * 4)
            let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
                guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                      let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                              bytesPerRow: side * 4, space: space,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                else { return false }
                context.interpolationQuality = .medium
                context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
                return true
            }
            if drawn { rgb = RemoteProjectIconPalette.dominant(rgba: pixels) }
        }
        if let key { palettes.setObject(PaletteEntry(rgb), forKey: key as NSString) }
        return rgb
    }

    private static func image(_ data: Data, key: String?) -> UIImage? {
        guard let key else { return UIImage(data: data) }
        if let cached = decoded.object(forKey: key as NSString) { return cached }
        guard let image = UIImage(data: data) else { return nil }
        decoded.setObject(image, forKey: key as NSString)
        return image
    }
}

/// One worktree in three lines sharing a text edge: the branch with its line
/// counts, the session a tap opens with what it needs from you, then the
/// quiet facts (machine, changes, commits, age). With several sessions, each
/// gets its own row under the branch.
struct WorktreeRow: View {
    /// "Delegated by <parent>" for a delegated session, or "Delegated" when its parent is not listed.
    static func delegationCaption(_ session: RemoteSessionSummary, in host: RemoteSessionCatalog.Host?) -> String? {
        guard let parentId = session.parentSessionId else { return nil }
        let worktrees: [RemoteWorktreeEntry] = host?.sections.flatMap(\.worktrees) ?? []
        let parent = worktrees.lazy.flatMap { $0.activeSessions + $0.closedSessions }.first { $0.id == parentId }
        guard let title = parent?.title, !title.isEmpty else { return "Delegated" }
        return "Delegated by \(title)"
    }

    /// Session rows shown before "N more sessions" reveals the rest.
    private static let collapsedRowLimit = 3
    /// The leading column: the agent logo, with the machine icon under it.
    private static let gutter: CGFloat = 24
    private static let gutterSpacing: CGFloat = 10

    let entry: RemoteWorktreeEntry
    /// The machine holding it, marked when its list mixes machines.
    var machine: RemoteMachineMark? = nil
    /// The session shown beside the list (iPad), when this worktree holds it.
    var selectedSessionId: String? = nil
    /// Lists every session, as a search does so the one it matched is in view.
    var showsAllSessions = false
    /// A session's caption, such as who delegated it.
    var caption: (RemoteSessionSummary) -> String? = { _ in nil }
    let open: (RemoteSessionSummary) -> Void

    @State private var expanded = false

    var body: some View {
        Group {
            if entry.activeSessions.count < 2 {
                compactBody
            } else {
                sessionsBody
            }
        }
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        .contextMenu { worktreeMenu }
    }

    /// The long press: closed sessions and the worktree's copy actions.
    @ViewBuilder private var worktreeMenu: some View {
        // Closed sessions open read-only, with Reopen, as the Mac's session history does.
        if !entry.closedSessions.isEmpty {
            Menu("Closed Sessions", systemImage: "clock.arrow.circlepath") {
                ForEach(entry.closedSessions, id: \.id) { session in
                    Button { open(session) } label: {
                        Text(session.title)
                        Text(RepoDisplay.relativeTime(session.updatedAt))
                    }
                }
            }
        }
        if let summary = entry.summary {
            Section { CopyWorktreeButtons(summary: summary) }
        }
    }

    private var compactBody: some View {
        let lead = entry.leadSession
        return Button { if let lead { open(lead) } } label: {
            HStack(alignment: .top, spacing: Self.gutterSpacing) {
                leadingMark(agentId: lead?.agentId)
                VStack(alignment: .leading, spacing: 3) {
                    nameLine
                    HStack(spacing: 6) {
                        Text(lead?.title ?? explanation ?? statusText)
                            .font(.subheadline)
                            .italic(lead == nil && explanation != nil)
                            .foregroundStyle(lead == nil ? .secondary : .primary)
                            .opacity(lead == nil ? 1 : 0.8)
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        if let chip = chip(lead) { StateChip(text: chip.text, color: chip.color) }
                    }
                    if let caption = lead.flatMap(caption) {
                        Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    } else if lead != nil, let explanation {
                        Text(explanation).font(.caption).italic().foregroundStyle(.secondary).lineLimit(1)
                    }
                    factsLine(updatedAt: lead?.updatedAt, namesChanges: lead != nil)
                }
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(lead == nil)
        .listRowBackground(selectedSessionId != nil ? Color.accentColor.opacity(0.18) : nil)
        .accessibilityAddTraits(selectedSessionId != nil ? .isSelected : [])
    }

    /// Two or more sessions: the branch line is not a button, each session
    /// below it is, so a tap opens exactly the one you meant.
    private var sessionsBody: some View {
        let rows = entry.sessionRows
        // The open session (iPad) never hides under "more".
        let selectedHidden = rows.dropFirst(Self.collapsedRowLimit).contains { $0.id == selectedSessionId }
        let all = expanded || showsAllSessions || selectedHidden
        let shown = all ? rows : Array(rows.prefix(Self.collapsedRowLimit))
        return HStack(alignment: .top, spacing: Self.gutterSpacing) {
            leadingMark(agentId: nil)
            VStack(alignment: .leading, spacing: 3) {
                nameLine
                factsLine(updatedAt: entry.activeSessions.map(\.updatedAt).max(), namesChanges: true)
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(shown) { row in sessionRow(row) }
                    if !all, rows.count > Self.collapsedRowLimit {
                        Button(rows.count - Self.collapsedRowLimit == 1 ? "1 more session" : "\(rows.count - Self.collapsedRowLimit) more sessions") { expanded = true }
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .foregroundStyle(.tint)
                            .padding(.leading, 4).padding(.vertical, 2)
                    }
                }
                .padding(.leading, 8)
                .overlay(alignment: .leading) {
                    Rectangle().fill(Color.secondary.opacity(0.25)).frame(width: 2)
                }
                .padding(.top, 3)
            }
        }
        .padding(.vertical, 3)
    }

    private func sessionRow(_ row: RemoteSessionRow) -> some View {
        let session = row.session
        return Button { open(session) } label: {
            HStack(spacing: 6) {
                if row.depth == 1 {
                    Text("\u{21B3}").foregroundStyle(.tertiary).accessibilityHidden(true)
                }
                Circle().fill(sessionDotColor(session)).frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                AgentLogo(agentId: session.agentId, size: 16).accessibilityHidden(true)
                Text(session.title).lineLimit(1)
                Spacer(minLength: 6)
                switch session.status {
                case "awaitingPermission": Text("Approval").fontWeight(.semibold).foregroundStyle(.orange)
                case "awaitingInput": Text("Input").fontWeight(.semibold).foregroundStyle(.orange)
                default: Text(RepoDisplay.relativeTime(session.updatedAt)).foregroundStyle(.secondary)
                }
            }
            .font(.footnote)
            .padding(.leading, row.depth == 1 ? 16 : 0)
            .padding(.vertical, 3).padding(.horizontal, 4)
            .background(row.id == selectedSessionId ? Color.accentColor.opacity(0.18) : .clear,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        // Plain, not borderless: borderless tints the label. Either keeps each row its own tap target in a List.
        .buttonStyle(.plain)
        .accessibilityLabel("\(session.title), \(statusCaption(session))")
        .accessibilityHint(caption(session) ?? "")
        .accessibilityAddTraits(row.id == selectedSessionId ? .isSelected : [])
    }

    private func sessionDotColor(_ session: RemoteSessionSummary) -> Color {
        switch session.status {
        case "awaitingPermission", "awaitingInput": return .orange
        case "idle": return Color.secondary.opacity(0.35)
        default: return .blue
        }
    }

    private func statusCaption(_ session: RemoteSessionSummary) -> String {
        switch session.status {
        case "awaitingPermission": return "Needs approval"
        case "awaitingInput": return "Waiting for you"
        case "idle": return "Idle"
        default: return "Working"
        }
    }

    /// The agent's logo, or a branch mark for a worktree no single agent stands for.
    private func leadingMark(agentId: String?) -> some View {
        Group {
            if let agentId {
                AgentLogo(agentId: agentId, size: 22)
            } else {
                Image(systemName: "arrow.triangle.branch").font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .frame(width: Self.gutter, height: 22)
        .accessibilityHidden(true)
    }

    private var nameLine: some View {
        HStack(alignment: .firstTextBaseline) {
            branchName
            Spacer(minLength: 6)
            lineCounts
        }
    }

    /// The counts, then how they split, as the Mac sidebar draws them.
    @ViewBuilder private var lineCounts: some View {
        if let s = entry.summary, s.addedLines + s.deletedLines > 0 {
            let added = s.addedMarks()
            HStack(spacing: 4) {
                Text("+\(RepoDisplay.shortCount(s.addedLines))").foregroundStyle(.green)
                Text("\u{2212}\(RepoDisplay.shortCount(s.deletedLines))").foregroundStyle(.red)
                HStack(spacing: 2) {
                    ForEach(0..<4, id: \.self) { index in
                        RoundedRectangle(cornerRadius: 1, style: .continuous)
                            .fill(index < added ? Color.green : Color.red)
                            .frame(width: 3.5, height: 10)
                    }
                }
                .padding(.leading, 2)
                .accessibilityHidden(true)
            }
            .font(.footnote.monospacedDigit())
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(s.addedLines) lines added, \(s.deletedLines) lines deleted")
        }
    }

    /// The quiet last line. `namesChanges` adds the changed files where no
    /// line counts already say the worktree is dirty.
    @ViewBuilder private func factsLine(updatedAt: Int64?, namesChanges: Bool) -> some View {
        let facts = facts(namesChanges: namesChanges)
        if machine != nil || !facts.isEmpty || updatedAt != nil {
            // A crowded line gives up its counts before it squeezes the machine's name.
            ViewThatFits(in: .horizontal) {
                factsRow(facts, updatedAt: updatedAt)
                factsRow(facts.filter { $0.keep > 0 }, updatedAt: updatedAt)
                factsRow(facts.filter { $0.keep > 1 }, updatedAt: updatedAt)
            }
            .font(.caption)
            // In the gutter under the logo, so this line starts where the others do with or without a name.
            .overlay(alignment: .leading) {
                if let machine {
                    PeerIconView(icon: machine.icon)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: Self.gutter)
                        .offset(x: -(Self.gutter + Self.gutterSpacing))
                }
            }
        }
    }

    private func factsRow(_ facts: [Fact], updatedAt: Int64?) -> some View {
        HStack(spacing: 6) {
            ForEach(Array(facts.enumerated()), id: \.offset) { index, fact in
                if index > 0 { Text("·").foregroundStyle(.tertiary).accessibilityHidden(true) }
                HStack(spacing: 3) {
                    if let symbol = fact.symbol { Image(systemName: symbol).imageScale(.small) }
                    Text(fact.text)
                }
                .fontWeight(fact.color == nil ? .regular : .semibold)
                .foregroundStyle(fact.color ?? .secondary)
                .lineLimit(1)
                .layoutPriority(index == 0 ? 0 : 1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(fact.label ?? fact.text)
            }
            Spacer(minLength: 6)
            if let updatedAt {
                Text(RepoDisplay.relativeTime(updatedAt)).foregroundStyle(.secondary).fixedSize()
            }
        }
    }

    private struct Fact {
        var symbol: String? = nil
        let text: String
        var color: Color? = nil
        /// What VoiceOver says where the text is a count or an arrow.
        var label: String? = nil
        /// How long a crowded line keeps it: 0 goes first, 2 stays.
        var keep = 2
    }

    /// What the host worked out the worktree is for, shown while no session is open in it.
    private var explanation: String? {
        entry.activeSessions.isEmpty ? entry.summary?.glance?.explanation : nil
    }

    /// The Mac sidebar's subtitle order: what needs you, the request, the stack, then the counts.
    private func facts(namesChanges: Bool) -> [Fact] {
        var facts: [Fact] = []
        if let machine, machine.showsName { facts.append(Fact(text: machine.name)) }
        guard let s = entry.summary else { return facts }
        // A worktree with several sessions has no title line to carry its conflicts.
        if entry.activeSessions.count > 1, s.conflictCount > 0 {
            facts.append(Fact(text: conflicts(s.conflictCount), color: .red))
        }
        if let shepherd = s.glance?.shepherd {
            facts.append(Fact(symbol: "arrow.triangle.pull", text: shepherd.text, color: shepherd.isLoud ? .orange : nil,
                              label: "Pull request \(shepherd.text)"))
        }
        if let stack = s.glance?.shownStack {
            facts.append(Fact(symbol: "square.stack.3d.up", text: stack.text, label: stack.accessibilityLabel, keep: 1))
        }
        if namesChanges, s.changedFileCount > 0, s.addedLines + s.deletedLines == 0 {
            facts.append(Fact(text: "\(s.changedFileCount) file\(s.changedFileCount == 1 ? "" : "s") changed"))
        }
        if s.commitCount > 0 {
            facts.append(Fact(text: "\(s.commitCount) commit\(s.commitCount == 1 ? "" : "s")", keep: 0))
        }
        if let upstream = s.glance?.upstream {
            let sides = [(upstream.ahead, "\u{2191}", "ahead of"), (upstream.behind, "\u{2193}", "behind")].filter { $0.0 > 0 }
            facts.append(Fact(text: sides.map { "\($0.1)\($0.0)" }.joined(separator: " "),
                              label: sides.map { "\($0.0) \($0.2) upstream" }.joined(separator: ", ")))
        }
        return facts
    }

    private func conflicts(_ count: Int) -> String { "\(count) conflict\(count == 1 ? "" : "s")" }

    /// Folder projects and detached checkouts report no branch; name the
    /// worktree instead.
    private var branch: String {
        if let branch = entry.summary?.branch, !branch.isEmpty { return branch }
        return entry.title
    }

    /// The whole name when it fits, else the part after the last slash,
    /// which is where branches differ.
    private var branchName: some View {
        let name = branch
        let cut = name.lastIndex(of: "/").map { name.index(after: $0) } ?? name.startIndex
        let leaf = String(name[cut...])
        return ViewThatFits(in: .horizontal) {
            (Text(name[..<cut]).foregroundStyle(.secondary) + Text(leaf).fontWeight(.semibold))
                .lineLimit(1).fixedSize(horizontal: true, vertical: false)
            Text(leaf).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
        }
        // An icon alone says nothing to VoiceOver, so the machine is spoken either way.
        .accessibilityLabel(machine.map { "\(name), on \($0.name)" } ?? name)
    }

    /// What the worktree needs from you, or that it is working.
    private func chip(_ lead: RemoteSessionSummary?) -> (text: String, color: Color)? {
        if let s = entry.summary, s.conflictCount > 0 { return (conflicts(s.conflictCount), .red) }
        switch lead?.status {
        case "awaitingPermission": return ("Approval", .orange)
        case "awaitingInput": return ("Input", .orange)
        case "idle", nil: return nil
        default: return ("Working", .blue)
        }
    }

    /// Shown when the worktree has no session to name.
    private var statusText: String {
        guard let s = entry.summary else { return "No sessions" }
        if !s.metricsAvailable { return "Changes unavailable" }
        return s.changedFileCount > 0 ? "\(s.changedFileCount) file\(s.changedFileCount == 1 ? "" : "s") changed" : "Clean"
    }
}

/// A state in its own colour on a tint of it.
private struct StateChip: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(color.opacity(0.16), in: Capsule())
    }
}

/// The Mac worktree row's Copy Path and Copy Branch Name; a folder project has no branch.
struct CopyWorktreeButtons: View {
    let summary: RemoteWorktreeSummary

    var body: some View {
        if !summary.path.isEmpty {
            Button("Copy Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = summary.path }
        }
        if !summary.branch.isEmpty {
            Button("Copy Branch Name", systemImage: "arrow.triangle.branch") { UIPasteboard.general.string = summary.branch }
        }
    }
}
