import Foundation

/// Matching a key chord against a menu item's shortcut as Accessibility reports it.
public enum ComputerUseMenuShortcut {
    /// The modifiers an `AXMenuItemCmdModifiers` mask stands for: 0 is command alone;
    /// bits 0-2 add shift, option and control; bit 3 drops command.
    public static func modifiers(mask: Int) -> Set<ComputerUseKeyChord.Modifier> {
        var modifiers: Set<ComputerUseKeyChord.Modifier> = mask & (1 << 3) == 0 ? [.command] : []
        if mask & (1 << 0) != 0 { modifiers.insert(.shift) }
        if mask & (1 << 1) != 0 { modifiers.insert(.option) }
        if mask & (1 << 2) != 0 { modifiers.insert(.control) }
        return modifiers
    }

    /// Only chords with command, control or option can be menu shortcuts; fn has no mask bit.
    public static func applies(to chord: ComputerUseKeyChord) -> Bool {
        !chord.modifiers.contains(.function) && !chord.modifiers.isDisjoint(with: [.command, .control, .option])
    }

    /// Agents may not quit apps: ⌘Q with any other modifiers.
    public static func isQuit(_ chord: ComputerUseKeyChord) -> Bool {
        chord.modifiers.contains(.command) && chord.key == .character("q")
    }

    /// An item's shortcut as `AX` reports it is command+Q, whatever else is held.
    public static func isQuit(cmdChar: String?, mask: Int?) -> Bool {
        modifiers(mask: mask ?? 0).contains(.command)
            && cmdChar?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "q"
    }

    /// The item is titled as one that quits the app: "Quit" or "Exit", alone or with the app's
    /// name. Catches an item without the shortcut, in English only.
    public static func isQuitTitle(_ title: String, appName: String) -> Bool {
        let title = ComputerUseMenuPath.folded(title)
        return ["quit", "exit"].contains { title == $0 || title == "\($0) \(ComputerUseMenuPath.folded(appName))" }
    }

    /// The shortcut in `computer_key`'s syntax ("cmd+shift+s"), nil when the item has none, needs
    /// fn, or its key can't be spelled (a placeholder character with no named key).
    public static func text(cmdChar: String?, mask: Int?) -> String? {
        guard let cmdChar else { return nil }
        let key: String
        if let named = namedKeyCharacters.first(where: { $0.value.contains(cmdChar) })?.key {
            key = named.rawValue
        } else {
            key = cmdChar.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !isKeyPlaceholder(key) else { return nil }
        }
        let held = modifiers(mask: mask ?? 0)
        let spelled: [(ComputerUseKeyChord.Modifier, String)] = [
            (.command, "cmd"), (.control, "ctrl"), (.option, "alt"), (.shift, "shift"),
        ]
        let text = (spelled.filter { held.contains($0.0) }.map(\.1) + [key]).joined(separator: "+")
        // Only what `computer_key` would take back as this item's shortcut.
        guard let chord = ComputerUseKeyChord.parse(text),
              matches(chord, cmdChar: cmdChar, virtualKey: nil, mask: mask, chordVirtualKey: nil)
        else { return nil }
        return text
    }

    /// Characters AppKit reports as the shortcut of an item bound to a named key.
    private static let namedKeyCharacters: [ComputerUseKeyChord.NamedKey: Set<String>] = [
        .return: ["\r", "\n"], .tab: ["\t"], .space: [" "], .escape: ["\u{1B}"], .delete: ["\u{8}", "\u{7F}"],
    ]

    /// Bit 4 of `AXMenuItemCmdModifiers`: the item also needs fn (globe), which a chord here never has.
    static let functionMaskBit = 1 << 4

    /// Whether an item with this shortcut (`cmdChar`, `virtualKey`, `mask` as read) is the chord.
    /// A missing mask means command alone. `chordVirtualKey` is the chord key's code; a named
    /// key reported as a control or private-use character (function keys, arrows) is matched
    /// by its virtual key instead.
    public static func matches(
        _ chord: ComputerUseKeyChord, cmdChar: String?, virtualKey: Int?, mask: Int?, chordVirtualKey: Int?
    ) -> Bool {
        let mask = mask ?? 0
        guard applies(to: chord), mask & functionMaskBit == 0, modifiers(mask: mask) == chord.modifiers else { return false }
        switch chord.key {
        case .character(let character):
            guard let cmdChar = cmdChar?.trimmingCharacters(in: .whitespacesAndNewlines), !cmdChar.isEmpty else { return false }
            return cmdChar.lowercased() == String(character).lowercased()
        case .named(let named):
            if let cmdChar, namedKeyCharacters[named]?.contains(cmdChar) == true { return true }
            if let cmdChar, !isKeyPlaceholder(cmdChar) { return false }
            guard let chordVirtualKey, let virtualKey else { return false }
            return virtualKey == chordVirtualKey
        }
    }

    /// Control and private-use characters stand for keys rather than print.
    private static func isKeyPlaceholder(_ string: String) -> Bool {
        string.unicodeScalars.allSatisfy { scalar in
            scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .privateUse
        }
    }
}
