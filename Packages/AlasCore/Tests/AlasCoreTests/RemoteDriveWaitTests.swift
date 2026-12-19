import AlasRemoteKit
import Testing

/// `RemoteDriveWait` is main-actor isolated, so its fake state is too.
@MainActor
struct RemoteDriveWaitTests {
    @MainActor
    final class Peer {
        var driving = false
        var takeOvers = 0
        var performed: [String] = []
    }

    @Test(.timeLimit(.minutes(5)))
    func watchingDeviceTakesOverAndRunsOnlyOnceItDrives() async throws {
        let peer = Peer()
        let run = Task { @MainActor in
            await RemoteDriveWait.asDriver(
                isDriving: { peer.driving },
                takeOver: { peer.takeOvers += 1 },
                timeout: .seconds(120)
            ) { peer.performed.append("ship") }
        }
        try await eventually { await MainActor.run { peer.takeOvers == 1 } }
        // Still waiting for the lease: nothing went out ahead of it.
        #expect(peer.performed.isEmpty)
        peer.driving = true
        await run.value
        #expect(peer.performed == ["ship"])
        #expect(peer.takeOvers == 1)
    }

    @Test
    func leaseThatNeverArrivesStillRunsSoTheHostCanRefuse() async {
        let peer = Peer()
        await RemoteDriveWait.asDriver(
            isDriving: { peer.driving },
            takeOver: { peer.takeOvers += 1 },
            timeout: .milliseconds(10)
        ) { peer.performed.append("ship") }
        #expect(peer.takeOvers == 1)
        #expect(peer.performed == ["ship"])
    }
}
