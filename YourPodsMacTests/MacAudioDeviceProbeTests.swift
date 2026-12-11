// YourPodsMacTests/MacAudioDeviceProbeTests.swift
import XCTest
@testable import YourPods

/// The audio-device probe. Read-only: pure rules and line formats, and that this test
/// host runs no probe.
@MainActor
final class MacAudioDeviceProbeTests: XCTestCase {
    func test_isEnabled_onlyWhenAskedAndNotATestHost() {
        let rows: [(requested: Bool, testHost: Bool, expected: Bool)] = [
            (false, false, false), (true, false, true), (true, true, false), (false, true, false),
        ]
        for row in rows {
            XCTAssertEqual(MacAudioDeviceProbe.isEnabled(requested: row.requested, isTestHost: row.testHost),
                           row.expected, "requested=\(row.requested) testHost=\(row.testHost)")
        }
    }

    func test_thisTestHost_hasNoProbe() {
        XCTAssertFalse(MacAudioDeviceProbe.isRunning)
    }

    func test_fourCC() {
        let rows: [(code: UInt32, text: String)] = [
            (0x626C_746E, "bltn"), (0x626C_7565, "blue"), (0x6169_7270, "airp"), (0, "0"), (7, "7"),
        ]
        for row in rows {
            XCTAssertEqual(MacAudioDeviceProbe.fourCC(row.code), row.text)
        }
    }

    func test_lines() {
        XCTAssertEqual(
            MacAudioDeviceProbe.outputLine(event: "initial", device: 73, name: "MacBook Pro Speakers",
                                           transport: 0x626C_746E, dataSource: 0x6973_706B, playing: true),
            "⟦mac-audio⟧ event=initial output=73 name=\"MacBook Pro Speakers\" transport=bltn dataSource=ispk playing=true")
        XCTAssertEqual(
            MacAudioDeviceProbe.outputLine(event: "defaultOutputChanged", device: 91, name: "AirPods",
                                           transport: 0x626C_7565, dataSource: nil, playing: nil),
            "⟦mac-audio⟧ event=defaultOutputChanged output=91 name=\"AirPods\" transport=blue dataSource=none playing=unknown")
        XCTAssertEqual(
            MacAudioDeviceProbe.inputLine(event: "runningChanged", device: 80, name: "MacBook Pro Microphone",
                                          runningSomewhere: true),
            "⟦mac-audio⟧ event=runningChanged input=80 name=\"MacBook Pro Microphone\" runningSomewhere=1")
    }
}
