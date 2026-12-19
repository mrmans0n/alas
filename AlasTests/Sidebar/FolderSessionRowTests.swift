import AlasCore
import Foundation
import Testing
@testable import Alas

struct FolderSessionRowTests {
    private func badge(_ id: String, _ agent: AgentKind) -> HarnessService.WorktreeBadgeSession {
        .init(id: id, agent: agent, state: .running, updatedAt: nil)
    }

    /// Only session tabs become rows, in tab order; a hidden terminal and
    /// a web preview stay out, and a live title wins over the stored one.
    @Test
    func listsSessionTabsInOrder() {
        var hidden = TerminalTabState(id: "t-hidden", title: "bg", sessionId: "s-hidden")
        hidden.isHidden = true
        let tabs: [Tab] = [
            .terminal(TerminalTabState(id: "t1", title: "zsh", sessionId: "s1")),
            .webPreview(WebPreviewTabState(ownerKey: "w")),
            .acpSession(ACPSessionTabState(sessionId: "a1", title: "Stored")),
            .terminal(hidden),
        ]
        let rows = FolderSessionRow.rows(tabs: tabs, badges: [badge("a1", .codex)]) { tab in
            tab.id == "acp:a1" ? "Live title" : nil
        }
        #expect(rows.map(\.tabId) == ["t1", "acp:a1"])
        #expect(rows.map(\.title) == ["zsh", "Live title"])
        #expect(rows.map(\.badge?.agent) == [nil, .codex])
        #expect(rows.map(\.isTerminal) == [true, false])
    }

    /// A split terminal shows the agent in its focused pane over a sibling's.
    @Test
    func splitTerminalPrefersFocusedPaneAgent() {
        let split = PaneNode.split(PaneSplit(id: "sp", axis: .horizontal, fraction: 0.5, children: [
            .leaf(PaneLeaf(id: "l1", sessionId: "s1", lastCwd: nil)),
            .leaf(PaneLeaf(id: "l2", sessionId: "s2", lastCwd: nil)),
        ]))
        let tab = Tab.terminal(TerminalTabState(id: "t", title: "split", root: split, focusedLeafId: "l2"))
        let rows = FolderSessionRow.rows(
            tabs: [tab], badges: [badge("s1", .claude), badge("s2", .codex)], title: { _ in nil }
        )
        #expect(rows.first?.badge?.agent == .codex)
    }
}
