import Testing
import Foundation
@testable import Alas

/// Exercises the embedded Ghostty runtime used by local and peer consoles.
@MainActor
struct AlasGhosttySmokeTests {
    @Test func canCreateAppFromGeneratedFile() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-ghostty-test-\(UUID().uuidString).config")
        try """
        font-family = "JetBrains Mono"
        font-size = 13
        cursor-style = bar
        scrollback-limit = 10000
        background = #111D20
        foreground = #E3EDF1
        """.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }

        let app = try AlasGhostty.App(configPath: url.path)
        _ = app
    }

    @Test func unmountedSurfaceUsesFullLogicalFrameForItsGrid() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-ghostty-test-\(UUID().uuidString).config")
        try """
        window-padding-x = 0
        window-padding-y = 0
        """.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }

        let app = try AlasGhostty.App(configPath: url.path)
        let surface = AlasGhostty.SurfaceView(app: app, configuration: .init(command: "/bin/cat"))
        let cell = try #require(surface.cellSize)
        let grid = try #require(surface.gridSize)

        #expect(grid.columns == Int(surface.bounds.width / cell.width))
        #expect(grid.rows == Int(surface.bounds.height / cell.height))
    }
}
