import Foundation

/// A take-over is granted by the host asynchronously, and a verb such as Ship
/// may travel on a different connection than the take-over, so it can't rely
/// on arriving second. Waits until this device drives the session.
public enum RemoteDriveWait {
    /// True once `isDriving` holds; false when `timeout` passes first.
    @MainActor
    public static func untilDriving(_ isDriving: () -> Bool, timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !isDriving() {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    /// Runs a verb only the session's driver may send, such as `/ship`: a
    /// watching device takes over first and runs it once the lease is its own.
    /// On a timeout it still runs, so the host's refusal tells the user why
    /// instead of the accepted command vanishing.
    @MainActor
    public static func asDriver(
        isDriving: () -> Bool,
        takeOver: () -> Void,
        timeout: Duration = .seconds(5),
        perform: () async -> Void
    ) async {
        if !isDriving() {
            takeOver()
            _ = await untilDriving(isDriving, timeout: timeout)
        }
        await perform()
    }
}
