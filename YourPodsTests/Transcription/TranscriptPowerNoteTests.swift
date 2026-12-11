import UIKit
import XCTest
@testable import YourPods

@MainActor
final class TranscriptPowerNoteTests: XCTestCase {
    func test_showsBesideGenerate_table() {
        let rows: [(device: SyncChoiceDevice, battery: Bool, lowPower: Bool, shown: Bool)] = [
            (.iPhone, false, false, false), (.iPhone, true, false, true),
            (.iPhone, false, true, true), (.iPhone, true, true, true),
            (.iPad, false, false, false), (.iPad, true, false, true),
            (.iPad, false, true, true), (.iPad, true, true, true),
            (.mac, false, false, false), (.mac, true, false, false),
            (.mac, false, true, false), (.mac, true, true, false),
        ]
        for row in rows {
            XCTAssertEqual(TranscriptPowerNotePolicy.showsBesideGenerate(
                device: row.device, power: .init(isOnBattery: row.battery, isLowPowerMode: row.lowPower)),
                row.shown, "\(row)")
        }
    }

    func test_batteryState_mapsOnlyUnpluggedToOnBattery() {
        let rows: [(state: UIDevice.BatteryState, isOnBattery: Bool)] = [
            (.unplugged, true), (.charging, false), (.full, false), (.unknown, false),
        ]
        for row in rows {
            for lowPower in [false, true] {
                XCTAssertEqual(TranscriptPowerState(batteryState: row.state, isLowPowerMode: lowPower),
                               .init(isOnBattery: row.isOnBattery, isLowPowerMode: lowPower),
                               "\(row.state), Low Power Mode: \(lowPower)")
            }
        }
    }

    func test_powerNote_perDevice() {
        let rows: [(SyncChoiceDevice, String)] = [
            (.iPhone, "Transcribing uses more battery. If you plan to transcribe several episodes, plug in your iPhone first."),
            (.iPad, "Transcribing uses more battery. If you plan to transcribe several episodes, plug in your iPad first."),
            (.mac, "Transcribing uses more battery. If you plan to transcribe several episodes, plug in your Mac first."),
        ]
        for (device, note) in rows {
            XCTAssertEqual(TranscriptDeviceCopy.powerNote(device), note, "\(device)")
        }
    }

    func test_theNoteIsInSettingsOnEveryPlatform_andBesideGenerateBehindThePolicy() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("YourPods/YourPods/Views")
        let settings = try String(contentsOf: root.appendingPathComponent("Transcription/TranscriptionSettingsView.swift"),
                                  encoding: .utf8).filter { !$0.isWhitespace }
        XCTAssertTrue(settings.contains(
            "Text(TranscriptDeviceCopy.appleModel(device)).foregroundStyle(.secondary)Text(TranscriptDeviceCopy.powerNote(.current))"),
            "The shared Settings section should show the note after the Apple-model explanation.")

        let reader = try String(contentsOf: root.appendingPathComponent("Components/TranscriptListSheet.swift"),
                                encoding: .utf8)
        let readiness = try XCTUnwrap(reader.components(separatedBy: "private func readinessActions(").dropFirst().first)
        let ready = try XCTUnwrap(readiness.components(separatedBy: "case .some(.ready):").dropFirst().first)
            .components(separatedBy: "case .some(.downloadRequired):")[0].filter { !$0.isWhitespace }
        XCTAssertTrue(ready.contains(
            "ifTranscriptPowerNotePolicy.showsBesideGenerate(device:.current,power:powerState){Text(TranscriptDeviceCopy.powerNote(.current))"),
            "The ready reader should show the note only when the power policy allows it.")
    }
}
