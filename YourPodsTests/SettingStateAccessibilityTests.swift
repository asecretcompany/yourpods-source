import XCTest
@testable import YourPods

/// Final review M6 (carry 51). The VoiceOver values of Voice Boost and Normalize Loudness passed catalog KEYS as bare literals
/// (`"settings.toggle.on"`). SwiftUI binds a literal, and an all-literal ternary, to `LocalizedStringKey` (checked by reflecting
/// the modifier: it stores a localized text, where a `String` variable stores it verbatim), and a `LocalizedStringKey` lookup
/// has no default value. The compiled English table has no entry for `settings.toggle.on` or `.off` (their English units are in
/// state `new`, which the catalog compile leaves out; every other language has one), so in English the lookup found nothing
/// and VoiceOver spoke the key. `String(localized:defaultValue:)` carries its English with it. These tests pin the spoken
/// strings, and the views' use of them.
final class SettingStateAccessibilityTests: XCTestCase {

    func test_theSpokenState_isTheWord_notTheKey() {
        XCTAssertEqual(SettingStateAccessibility.value(isOn: true), "On")
        XCTAssertEqual(SettingStateAccessibility.value(isOn: false), "Off")
        XCTAssertEqual(SettingStateAccessibility.value(override: true), "On")
        XCTAssertEqual(SettingStateAccessibility.value(override: false), "Off")
        XCTAssertEqual(SettingStateAccessibility.value(override: nil), "Global Setting")
    }

    private func source(_ path: String) throws -> String {
        var url = URL(fileURLWithPath: #filePath)
        url.deleteLastPathComponent()
        url.deleteLastPathComponent()
        return try String(contentsOf: url.appendingPathComponent(path), encoding: .utf8)
    }

    /// No `.accessibilityValue` in the two views hands SwiftUI a catalog key as a literal again.
    func test_theViews_neverPassACatalogKeyAsAnAccessibilityValue() throws {
        for path in ["YourPods/YourPods/Views/SettingsView.swift", "YourPods/YourPods/Views/Components/PodcastSettingsSheet.swift"] {
            let lines = try source(path).components(separatedBy: "\n")
            let offenders = lines.enumerated().filter { _, line in
                line.contains(".accessibilityValue(") && (line.contains("\"settings.toggle.") || line.contains("? \"Global Setting\""))
            }.map { "\(path):\($0.offset + 1)" }
            XCTAssertEqual(offenders, [], "an accessibility value is a catalog key or an unkeyed literal: use SettingStateAccessibility")
        }
    }

    func test_theViews_speakTheStateThroughTheHelper() throws {
        let settings = try source("YourPods/YourPods/Views/SettingsView.swift")
        XCTAssertTrue(settings.contains(".accessibilityValue(SettingStateAccessibility.value(isOn: settings.voiceBoostEnabled))"))
        XCTAssertTrue(settings.contains(".accessibilityValue(SettingStateAccessibility.value(isOn: settings.normalizeLoudnessEnabled))"))
        let sheet = try source("YourPods/YourPods/Views/Components/PodcastSettingsSheet.swift")
        XCTAssertTrue(sheet.contains(".accessibilityValue(SettingStateAccessibility.value(override: podcast.effectiveSettings.voiceBoost))"))
        XCTAssertTrue(sheet.contains(".accessibilityValue(SettingStateAccessibility.value(override: podcast.effectiveSettings.normalizeLoudness))"))
    }
}
