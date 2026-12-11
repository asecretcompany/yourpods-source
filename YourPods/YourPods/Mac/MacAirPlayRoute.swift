import CoreAudio
import os

/// Whether the Mac's default sound output is an AirPlay device. Read-only HAL access: no listener, no audio unit.
enum MacAirPlayRoute {
    private static let logger = Logger(subsystem: "com.yourpods", category: "MacAutomaticPause")

    static func isAirPlay(transport: UInt32?) -> Bool {
        transport == kAudioDeviceTransportTypeAirPlay
    }

    /// The default output device's transport type; `false` on any failed read.
    static func currentOutputIsAirPlay() -> Bool {
        guard let device = read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice),
              device != 0 else { return false }
        return isAirPlay(transport: read(device, kAudioDevicePropertyTransportType))
    }

    private static func read(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
        guard status == noErr else {
            logger.debug("⟦mac-airplay⟧ readFailed object=\(object) selector=\(selector) status=\(status)")
            return nil
        }
        return value
    }
}
