import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import Alas
@testable import AlasComputerUseKit

struct ComputerUseAXActionsTests {
    /// A click by ref must show, whatever its button or count; typing by ref may target a field
    /// out of view, and scrolling is how one gets there.
    @Test(arguments: [
        (ComputerUseInput.click(.element(ComputerUseAXHandles(), 3), button: .left, count: 1), true),
        (.click(.element(ComputerUseAXHandles(), 3), button: .left, count: 2), true),
        (.click(.element(ComputerUseAXHandles(), 3), button: .right, count: 1), true),
        (.click(.point(.zero), button: .left, count: 1), false),
        (.type("a", target: .element(ComputerUseAXHandles(), 3), replace: false), false),
        (.scroll(.element(ComputerUseAXHandles(), 3), dx: 0, dy: 1), false),
        (.pointerClick(.element(ComputerUseAXHandles(), 3)), false),
    ])
    func clicksByRefAreRefusedWhenTheElementIsHidden(input: ComputerUseInput, checked: Bool) {
        #expect((input.refusedWhenHidden?.1 == 3) == checked)
    }

    /// Chunked typing stops where the app moved the caret after a chunk, instead of splitting the
    /// text across two places.
    @Test func chunkedTypingStopsWhenTheCaretMoves() async throws {
        let field = FakeTextField()
        let text = String(repeating: "a", count: 450)
        let app = ComputerUseAppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 101)
        await #expect {
            try await ComputerUseAXActions.insert(text, into: field.target, app: app, interrupt: { nil })
        } throws: { error in
            guard case ComputerUseSystemError.actionFailed(let message) = error else { return false }
            return message == "Notes moved the text cursor; stopped after typing 200 of 450 characters."
        }
        #expect(field.chunks.count == 1)
    }

    /// A Chromium field that reports an insert over its selection as done and keeps its value:
    /// the insert is `Unsupported`, so the text is typed as events instead of reported as typed.
    @Test func anInsertThatLeftTheValueAsItWasIsUnsupported() async throws {
        let target = ComputerUseAXActions.TextTarget(
            canSetSelectedText: { true }, characterCount: { 7 }, selectedRange: { CFRange(location: 0, length: 7) },
            setSelectedRange: { _ in true }, setSelectedText: { _ in .success }, value: { "compose" })
        let app = ComputerUseAppIdentity(name: "Slack", bundleID: "com.tinyspeck.slackmacgap", pid: 101)
        await #expect(throws: ComputerUseAXActions.Unsupported.self) {
            try await ComputerUseAXActions.insert("kotlin", into: target, app: app, interrupt: { nil })
        }
    }

    /// A Chrome page's field is never written by AX, since a write the page did get and keys after
    /// it would type the text twice: it is typed as events, or refused where keys don't reach.
    @Test(arguments: [true, false])
    func aWebPageFieldIsNeverWrittenByAX(keysReach: Bool) async throws {
        let field = FakeTextField()
        var target = field.target
        target.inWebArea = true
        let app = ComputerUseAppIdentity(name: "Google Chrome", bundleID: "com.google.Chrome", pid: 101)
        await #expect {
            try await ComputerUseAXActions.insert("kotlin", into: target, app: app, keysReach: keysReach, interrupt: { nil })
        } throws: { error in
            if keysReach { return error is ComputerUseAXActions.Unsupported }
            guard case ComputerUseSystemError.actionFailed(let message) = error else { return false }
            return message == ComputerUseAXActions.offScreenTypeRefusal(app, .refNotTaken)
        }
        #expect(field.chunks.isEmpty)
    }

    private static let notes = ComputerUseAppIdentity(name: "Notes", bundleID: "com.apple.Notes", pid: 101)

    /// A menu element told apart by the pid it is made with; nothing is sent to it.
    private static func menuElement(_ id: pid_t) -> AXUIElement { AXUIElementCreateApplication(900_000 + id) }

    private enum MenuRead {
        /// Nil is an attribute without a value.
        case success(CFTypeRef?)
        case failure(AXError)
    }

    /// A reader of `menuElement`s, answered by `answer` instead of an app.
    private static func menuReader(
        _ answer: @escaping (pid_t, String) -> MenuRead
    ) -> ComputerUseAXActions.MenuReader {
        ComputerUseAXActions.MenuReader(app: notes) { element, attribute in
            var pid: pid_t = 0
            AXUIElementGetPid(element, &pid)
            switch answer(pid - 900_000, attribute) {
            case .success(let value): return (value == nil ? .noValue : .success, value)
            case .failure(let error): return (error, nil)
            }
        }
    }

    /// File > Save, File > Export > Save (disabled), and an Edit menu, next to an Apple menu with a
    /// Save of its own that is never read. Whatever read of them fails, a title names nothing: the
    /// item left unread may be the one it is, or a second one with it. A value that isn't there says
    /// something about the item instead.
    @Test(arguments: [
        (["Save"], 2, kAXChildrenAttribute), (["Save"], 4, kAXChildrenAttribute), (["Save"], 5, kAXRoleAttribute),
        (["Save"], 6, kAXTitleAttribute), (["Save"], 6, kAXEnabledAttribute), (["Save"], 7, kAXTitleAttribute),
        (["File", "Save"], 4, kAXTitleAttribute), (["File", "Save"], 7, kAXTitleAttribute),
    ] as [([String], pid_t, String)])
    func aMenuItemIsNamedOnlyWhenEveryOtherWasRead(path: [String], element: pid_t, attribute: String) throws {
        let menus: [pid_t: (role: String, title: String?, children: [pid_t])] = [
            0: (kAXMenuBarRole, nil, [1, 2, 7]), 1: (kAXMenuBarItemRole, "Apple", [9]),
            2: (kAXMenuBarItemRole, "File", [3]), 3: (kAXMenuRole, nil, [8, 4]),
            4: (kAXMenuItemRole, "Export", [5]), 5: (kAXMenuRole, nil, [6]), 6: (kAXMenuItemRole, "Save", []),
            7: (kAXMenuBarItemRole, "Edit", []), 8: (kAXMenuItemRole, "Save", []),
            9: (kAXMenuRole, nil, [10]), 10: (kAXMenuItemRole, "Save", []),
        ]
        func resolve(_ read: MenuRead, enabledIsReliable: Bool = true) throws -> [String] {
            let reader = Self.menuReader { id, name in
                if id == element, name == attribute { return read }
                let node = menus[id]!
                switch name {
                case kAXRoleAttribute: return .success(node.role as CFString)
                case kAXTitleAttribute: return .success(node.title as CFString?)
                case kAXChildrenAttribute: return .success(node.children.map(Self.menuElement) as CFArray)
                case kAXEnabledAttribute: return .success(id == 6 ? kCFBooleanFalse : kCFBooleanTrue)
                default: return .success(nil)
                }
            }
            var walk = ComputerUseAXActions.MenuWalk(reader: reader, interrupt: { nil })
            return try ComputerUseAXActions.menuItem(
                path, in: Self.menuElement(0), enabledIsReliable: enabledIsReliable, walk: &walk).path
        }
        #expect { try resolve(.failure(.cannotComplete)) } throws: { error in
            guard case ComputerUseSystemError.actionFailed(let message) = error else { return false }
            return message.hasPrefix("Notes's menu couldn't be read whole")
        }
        if (path, element) != (["Save"], 2) {
            #expect(try resolve(.success(nil)) == ["File", "Save"])
        }
        // The disabled Save may be the one meant when the flags can't be trusted.
        if (path, attribute) == (["Save"], kAXEnabledAttribute) {
            #expect(throws: ComputerUseMenuPath.Failure.ambiguous(
                title: "Save", paths: [["File", "Save"], ["File", "Export", "Save"]])) {
                try resolve(.success(nil), enabledIsReliable: false)
            }
        }
    }

    enum MenuItemState: CaseIterable {
        case asFound, goneElement, retitled, ellipsisAdded, quitShortcut, unreadableShortcut, quitTitle, submenu, disabled
    }

    /// The checks right before a press read the item again, since the app may have changed its menus
    /// since it was found.
    @Test(arguments: MenuItemState.allCases)
    func aMenuItemIsPressedOnlyAsItWasFound(_ state: MenuItemState) {
        let reader = Self.menuReader { id, name in
            switch name {
            case kAXTitleAttribute:
                switch state {
                case .goneElement: return .failure(.invalidUIElement)
                case .retitled: return .success("Delete" as CFString)
                case .ellipsisAdded: return .success("Save…" as CFString)
                case .quitTitle: return .success("Quit Notes" as CFString)
                default: return .success("Save" as CFString)
                }
            case kAXMenuItemCmdCharAttribute:
                switch state {
                case .quitShortcut: return .success("Q" as CFString)
                case .unreadableShortcut: return .failure(.cannotComplete)
                case .quitTitle: return .success(nil)
                default: return .success("S" as CFString)
                }
            case kAXMenuItemCmdModifiersAttribute: return .success(0 as CFNumber)
            case kAXRoleAttribute: return .success((id == 1 ? kAXMenuItemRole : kAXMenuRole) as CFString)
            case kAXChildrenAttribute:
                return .success((state == .submenu && id == 1 ? [Self.menuElement(2)] : []) as CFArray)
            case kAXEnabledAttribute: return .success(state == .disabled ? kCFBooleanFalse : kCFBooleanTrue)
            default: return .success(nil)
            }
        }
        let path = ["File", state == .quitTitle ? "Quit Notes" : "Save"]
        let item = ComputerUseAXActions.MenuItem(element: Self.menuElement(1), path: path)
        var refusal: String?
        do {
            try ComputerUseAXActions.checkPressable(item, reader)
        } catch {
            refusal = (error as? ComputerUseMenuPath.Failure)?.message ?? error.localizedDescription
        }
        let expected: String? = switch state {
        case .asFound: nil
        case .goneElement: "The element is no longer valid"
        case .retitled, .ellipsisAdded, .unreadableShortcut:
            "Notes's menu couldn't be read whole: it is too large, or the app is too slow to answer. Nothing was pressed."
        case .quitShortcut, .quitTitle: ComputerUseCoordinator.Message.noQuitting
        case .submenu: ComputerUseMenuPath.Failure.isMenu(path: path).message
        case .disabled: ComputerUseMenuPath.Failure.disabled(path: path).message
        }
        #expect(refusal == expected)
    }

    /// A menu nested below the walk's limit: a shortcut's walk passes it over, a title search can't
    /// say the title is nowhere else. A list of a long menu is cut and says so.
    @Test func menusBeyondTheLimitsAreNotTakenAsWhole() throws {
        // File holds one item in each of 7 nested menus; its bar item is 1, menu n is 2n, item n 2n + 1.
        let nested = Self.menuReader { id, name in
            switch name {
            case kAXRoleAttribute:
                return .success((id < 2 ? kAXMenuBarItemRole : id % 2 == 0 ? kAXMenuRole : kAXMenuItemRole) as CFString)
            case kAXTitleAttribute: return .success((id == 3 ? "Save" : "Item \(id)") as CFString)
            case kAXChildrenAttribute:
                let children: [pid_t] = id == 0 ? [100, 1] : id < 15 ? [id + 1] : []
                return .success(children.map(Self.menuElement) as CFArray)
            case kAXEnabledAttribute: return .success(kCFBooleanTrue)
            default: return .success(nil)
            }
        }
        var search = ComputerUseAXActions.MenuWalk(reader: nested, interrupt: { nil })
        #expect(throws: ComputerUseMenuPath.Failure.tooLarge) {
            try ComputerUseAXActions.menuItem(["Save"], in: Self.menuElement(0), enabledIsReliable: true, walk: &search)
        }
        var shortcut = ComputerUseAXActions.MenuWalk(reader: nested, interrupt: { nil })
        #expect(try shortcut.first(under: Self.menuElement(0), where: { _, _ in false }) == nil)
        #expect(!shortcut.isCutShort)

        let long = Self.menuReader { id, name in
            switch name {
            case kAXRoleAttribute: return .success(kAXMenuBarItemRole as CFString)
            case kAXTitleAttribute: return .success("Item \(id)" as CFString)
            case kAXChildrenAttribute: return .success((id == 0 ? (1...302).map(Self.menuElement) : []) as CFArray)
            default: return .success(nil)
            }
        }
        var list = ComputerUseAXActions.MenuWalk(reader: long, interrupt: { nil })
        let menu = try ComputerUseAXActions.listedMenu([], in: Self.menuElement(0), walk: &list)
        #expect(menu.entries.count == 300 && menu.isTruncated)
        #expect(menu.entries.first?.title == "Item 2")
    }
}

/// A text field whose app moves the caret once the first chunk went in.
private final class FakeTextField: @unchecked Sendable {
    private let lock = NSLock()
    private var length = 0
    private var location = 0
    private var written: [String] = []

    var chunks: [String] { lock.withLock { written } }

    var target: ComputerUseAXActions.TextTarget {
        ComputerUseAXActions.TextTarget(
            canSetSelectedText: { true },
            characterCount: { self.lock.withLock { self.length } },
            selectedRange: {
                self.lock.withLock { CFRange(location: self.location, length: 0) }
            },
            setSelectedRange: { range in
                self.lock.withLock { self.location = range.location }
                return true
            },
            setSelectedText: { chunk in
                self.lock.withLock {
                    self.written.append(chunk)
                    self.length += chunk.utf16.count
                    self.location += chunk.utf16.count
                    // The app moves the caret once the first chunk is in.
                    if self.written.count == 1 { self.location += 5 }
                }
                return .success
            })
    }
}
