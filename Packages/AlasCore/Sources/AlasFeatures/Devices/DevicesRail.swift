import Foundation

/// The Devices rail: the running devices one under the other, each expanded
/// to its screen, collapsed to its header, or moved to a center tab.
public enum DevicesRail {
    public enum Placement: Equatable, Sendable {
        case expanded, collapsed
        /// A center tab shows it; the rail keeps a one-line placeholder.
        case inCenter
    }

    public struct Entry: Equatable, Sendable, Identifiable {
        public let device: DevicesTabState.Running
        public let placement: Placement
        public var id: DevicesTarget { device.id }
    }

    /// A center tab wins over collapsing. Targets that don't run are ignored.
    public static func entries(
        _ running: [DevicesTabState.Running], collapsed: Set<DevicesTarget>, inCenter: Set<DevicesTarget>
    ) -> [Entry] {
        running.map { device in
            let placement: Placement = inCenter.contains(device.id) ? .inCenter
                : collapsed.contains(device.id) ? .collapsed : .expanded
            return Entry(device: device, placement: placement)
        }
    }

    /// The running device a center device tab shows: the one it was opened
    /// for, else, for an emulator that booted again under another serial, the
    /// one from its AVD. A serial another AVD took since doesn't count.
    public static func device(
        forTab deviceID: String, avdName: String?, in running: [DevicesTabState.Running]
    ) -> DevicesTabState.Running? {
        func avd(of device: DevicesTabState.Running) -> String? {
            guard case .android(let target, _) = device.screen else { return nil }
            return target.avdName
        }
        if let same = running.first(where: { $0.id == .simulator(deviceID) || $0.id == .android(deviceID) }),
           avdName == nil || avd(of: same) == avdName {
            return same
        }
        guard let avdName else { return nil }
        return running.first { avd(of: $0) == avdName }
    }
}

/// How tall each expanded device's stage is in the Devices rail. One fills the
/// rail; two or more split it in two, and the rest scroll.
public struct DevicesRailLayout: Equatable, Sendable {
    /// A header, collapsed device or placeholder, with the gap under it.
    public static let rowHeight: Double = 36
    /// The gap between a header and its stage, and between entries.
    public static let gap: Double = 8
    public static let minimumStageHeight: Double = 200

    /// The space a stage adds around its screen, and the least height it
    /// needs whatever the screen's shape, such as for a column of buttons beside it.
    public struct Chrome: Equatable, Sendable {
        public let horizontal: Double
        public let vertical: Double
        public let minimumHeight: Double

        public init(horizontal: Double, vertical: Double, minimumHeight: Double = 0) {
            self.horizontal = horizontal
            self.vertical = vertical
            self.minimumHeight = minimumHeight
        }
    }

    /// The height each expanded stage may take.
    public let stageHeight: Double
    /// Two or more stages: each shrinks to its screen's fitted height.
    public let fitsScreens: Bool

    /// `visibleHeight` is the scroll view's, less its padding. An expanded
    /// entry is a header, a gap and its stage; entries have a gap between them.
    public init(visibleHeight: Double, entries: [DevicesRail.Entry]) {
        let expanded = entries.filter { $0.placement == .expanded }.count
        let shown = Double(min(max(expanded, 1), 2))
        let compact = Double(entries.count - expanded)
        let fixed = compact * Self.rowHeight + shown * (Self.rowHeight + Self.gap) - Self.gap
        stageHeight = max(Self.minimumStageHeight, ((visibleHeight - fixed) / shown).rounded(.down))
        fitsScreens = expanded > 1
    }

    /// The stage's height for a screen of `aspect` (height over width, as
    /// shown) in a rail `width` wide; the whole stage height without one.
    /// Never under `minimumStageHeight` or the chrome's minimum.
    public func height(width: Double, aspect: Double?, chrome: Chrome) -> Double {
        guard fitsScreens, let aspect, aspect > 0 else { return max(stageHeight, chrome.minimumHeight) }
        let fitted = ((width - chrome.horizontal) * aspect + chrome.vertical).rounded(.up)
        return max(Self.minimumStageHeight, chrome.minimumHeight, min(stageHeight, fitted))
    }
}
