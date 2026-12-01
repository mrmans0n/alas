import AppKit
import SwiftUI
import Testing
@testable import Alas

@Suite("ACP select chip")
@MainActor
struct ACPSelectChipTests {
    @Test func labelForegroundPreservesDarkModeTreatment() throws {
        let theme = try Theme.loadBundled(id: "cool-slate")
        let accent = theme.color("accent")
        let foreground = ACPSelectChip.labelForeground(accent: accent, theme: theme)
        let existing = Color.blend(accent, .white, t: 0.55)

        #expect(Self.colorComponents(foreground).isClose(to: Self.colorComponents(existing)))
    }

    @Test func labelForegroundPreservesDarkModeTreatmentForAccentOverrides() throws {
        let baseTheme = try Theme.loadBundled(id: "cool-slate")

        for hex in Theme.accentHexById.values {
            var theme = baseTheme
            theme.accentOverrideHex = hex
            let accent = theme.color("accent")
            let foreground = ACPSelectChip.labelForeground(accent: accent, theme: theme)
            let existing = Color.blend(accent, .white, t: 0.55)

            #expect(Self.colorComponents(foreground).isClose(to: Self.colorComponents(existing)))
        }
    }

    @Test func labelForegroundImprovesLightModeContrast() throws {
        let theme = try Theme.loadBundled(id: "light")
        let accent = theme.color("accent")
        let chipBackground = Self.composited(foreground: accent, alpha: 0.18, over: theme.color("bg-1"))
        let previousForeground = Color.blend(accent, .white, t: 0.55)
        let foreground = ACPSelectChip.labelForeground(accent: accent, theme: theme)

        #expect(Self.contrastRatio(foreground, chipBackground) > Self.contrastRatio(previousForeground, chipBackground))
        #expect(Self.contrastRatio(foreground, chipBackground) >= 4.5)
    }

    @Test func labelForegroundMeetsLightModeContrastForAccentOverrides() throws {
        let baseTheme = try Theme.loadBundled(id: "light")

        for (id, hex) in Theme.accentHexById {
            var theme = baseTheme
            theme.accentOverrideHex = hex
            let accent = theme.color("accent")
            let chipBackground = Self.composited(foreground: accent, alpha: 0.18, over: theme.color("bg-1"))
            let previousForeground = Color.blend(accent, .white, t: 0.55)
            let foreground = ACPSelectChip.labelForeground(accent: accent, theme: theme)

            #expect(Self.contrastRatio(foreground, chipBackground) > Self.contrastRatio(previousForeground, chipBackground), "\(id) should improve contrast over the previous dark-mode treatment")
            #expect(Self.contrastRatio(foreground, chipBackground) >= 4.5, "\(id) should meet AA contrast")
        }
    }

    private struct Components {
        let red: Double
        let green: Double
        let blue: Double
        let alpha: Double

        func isClose(to other: Components, tolerance: Double = 0.001) -> Bool {
            abs(red - other.red) <= tolerance
                && abs(green - other.green) <= tolerance
                && abs(blue - other.blue) <= tolerance
                && abs(alpha - other.alpha) <= tolerance
        }
    }

    private static func colorComponents(_ color: Color) -> Components {
        let nsColor = NSColor(color).usingColorSpace(.sRGB) ?? NSColor(color)
        return Components(
            red: Double(nsColor.redComponent),
            green: Double(nsColor.greenComponent),
            blue: Double(nsColor.blueComponent),
            alpha: Double(nsColor.alphaComponent)
        )
    }

    private static func composited(foreground: Color, alpha: Double, over background: Color) -> Color {
        let fg = colorComponents(foreground)
        let bg = colorComponents(background)
        let a = max(0, min(1, alpha))
        return Color(
            .sRGB,
            red: fg.red * a + bg.red * (1 - a),
            green: fg.green * a + bg.green * (1 - a),
            blue: fg.blue * a + bg.blue * (1 - a),
            opacity: fg.alpha * a + bg.alpha * (1 - a)
        )
    }

