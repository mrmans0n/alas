import AppKit
import Combine
import SwiftUI

/// Backs the composer's `#`/`!` picker. The candidates are gathered once
/// when it opens; the text view feeds it the live token, and lookups that
/// land in the store fill in titles and states while it is open.
@MainActor
final class ACPReferencePickerModel: ObservableObject {
    @Published private(set) var rows: [UpstreamReferenceCandidate] = []
    @Published private(set) var selectedIndex = 0
    private(set) var token: UpstreamReferenceText.ActiveToken
    private let candidates: [UpstreamReferenceCandidate]
    private let store: ACPUpstreamReferenceStore
    private var revision: AnyCancellable?

    /// How many untitled candidates opening the picker looks up, so a
    /// word query can match references the transcript only named.
    private static let lookupsOnOpen = 2 * UpstreamReferenceCompletion.maxDisplay

    init(candidates: [UpstreamReferenceCandidate], token: UpstreamReferenceText.ActiveToken,
         store: ACPUpstreamReferenceStore) {
        self.candidates = candidates
        self.token = token
        self.store = store
        for candidate in candidates.lazy.filter({ $0.title == nil }).prefix(Self.lookupsOnOpen) {
            store.ensureLoaded(candidate.reference)
        }
        refresh()
        revision = store.$revision
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
    }

    func setToken(_ token: UpstreamReferenceText.ActiveToken) {
        guard token != self.token else { return }
        self.token = token
        selectedIndex = 0
        refresh()
    }

    func moveUp() {
        guard !rows.isEmpty else { return }
        selectedIndex = (selectedIndex - 1 + rows.count) % rows.count
    }

    func moveDown() {
        guard !rows.isEmpty else { return }
        selectedIndex = (selectedIndex + 1) % rows.count
    }

    func selected() -> UpstreamReferenceCandidate? {
        rows.isEmpty ? nil : rows[min(selectedIndex, rows.count - 1)]
    }

    private func refresh() {
        let known = candidates.map { candidate in
            guard case .loaded(let summary) = store.entry(for: candidate.reference) else { return candidate }
            return candidate.updated(with: summary)
        }
        rows = UpstreamReferenceCompletion.ranked(known, sigil: token.sigil, query: token.query)
        selectedIndex = min(selectedIndex, max(rows.count - 1, 0))
    }
}

struct ACPReferencePickerView: View {
    @Environment(\.designScale) private var scale
    @Environment(\.theme) private var theme
    @ObservedObject var model: ACPReferencePickerModel
    let onPick: (UpstreamReferenceCandidate) -> Void

    var body: some View {
        let rows = model.rows
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.reference) { index, candidate in
                        row(candidate, isSelected: index == model.selectedIndex)
                            .id(candidate.reference)
                            .contentShape(Rectangle())
                            .onTapGesture { onPick(candidate) }
                    }
                }
                .padding(.vertical, scale.space[1])
            }
            .onChange(of: model.selectedIndex) { _, new in
                guard rows.indices.contains(new) else { return }
                withAnimation(.easeOut(duration: 0.08)) {
                    proxy.scrollTo(rows[new].reference, anchor: .center)
                }
            }
        }
    }

    private func row(_ candidate: UpstreamReferenceCandidate, isSelected: Bool) -> some View {
        HStack(spacing: scale.space[2]) {
            Text(candidate.reference.spelling)
                .font(scale.meta.font(weight: .medium, design: .monospaced))
                .foregroundStyle(Color(nsColor: ACPUpstreamReferenceChipStyle.tint(for: candidate.kind)))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Text(candidate.title ?? "")
                .font(scale.metaFont)
                .foregroundStyle(theme.color("fg"))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            if let state = candidate.state {
                let badge = ACPUpstreamReferenceCardModel.Badge(state)
                Text(badge.label)
                    .font(scale.caption.font(weight: .semibold))
                    .foregroundStyle(Color(nsColor: badge.color))
            }
        }
        .padding(.horizontal, scale.space[2]).padding(.vertical, scale.space[1])
        .background(
            RoundedRectangle(cornerRadius: scale.radius.small)
                .fill(isSelected ? theme.color("accent").opacity(0.25) : .clear)
                .padding(.horizontal, scale.space[1])
        )
    }
}

/// Floating panel hosting `ACPReferencePickerView`, styled like the slash
/// picker and, like it, never key: the composer keeps typing focus and
/// forwards ↑/↓/⏎/⇥/Esc.
final class ACPReferencePickerPanel: NSPanel {
    let model: ACPReferencePickerModel

    init(model: ACPReferencePickerModel, theme: Theme, onPick: @escaping (UpstreamReferenceCandidate) -> Void) {
        self.model = model
        super.init(
            contentRect: .init(x: 0, y: 0, width: 460, height: 220),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        installPickerGlass(theme: theme, root: ACPReferencePickerView(model: model, onPick: onPick))
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
