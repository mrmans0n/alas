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
}
