import XCTest
@testable import YourPods

/// The "Get started" card's stored record: its transitions, its device-local keys, and the played latch.
/// Every assertion here guards something that fails silently: a hidden card that comes back, a bad stored value that
/// revives it, or a key that leaks into the synced settings payload.
final class GetStartedStateTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "GetStartedStateTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func manager() -> SettingsManager { SettingsManager(defaults: defaults) }

    private let sixKeys = ["getStartedStatus", "getStartedHandTicks", "getStartedSawExample", "getStartedSawEverywhere",
                           "hasEverPlayed", "hasEverPlayedChecked"]

    // MARK: - Record transitions

    func test_record_transitions() {
        let table: [(from: GetStartedRecord.Status, onboarded: Bool, expected: GetStartedRecord.Status)] = [
            (.unknown, true, .active),
            (.unknown, false, .unknown),
            (.hidden, true, .hidden),
            (.active, true, .active),
        ]
        for row in table {
            let record = GetStartedRecord(status: row.from)
            XCTAssertEqual(record.activatedIfEligible(hasCompletedOnboarding: row.onboarded).status, row.expected,
                           "\(row.from) with onboarded=\(row.onboarded)")
        }
    }

    func test_hidden_setsStatusHidden() {
        XCTAssertEqual(GetStartedRecord(status: .active).hidden().status, .hidden)
    }

    func test_reopen_activates_andClearsTheDeviceMarks() {
        let record = GetStartedRecord(status: .hidden, handTicks: [.addShows, .play], sawExample: true, sawEverywhere: true)
        let reopened = record.reopened()
        XCTAssertEqual(reopened, GetStartedRecord(status: .active, handTicks: [], sawExample: false, sawEverywhere: false))
    }

    func test_toggleHandTick_addsThenRemoves() {
        let start = GetStartedRecord(status: .active)
        let ticked = start.togglingHandTick(.everywhere, isDoneByFact: false)
        XCTAssertEqual(ticked.handTicks, [.everywhere])
        let unticked = ticked.togglingHandTick(.everywhere, isDoneByFact: false)
        XCTAssertEqual(unticked.handTicks, [])
    }

    func test_toggleHandTick_onAFactDoneStep_isANoOp() {
        let start = GetStartedRecord(status: .active, handTicks: [.play])
        XCTAssertEqual(start.togglingHandTick(.addShows, isDoneByFact: false).handTicks, [.play, .addShows],
                       "control: the same toggle with no fact behind it does change the record")
        XCTAssertEqual(start.togglingHandTick(.addShows, isDoneByFact: true), start)
        XCTAssertEqual(start.togglingHandTick(.play, isDoneByFact: true), start, "a fact-done step is never un-ticked either")
    }

    // MARK: - Persistence

    func test_record_persistsAcrossManagerInstances() {
        let record = GetStartedRecord(status: .active, handTicks: [.everywhere, .ultraOwn], sawExample: true, sawEverywhere: true)
        manager().getStarted = record
        XCTAssertEqual(manager().getStarted, record)
    }

    func test_activate_turnsALongTimeUserActive() {
        let settings = manager()
        settings.activateGetStartedIfEligible()
        XCTAssertEqual(settings.getStarted.status, .unknown, "onboarding not done: the card is not decided yet")
        settings.hasCompletedOnboarding = true
        settings.activateGetStartedIfEligible()
        XCTAssertEqual(settings.getStarted.status, .active)
    }

    func test_hidden_survivesProfileSwitch_settingsApply_andReactivation() {
        let settings = manager()
        settings.hasCompletedOnboarding = true
        settings.getStarted = GetStartedRecord(status: .active).hidden()
        XCTAssertEqual(settings.getStarted.status, .hidden)

        settings.activeProfileId = UUID().uuidString
        _ = settings.applyFromProfile(nil, profileName: "x")
        settings.activateGetStartedIfEligible()

        XCTAssertEqual(settings.getStarted.status, .hidden)
        XCTAssertEqual(manager().getStarted.status, .hidden, "and a fresh manager on the same defaults agrees")
    }

    // MARK: - Bad stored values

    func test_unrecognisedStoredStatus_readsAsHidden() {
        XCTAssertEqual(manager().getStarted.status, .unknown, "control: an absent status reads as unknown, not hidden")
        defaults.set("dismissedForever", forKey: "getStartedStatus")
        XCTAssertEqual(manager().getStarted.status, .hidden)
    }

    func test_unknownStoredHandTick_isDropped() {
        defaults.set(["addShows", "notAStep"], forKey: "getStartedHandTicks")
        XCTAssertEqual(manager().getStarted.handTicks, [.addShows])
    }

    // MARK: - Device-local

    func test_getStartedKeys_areDeviceLocal() {
        let settings = manager()
        settings.getStarted = GetStartedRecord(status: .active, handTicks: [.play], sawExample: true, sawEverywhere: true)
        settings.recordListeningCheck(found: false)
        settings.recordPlaybackStarted()
        for key in sixKeys {
            XCTAssertNotNil(defaults.object(forKey: key), "\(key) should have been written, or this test proves nothing")
        }
        let payload = settings.asProfilePayload()
        for key in sixKeys {
            XCTAssertNil(payload[key], "\(key) must not sync")
        }
    }

    // MARK: - Played latch

    func test_hasEverPlayed_isNilUntilChecked_thenTheCheck_andTheLatchWins() {
        let settings = manager()
        XCTAssertNil(settings.hasEverPlayed)
        settings.recordListeningCheck(found: false)
        XCTAssertEqual(settings.hasEverPlayed, false)
        settings.recordPlaybackStarted()
        XCTAssertEqual(settings.hasEverPlayed, true)
        settings.recordListeningCheck(found: false)
        XCTAssertEqual(settings.hasEverPlayed, true, "a later check never clears the latch")
    }

    func test_recordListeningCheck_found_setsTheLatch() {
        let settings = manager()
        settings.recordListeningCheck(found: true)
        XCTAssertEqual(settings.hasEverPlayed, true)
    }

    // MARK: - Sight-seen marks

    func test_markSawExample_andSawEverywhere_setOnlyTheirOwnMark() {
        let settings = manager()
        settings.markGetStartedSawExample()
        XCTAssertTrue(settings.getStarted.sawExample)
        XCTAssertFalse(settings.getStarted.sawEverywhere)
        settings.markGetStartedSawEverywhere()
        XCTAssertTrue(settings.getStarted.sawEverywhere)
        XCTAssertEqual(settings.getStarted.status, .unknown, "a mark never decides the card")
    }

    // MARK: - Firebase fact

    func test_hasSignedInFirebaseUser_readsTheInjectedUID() {
        XCTAssertTrue(SettingsManager(defaults: defaults, firebaseUID: { "uid" }).hasSignedInFirebaseUser)
        XCTAssertFalse(SettingsManager(defaults: defaults).hasSignedInFirebaseUser)
    }
}
