import Foundation
import Testing
@testable import AlasIntegrations

/// The streamed gg launch on the platform it runs on. The app's suite covers its process-tree handling on macOS;
/// this one runs on Linux too, where a host starts `gg sync` and `gg land` from Swift concurrency's threads.
struct GGStreamProcessTests {
    @Test(.timeLimit(.minutes(5)))
    func streamedCommandRunsAndFinishesFromAConcurrencyThread() async throws {
        let stream = ProcessGGCommandRunner.streamProcess(
            executable: "/bin/sh", args: ["-c", "printf 'ran\\n'"], cwd: nil, env: nil, timeout: 30
        )
        var lines: [String] = []
        for try await line in stream { lines.append(line) }
        #expect(lines == ["ran"])
    }
}