    private static func contrastRatio(_ lhs: Color, _ rhs: Color) -> Double {
        let l1 = relativeLuminance(lhs)
        let l2 = relativeLuminance(rhs)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    private static func relativeLuminance(_ color: Color) -> Double {
        let c = colorComponents(color)
        func channel(_ value: Double) -> Double {
            value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(c.red) + 0.7152 * channel(c.green) + 0.0722 * channel(c.blue)
    }

    // MARK: - DropdownPanel filtering

    @Test("can exclude description substrings for model filtering")
    func filteringCanIgnoreDescriptionSubstrings() {
        let items = [
            ACPSelectChip.Item(id: "kimi-2.7", name: "kimi-2.7", description: nil),
            ACPSelectChip.Item(id: "claude-opus", name: "Claude Opus", description: "2.7M context"),
            ACPSelectChip.Item(id: "gemini-2.5", name: "Gemini 2.5", description: "2.7M context"),
            ACPSelectChip.Item(id: "gpt-4", name: "GPT-4", description: "2.7M parameters"),
        ]

        let result = ACPSelectChip.filteredItems(items, query: "2.7", searchDescriptions: false)

        #expect(result.map(\.id) == ["kimi-2.7"])
    }

    @Test("default filtering includes description substrings for non-model chips")
    func defaultFilteringIncludesDescriptionSubstrings() {
        let items = [
            ACPSelectChip.Item(id: "standard", name: "Standard", description: "No background processing"),
            ACPSelectChip.Item(id: "fast", name: "Fast", description: "Lower reasoning effort"),
        ]

        let result = ACPSelectChip.filteredItems(items, query: "reasoning")

        #expect(result.map(\.id) == ["fast"])
    }

    @Test("empty query returns all items in order")
    func emptyQueryReturnsAllItems() {
        let items = [
            ACPSelectChip.Item(id: "a", name: "Alpha", description: nil),
            ACPSelectChip.Item(id: "b", name: "Beta", description: nil),
        ]

        #expect(ACPSelectChip.filteredItems(items, query: "").map(\.id) == ["a", "b"])
    }

    @Test("filters case-insensitively by name and id")
    func filteringIsCaseInsensitive() {
        let items = [
            ACPSelectChip.Item(id: "kimi-2.7", name: "Kimi 2.7", description: nil),
            ACPSelectChip.Item(id: "GPT-4", name: "gpt-4", description: nil),
        ]

        #expect(ACPSelectChip.filteredItems(items, query: "KIMI").map(\.id) == ["kimi-2.7"])
        #expect(ACPSelectChip.filteredItems(items, query: "2.7").map(\.id) == ["kimi-2.7"])
    }

    @Test("matching by id still works when name differs")
    func filteringMatchesById() {
        let items = [
            ACPSelectChip.Item(id: "kimi-2.7", name: "Kimi K2", description: nil),
            ACPSelectChip.Item(id: "gemini-2.5", name: "Gemini 2.5", description: nil),
        ]

        #expect(ACPSelectChip.filteredItems(items, query: "kimi-2.7").map(\.id) == ["kimi-2.7"])
    }

    @Test("can exclude hidden identifiers for model filtering")
    func filteringCanIgnoreHiddenIdentifiers() {
        let items = [
            ACPSelectChip.Item(id: "auto", name: "Auto", description: nil),
            ACPSelectChip.Item(id: "provider:gpt-5-composer-2.5", name: "Composer 2.5", description: nil),
            ACPSelectChip.Item(id: "provider:gpt-5-opus-4.8", name: "Opus 4.8", description: nil),
            ACPSelectChip.Item(id: "provider:gpt-5.5", name: "GPT-5.5", description: nil),
            ACPSelectChip.Item(id: "provider:gpt-5-fable-5", name: "Fable 5", description: nil),
        ]

        let result = ACPSelectChip.filteredItems(
            items,
            query: "gpt-5",
            searchDescriptions: false,
            searchIdentifiers: false
        )

        #expect(result.map(\.name) == ["GPT-5.5"])
    }

    @Test("trims whitespace from query before filtering")
    func filteringTrimsWhitespace() {
        let items = [
            ACPSelectChip.Item(id: "kimi-2.7", name: "kimi-2.7", description: nil),
        ]

        #expect(ACPSelectChip.filteredItems(items, query: "  2.7  ").map(\.id) == ["kimi-2.7"])
    }

    // MARK: - Curated sections

    private static let curated: [ACPSelectChip.Item] = {
        func item(_ id: String, _ curation: ACPSelectChip.Item.Curation) -> ACPSelectChip.Item {
            var item = ACPSelectChip.Item(id: id, name: id.uppercased(), description: nil)
            item.curation = curation
            return item
        }
        return [item("pin", .pinned), item("gpt-a", .listed), item("gpt-cur", .hidden),
                item("gpt-old", .hidden), item("gpt-old", .hidden)]
    }()

    @Test("hidden rows appear only for a search, and the hidden current one stays listed once", arguments: [
        ("", ["pin", "gpt-a", "gpt-cur"], []),
        ("gpt", ["gpt-a", "gpt-cur"], ["gpt-old"]),
    ] as [(String, [String], [String])])
    func hiddenRowsAppearOnlyWhenSearching(query: String, listed: [String], hidden: [String]) {
        let sections = ACPSelectChip.sections(
            Self.curated, query: query, selectedId: "gpt-cur", searchDescriptions: false, searchIdentifiers: false)
        #expect(sections.listed.map(\.id) == listed)
        #expect(sections.hidden.map(\.id) == hidden)
    }
}
