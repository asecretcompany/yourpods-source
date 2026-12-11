import XCTest
import CoreAudio
@testable import YourPods

final class MacAirPlayRouteTests: XCTestCase {
    func test_isAirPlay_onlyForTheAirPlayTransport() {
        let rows: [(UInt32?, Bool)] = [(kAudioDeviceTransportTypeAirPlay, true), (kAudioDeviceTransportTypeBuiltIn, false),
                                       (kAudioDeviceTransportTypeBluetooth, false), (kAudioDeviceTransportTypeUSB, false), (nil, false)]
        for (transport, expected) in rows { XCTAssertEqual(MacAirPlayRoute.isAirPlay(transport: transport), expected) }
    }
}
