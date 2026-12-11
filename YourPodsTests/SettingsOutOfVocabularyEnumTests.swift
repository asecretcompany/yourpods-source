import XCTest
@testable import YourPods

/// Out-of-vocabulary values of enum keys: a value of an enum key that this build's parser does
/// not know is held verbatim, read as the default, never dirty (a sparse push never carries it as a change or as a null), and
/// re-sent only in a push that carries the device's whole settings state.
///
/// The five keys: `glassAppearance`, `syncConflictStrategy`, `queueRemoval`, `autopilot`, `recentArtworkSize`. `queueRemoval` and
/// `autopilot` store LOCAL vocabulary in their own defaults keys (`queueRemovalAction`, `defaultAutoQueueMode`), so the held value
/// lives under its own key, `heldServerValue_<wireKey>`: a wire word that happens to spell a local word ("normal") must never be
/// read back as that local word.
final class SettingsOutOfVocabularyEnumTests: XCTestCase {

    private var suiteNames: [String] = []

    override func tearDown() {
        for name in suiteNames { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        suiteNames = []
        super.tearDown()
    }

    /// A fresh, isolated manager per call: a `UserDefaults(suiteName:)` per test row, removed in tearDown.
    private func makeSettings() -> SettingsManager {
        let name = "SettingsOutOfVocabularyEnumTests.\(UUID().uuidString)"
        suiteNames.append(name)
        guard let defaults = UserDefaults(suiteName: name) else {
            XCTFail("could not create the isolated defaults suite")
            return SettingsManager(defaults: .standard)
        }
        return SettingsManager(defaults: defaults)
    }

    /// (wire key; the default read while a value is held, as a wire word; a known non-default wire word; a non-default local pick;
    /// the property read as a wire word). An instance computed property, not a `static let`: a static array of closures is not
    /// Sendable under Swift 6.
    private var keys: [(wireKey: String, defaultWire: String, known: String,
                        pick: (SettingsManager) -> Void, read: (SettingsManager) -> String)] { [
        ("glassAppearance", "regular", "classic", { $0.glassAppearance = .classic }, { $0.glassAppearance.rawValue }),
        ("syncConflictStrategy", "ask", "deviceWins", { $0.syncConflictStrategy = .deviceWins }, { $0.syncConflictStrategy.rawValue }),
        ("queueRemoval", "ask", "remove", { $0.queueRemovalAction = .removeOnly }, { $0.queueRemovalAction.serverValue }),
        ("autopilot", "off", "playNext", { $0.defaultAutoQueueMode = .priority }, { $0.defaultAutoQueueMode.serverValue }),
        ("recentArtworkSize", "default", "small", { $0.recentArtworkSize = .small }, { $0.recentArtworkSize.rawValue }),
    ] }
    private let future = AnyCodableValue.string("futureValue")

    private func profile(_ name: String, _ payload: [String: AnyCodableValue]) -> ProProfileSettings {
        ProProfileSettings(profileName: name, payload: payload, updatedAt: nil)
    }

    // MARK: - Fresh adopt

    func test_freshAdopt_holdsAnUnknownValue_readsTheDefault_andNeverPushesIt_table() {
        for row in keys {
            let s = makeSettings()
            row.pick(s)   // so the default read below is provably the default, not the prior pick
            let push = s.applyFromProfileConfirmingPush(profile("oov", [row.wireKey: future]), profileName: "oov")

            XCTAssertEqual(row.read(s), row.defaultWire, "\(row.wireKey): an unknown value reads as the default")
            XCTAssertEqual(s.heldServerValue(forWireKey: row.wireKey), "futureValue", "\(row.wireKey): held verbatim")
            XCTAssertEqual(s.asProfilePayload()[row.wireKey], future, "\(row.wireKey): a whole-state payload re-emits it unchanged")
            XCTAssertNil(push[row.wireKey], "\(row.wireKey): never a change of this device's")

            let again = s.applyFromProfileConfirmingPush(profile("oov", [row.wireKey: future]), profileName: "oov")
            XCTAssertNil(again[row.wireKey], "\(row.wireKey): and not on the next pull either")
        }
    }

    // MARK: - Steady state

    func test_steadyState_anUnknownValueArrivingLater_isHeld_andNeverRewritten_table() {
        for row in keys {
            let s = makeSettings()
            s.applyFromProfileConfirmingPush(profile("oov", [row.wireKey: .string(row.defaultWire)]), profileName: "oov")
            let second = s.applyFromProfileConfirmingPush(profile("oov", [row.wireKey: future]), profileName: "oov")

            XCTAssertNil(second[row.wireKey], "\(row.wireKey): the arrival is the server's change, not ours")
            XCTAssertEqual(s.heldServerValue(forWireKey: row.wireKey), "futureValue", "\(row.wireKey): held")
            XCTAssertEqual(row.read(s), row.defaultWire, "\(row.wireKey): read as the default")
            XCTAssertEqual(s.asProfilePayload()[row.wireKey], future, "\(row.wireKey): emitted verbatim in a whole-state payload")

            let third = s.applyFromProfileConfirmingPush(profile("oov", [row.wireKey: future]), profileName: "oov")
            XCTAssertNil(third[row.wireKey], "\(row.wireKey): never rewritten by a later pull")
        }
    }

    // MARK: - The one-time migration re-assert

    func test_migrationReassert_neverOverwritesAnUnknownServerValue_table() {
        for row in keys {
            let s = makeSettings()
            row.pick(s)
            s.markProFirstSyncCompleted(profileName: "oov")   // no base: the migration branch
            let push = s.applyFromProfile(profile("oov", [row.wireKey: future]), profileName: "oov")
            XCTAssertNil(push[row.wireKey], "\(row.wireKey): the one-time re-assert must not rewrite another device's value")

            s.commitProfilePush(push, profileName: "oov")
            let steady = s.applyFromProfileConfirmingPush(profile("oov", [row.wireKey: future]), profileName: "oov")
            XCTAssertNil(steady[row.wireKey], "\(row.wireKey): nor the next cycle")
            XCTAssertEqual(s.heldServerValue(forWireKey: row.wireKey), "futureValue", "\(row.wireKey): held once adopted")
            XCTAssertEqual(row.read(s), row.defaultWire, "\(row.wireKey): read as the default")
            XCTAssertEqual(s.asProfilePayload()[row.wireKey], future, "\(row.wireKey): emitted verbatim")
        }
    }

    // MARK: - A pick or a known server value replaces the hold

    func test_aLocalPickOrALaterKnownServerValue_replacesTheHeldValue_table() {
        for row in keys {
            // (a) A local pick is a real edit: it clears the hold and is pushed against the unchanged server value.
            let a = makeSettings()
            a.applyFromProfileConfirmingPush(profile("oov", [row.wireKey: future]), profileName: "oov")
            row.pick(a)
            XCTAssertNil(a.heldServerValue(forWireKey: row.wireKey), "\(row.wireKey): a pick clears the hold")
            let pickedWire = row.read(a)
            XCTAssertEqual(a.asProfilePayload()[row.wireKey], .string(pickedWire), "\(row.wireKey): the payload carries the pick")
            let push = a.applyFromProfileConfirmingPush(profile("oov", [row.wireKey: future]), profileName: "oov")
            XCTAssertEqual(push[row.wireKey], .string(pickedWire),
                           "\(row.wireKey): a real local edit with the server unchanged since base goes out")

            // (b) A later known server value replaces the hold.
            let b = makeSettings()
            b.applyFromProfileConfirmingPush(profile("oov", [row.wireKey: future]), profileName: "oov")
            b.applyFromProfileConfirmingPush(profile("oov", [row.wireKey: .string(row.known)]), profileName: "oov")
            XCTAssertNil(b.heldServerValue(forWireKey: row.wireKey), "\(row.wireKey): a known value replaces the hold")
            XCTAssertEqual(row.read(b), row.known, "\(row.wireKey): and is applied")
        }
    }

    // MARK: - A profile switch

    func test_aHeldValue_neverLeavesInAnotherProfilesSparsePush_table() {
        for row in keys {
            // 1. Another profile fresh-adopts a server that lacks the key.
            let one = makeSettings()
            one.applyFromProfileConfirmingPush(profile("oov", [row.wireKey: future]), profileName: "oov")
            let p1 = one.applyFromProfileConfirmingPush(profile("other", [:]), profileName: "other")
            XCTAssertNil(p1[row.wireKey], "\(row.wireKey) (1): the seeded loop leaves a held key out")
            XCTAssertEqual(one.heldServerValue(forWireKey: row.wireKey), "futureValue", "\(row.wireKey) (1): still held")

            // 2. Another profile has no server view.
            let two = makeSettings()
            two.applyFromProfileConfirmingPush(profile("oov", [row.wireKey: future]), profileName: "oov")
            let p2 = two.applyFromProfile(nil, profileName: "other")
            XCTAssertNil(p2[row.wireKey], "\(row.wireKey) (2): a no-server-view push never carries a held key")

            // 3. Another profile in steady state: the never-dirty key follows that server.
            let three = makeSettings()
            three.applyFromProfileConfirmingPush(profile("other", [row.wireKey: .string(row.known)]), profileName: "other")
            three.applyFromProfileConfirmingPush(profile("oov", [row.wireKey: future]), profileName: "oov")
            let p3 = three.applyFromProfileConfirmingPush(profile("other", [row.wireKey: .string(row.known)]), profileName: "other")
            XCTAssertNil(p3[row.wireKey], "\(row.wireKey) (3): the held value is not this profile's edit")
            XCTAssertEqual(row.read(three), row.known, "\(row.wireKey) (3): the key follows that server")
            XCTAssertNil(three.heldServerValue(forWireKey: row.wireKey), "\(row.wireKey) (3): the known value replaced the hold")

            // 4. Another profile migrates.
            let four = makeSettings()
            four.applyFromProfileConfirmingPush(profile("oov", [row.wireKey: future]), profileName: "oov")
            four.markProFirstSyncCompleted(profileName: "other")
            let p4 = four.applyFromProfile(profile("other", [row.wireKey: .string(row.known)]), profileName: "other")
            XCTAssertNil(p4[row.wireKey], "\(row.wireKey) (4): the migration re-assert leaves a held key out")
        }
    }

    // MARK: - isOutOfVocabulary

    func test_isOutOfVocabulary_table() {
        for row in keys {
            XCTAssertTrue(SettingsManager.isOutOfVocabulary(future, forWireKey: row.wireKey), "\(row.wireKey): an unknown word")
            XCTAssertFalse(SettingsManager.isOutOfVocabulary(.string(row.defaultWire), forWireKey: row.wireKey), "\(row.wireKey): its default")
            XCTAssertFalse(SettingsManager.isOutOfVocabulary(.string(row.known), forWireKey: row.wireKey), "\(row.wireKey): a known word")
            XCTAssertFalse(SettingsManager.isOutOfVocabulary(.null, forWireKey: row.wireKey), "\(row.wireKey): null is not a word")
            XCTAssertFalse(SettingsManager.isOutOfVocabulary(.int(1), forWireKey: row.wireKey), "\(row.wireKey): another type is not a word")
            XCTAssertFalse(SettingsManager.isOutOfVocabulary(nil, forWireKey: row.wireKey), "\(row.wireKey): absent is not a word")
        }
        XCTAssertFalse(SettingsManager.isOutOfVocabulary(future, forWireKey: "startPage"), "a key outside the five")
        XCTAssertTrue(SettingsManager.isOutOfVocabulary(.string("normal"), forWireKey: "autopilot"),
                      "'normal' is a LOCAL word, out of the wire vocabulary")
        XCTAssertEqual(SettingsManager.heldEnumWireKeys.sorted(), keys.map(\.wireKey).sorted(), "the five keys, no more")
    }
}
