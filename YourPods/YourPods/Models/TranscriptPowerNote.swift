import SwiftUI
#if os(iOS)
import UIKit
#endif

struct TranscriptPowerState: Equatable, Sendable {
    var isOnBattery: Bool
    var isLowPowerMode: Bool
}

#if os(iOS)
extension TranscriptPowerState {
    /// Only `.unplugged` indicates battery use; `.unknown` (including the simulator) does not.
    init(batteryState: UIDevice.BatteryState, isLowPowerMode: Bool) {
        self.init(isOnBattery: batteryState == .unplugged, isLowPowerMode: isLowPowerMode)
    }
}
#endif

enum TranscriptPowerNotePolicy {
    /// Show the note beside Generate only on iPhone and iPad, on battery or in Low Power Mode.
    static func showsBesideGenerate(device: SyncChoiceDevice, power: TranscriptPowerState) -> Bool {
        switch device {
        case .iPhone, .iPad: power.isOnBattery || power.isLowPowerMode
        case .mac: false
        }
    }
}

/// Lets tests and previews supply power state without touching `UIDevice`.
struct TranscriptPowerReader: Sendable {
    var read: @MainActor @Sendable () -> TranscriptPowerState

    static let system = Self {
        #if os(iOS)
        let device = UIDevice.current
        if !device.isBatteryMonitoringEnabled {
            device.isBatteryMonitoringEnabled = true
        }
        return TranscriptPowerState(batteryState: device.batteryState,
                                    isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
        #else
        return TranscriptPowerState(isOnBattery: false, isLowPowerMode: false)
        #endif
    }
}

extension EnvironmentValues {
    @Entry var transcriptPowerReader: TranscriptPowerReader = .system
}
