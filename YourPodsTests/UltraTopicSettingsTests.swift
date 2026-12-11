import SwiftUI
import XCTest
@testable import YourPods

/// The Topics settings controls (task 9): two switches and a choice for the synced keys `ultraTopicJumpNote`,
/// `ultraTopicJumpSound` and `ultraTopicNext`. `SettingsSyncUltraKeysTests` holds the keys' storage and wire; this holds what the
/// controls read and write, through the same binding the picker uses (`UltraTopicSettings.nextBinding`).
///
/// The rule from the spec: absent reads as the default, a value of another type or an unknown word reads as the default and is
/// never rewritten. Showing a control is a read, so showing it must write nothing; only the listener's choice writes.
final class UltraTopicSettingsTests: XCTestCase {

    private static func isolatedDefaults() -> UserDefaults {
        let suite = "UltraTopicSettingsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    /// The topic keys' values in `defaults`, so a test can say that nothing changed.
    private static func topicKeys(in defaults: UserDefaults) -> [String: String] {
        let keys = ["ultraTopicJumpNote", "ultraTopicJumpSound", "ultraTopicNext"]
        return Dictionary(uniqueKeysWithValues: keys.map { ($0, defaults.object(forKey: $0).map { "\($0)" } ?? "<absent>") })
    }

    // MARK: - What the picker shows

    func test_theNextPicker_showsItemOnlyForTheWordItem_andAgreesWithWhatNextDoes() {
        let rows: [(raw: String?, shown: String)] = [
            (nil, "part"), ("part", "part"), ("item", "item"),
            ("Item", "part"), ("ITEM", "part"), ("items", "part"), (" item", "part"), ("", "part"), ("after-the-topic", "part"),
        ]
        for row in rows {
            let settings = SettingsManager(defaults: Self.isolatedDefaults())
            settings.ultraTopicNextRaw = row.raw
            let name = "ultraTopicNext = \(String(describing: row.raw))"
            XCTAssertEqual(UltraTopicSettings.nextChoice(raw: settings.ultraTopicNextRaw), row.shown, name)
            XCTAssertEqual(UltraTopicSettings.nextBinding(settings).wrappedValue, row.shown, "\(name): the binding reads the same")
            XCTAssertEqual(UltraTopicSettings.nextChoice(raw: row.raw) == UltraTopicSettings.nextItem, settings.ultraTopicNextLeavesTopic,
                           "\(name): the picker and the player read one rule")
        }
    }

    // MARK: - Showing writes nothing

    func test_showingTheControls_writesNothing_forAnUnknownWordAWrongTypeOrAnAbsentKey() {
        let rows: [(name: String, next: Any?, note: Any?, sound: Any?)] = [
            ("nothing stored", nil, nil, nil),
            ("an unknown word", "after-the-topic", nil, nil),
            ("another case of a known word", "Item", nil, nil),
            ("a number for the word", 7, nil, nil),
            ("an array for the word", ["item"], nil, nil),
            ("a word for each switch", "item", "yes", "no"),
            ("a list for each switch", "part", ["on"], ["off"]),
        ]
        for row in rows {
            let defaults = Self.isolatedDefaults()
            for (key, value) in [("ultraTopicNext", row.next), ("ultraTopicJumpNote", row.note), ("ultraTopicJumpSound", row.sound)] {
                if let value { defaults.set(value, forKey: key) }
            }
            let before = Self.topicKeys(in: defaults)
            let settings = SettingsManager(defaults: defaults)

            // What the section reads to draw itself, and what a sync cycle reads in the meantime.
            XCTAssertTrue(settings.ultraTopicJumpNote, "\(row.name): a missing or wrong-typed switch reads on")
            XCTAssertTrue(settings.ultraTopicJumpSound, "\(row.name): a missing or wrong-typed switch reads on")
            XCTAssertEqual(UltraTopicSettings.nextBinding(settings).wrappedValue, row.next as? String == "item" ? "item" : "part", row.name)
            _ = settings.asProfilePayload()

            XCTAssertEqual(Self.topicKeys(in: defaults), before, "\(row.name): drawing the controls must not rewrite a stored value")
        }
    }

    // MARK: - A choice writes

    func test_choosingAWord_writesThatWordOverAnUnknownOne_andTouchesNoOtherKey() {
        let defaults = Self.isolatedDefaults()
        defaults.set("after-the-topic", forKey: "ultraTopicNext")
        let settings = SettingsManager(defaults: defaults)
        let binding = UltraTopicSettings.nextBinding(settings)
        XCTAssertEqual(binding.wrappedValue, "part", "an unknown word is shown as the default")

        binding.wrappedValue = "item"
        XCTAssertEqual(defaults.string(forKey: "ultraTopicNext"), "item", "the listener's choice replaces the unknown word")
        XCTAssertTrue(settings.ultraTopicNextLeavesTopic)
        XCTAssertEqual(binding.wrappedValue, "item")
        XCTAssertEqual(settings.asProfilePayload()["ultraTopicNext"], .string("item"), "and it is what the next sync sends")
        XCTAssertNil(defaults.object(forKey: "ultraTopicJumpNote"), "choosing Next leaves the switches' keys unwritten")
        XCTAssertNil(defaults.object(forKey: "ultraTopicJumpSound"))

        binding.wrappedValue = "part"
        XCTAssertEqual(defaults.string(forKey: "ultraTopicNext"), "part", "choosing the default is still a choice: it is stored")
        XCTAssertFalse(settings.ultraTopicNextLeavesTopic)
    }
}
