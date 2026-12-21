import Foundation
import Testing
@testable import Alas
@testable import AlasCore

@MainActor
@Suite struct ACPTranscriptNativeRowsTests {
    @Test(arguments: [
        ("plain agent", false, true),
        ("agent with table", false, true),
        ("live agent", true, false),
        ("user with path", false, false),
        ("plain user", false, true),
    ])
    func eligibility(name: String, isLive: Bool, expected: Bool) {
        let message: ACPMessage = switch name {
        case "agent with table": .agent(id: UUID(), messageId: nil, StreamingText("| a |\n|---|\n| 1 |"))
        case "user with path": .user(id: UUID(), messageId: nil, text: "look at /Users/me/file.swift", attachments: [])
        case "plain user": .user(id: UUID(), messageId: nil, text: "please fix the tests", attachments: [])
        default: .agent(id: UUID(), messageId: nil, StreamingText("Done. All **green**."))
        }
        #expect((ACPTranscriptNativeRows.content(for: message, isLive: isLive, isCommentary: false) != nil) == expected)
    }

    /// A report reference draws natively. A checkpoint's restore button and anything
    /// the user attached are SwiftUI only.
    @Test(arguments: [
        ([ACPMessage.Attachment.fileChangeReportReference(requestId: "alas-turn:a")], true),
        ([.checkpointReference(id: UUID())], false),
        ([.checkpointReference(id: UUID()), .fileChangeReportReference(requestId: "alas-turn:a")], false),
        ([.fileChangeReportReference(requestId: "alas-turn:a"), .init(uri: "file:///tmp/a.png", name: "a.png", mimeType: "image/png")], false),
    ])
    func onlyReportReferencesStayNative(attachments: [ACPMessage.Attachment], expected: Bool) {
        let message = ACPMessage.user(id: UUID(), messageId: nil, text: "please fix the tests", attachments: attachments)
        #expect((ACPTranscriptNativeRows.content(for: message, isLive: false, isCommentary: false) != nil) == expected)
    }

    @Test(arguments: [
        ("Build: ![badge](https://example.com/badge.png)", false, false),
        ("## ![badge](b.png) title", false, false),
        ("see !34", true, false),
        ("open ~/notes.txt", true, false),
        ("please /review this", true, false),
        ("inspect (/tmp)", true, false),
        ("inspect (/.project)", true, false),
        ("see &num;12", true, false),
        ("merge &excl;34", true, false),
        ("either and/or works", true, true),
        ("details at https://gitlab.example.com/g/p/-/merge_requests/7", true, false),
        ("no images or chips here", true, true),
        ("no images or chips here", false, true),
    ])
    func inlineImagesAndChipFormsStayInSwiftUI(text: String, isUser: Bool, expected: Bool) {
        let message: ACPMessage = isUser
            ? .user(id: UUID(), messageId: nil, text: text, attachments: [])
            : .agent(id: UUID(), messageId: nil, StreamingText(text))
        #expect((ACPTranscriptNativeRows.content(for: message, isLive: false, isCommentary: false) != nil) == expected)
    }

    /// Only the expanded card shows assets and terminal output, so a finished
    /// call with either collapses to the same native line as any other.
    @Test(arguments: [("completed", true), ("failed", true), ("in_progress", false)])
    func finishedCallsWithAssetsOrTerminalsAreNative(status: String, expected: Bool) {
        let message = ACPMessage.toolCall(.init(
            toolCallId: "a", title: "swift test", kind: "execute", status: status,
            assets: [.image(uri: "file:///tmp/a.png")], terminalIds: ["term-1"]
        ))
        func isNative(expanded: Bool) -> Bool {
            ACPTranscriptNativeRows.content(for: message, isLive: false, isCommentary: false, isExpanded: expanded) != nil
        }
        #expect(isNative(expanded: false) == expected)
        #expect(!isNative(expanded: true))
    }
}
