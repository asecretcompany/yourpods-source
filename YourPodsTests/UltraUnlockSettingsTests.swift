import SwiftUI
import XCTest
@testable import YourPods

/// The "Unlock without confirming" switch: what the control reads and writes, through the same
/// binding the switch uses (`UltraUnlockSettings.instantBinding`). `SettingsSyncUltraKeysTests` covers the key's storage and wire; this
/// covers the control.
///
/// The rule: absent reads as the default, which is off ("confirm before spending"). Showing a control is a read, so
/// showing it must write nothing; only the listener's choice writes.
final class UltraUnlockSettingsTests: XCTestCase {

    private static func isolatedDefaults() -> (defaults: UserDefaults, suite: String) {
        let suite = "UltraUnlockSettingsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    /// Every key the suite stores, so a test can say that nothing else changed.
    private static func storedKeys(_ defaults: UserDefaults, _ suite: String) -> Set<String> {
        Set((defaults.persistentDomain(forName: suite) ?? [:]).keys)
    }

    func test_theSwitch_readsOff_forADeviceThatNeverSetIt_andShowingItWritesNothing() {
        let (defaults, suite) = Self.isolatedDefaults()
        let settings = SettingsManager(defaults: defaults)
        let before = Self.storedKeys(defaults, suite)

        let binding = UltraUnlockSettings.instantBinding(settings)
        XCTAssertFalse(binding.wrappedValue, "absent reads as off: the listener is asked to confirm")
        _ = settings.asProfilePayload()   // what a sync cycle reads in the meantime

        XCTAssertNil(defaults.object(forKey: "ultraInstantUnlock"), "drawing the switch must not store a value")
        XCTAssertEqual(Self.storedKeys(defaults, suite), before)
    }

    func test_turningTheSwitchOn_writesTheSyncedKey_andTheNextPayloadCarriesIt() {
        let (defaults, suite) = Self.isolatedDefaults()
        let settings = SettingsManager(defaults: defaults)
        let before = Self.storedKeys(defaults, suite)
        let binding = UltraUnlockSettings.instantBinding(settings)

        binding.wrappedValue = true

        XCTAssertTrue(settings.ultraInstantUnlock)
        XCTAssertEqual(defaults.object(forKey: "ultraInstantUnlock") as? Bool, true, "the existing synced key, stored as a Bool")
        XCTAssertTrue(binding.wrappedValue)
        XCTAssertEqual(settings.asProfilePayload()["ultraInstantUnlock"], .bool(true), "and it is what the next sync sends")
        XCTAssertEqual(Self.storedKeys(defaults, suite), before.union(["ultraInstantUnlock"]), "the switch touches no other key")
    }

    func test_turningTheSwitchOffAgain_storesFalse_andTheNextPayloadCarriesIt() {
        let (defaults, _) = Self.isolatedDefaults()
        let settings = SettingsManager(defaults: defaults)
        let binding = UltraUnlockSettings.instantBinding(settings)

        binding.wrappedValue = true
        binding.wrappedValue = false

        XCTAssertFalse(settings.ultraInstantUnlock)
        XCTAssertEqual(defaults.object(forKey: "ultraInstantUnlock") as? Bool, false, "a choice is stored, even the default")
        XCTAssertEqual(settings.asProfilePayload()["ultraInstantUnlock"], .bool(false))
    }

    func test_theSwitch_showsAValueSyncWrote() {
        let (defaults, _) = Self.isolatedDefaults()
        let settings = SettingsManager(defaults: defaults)
        settings.ultraInstantUnlock = true   // what `applyServerValues` does for a remote `true`
        XCTAssertTrue(UltraUnlockSettings.instantBinding(settings).wrappedValue)
    }

    /// The switch is the card's gate: off asks first, on unlocks at once.
    func test_theSwitch_decidesWhetherAnUnlockAsksFirst() {
        let (defaults, _) = Self.isolatedDefaults()
        let settings = SettingsManager(defaults: defaults)
        let binding = UltraUnlockSettings.instantBinding(settings)
        let state = UltraCardState.unlock(cost: 66, lengthKnown: true, already: false, balance: 100)

        XCTAssertEqual(UltraUnlockAction.decide(state: state, instant: settings.ultraInstantUnlock, rateLimited: false),
                       .confirm(cost: 66, lengthKnown: true, already: false, balance: 100), "off: the native dialog")
        binding.wrappedValue = true
        XCTAssertEqual(UltraUnlockAction.decide(state: state, instant: settings.ultraInstantUnlock, rateLimited: false),
                       .unlockNow, "on: one tap unlocks")
        binding.wrappedValue = false
        XCTAssertEqual(UltraUnlockAction.decide(state: state, instant: settings.ultraInstantUnlock, rateLimited: false),
                       .confirm(cost: 66, lengthKnown: true, already: false, balance: 100), "and off asks again")
    }
}

/// The "Show allowance gauge" switch: the binding the switch uses. Showing it writes nothing; the listener's
/// change is the pick that the next payload carries (left out of a push until the switch is touched).
final class UltraGaugeSettingsTests: XCTestCase {
    func test_theGaugeSwitch_readsOffWithoutWriting_andAChangeIsAPickThatTheNextPayloadCarries() {
        let suite = "UltraGaugeSettingsTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return XCTFail("no suite") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        let binding = UltraGaugeSettings.binding(settings)
        XCTAssertFalse(binding.wrappedValue, "absent reads off")
        _ = settings.asProfilePayload()
        XCTAssertNil(defaults.object(forKey: "ultraGauge"), "drawing the switch is not a pick")
        binding.wrappedValue = true
        XCTAssertTrue(settings.ultraGauge)
        XCTAssertEqual(settings.asProfilePayload()["ultraGauge"], .bool(true), "the listener's change goes out")
        binding.wrappedValue = false
        XCTAssertEqual(settings.asProfilePayload()["ultraGauge"], .bool(false), "turning it off again is a pick too")
    }
}
