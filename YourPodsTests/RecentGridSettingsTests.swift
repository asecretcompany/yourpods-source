import XCTest
@testable import YourPods

/// The two Recently Updated tuning settings. Scoped *shared*, not iOS-only:
/// web mirrors both, so they are remotely writable and must round-trip through
/// the profile payload like any other synced scalar.
final class RecentGridSettingsTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "RecentGridSettingsTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    // MARK: - Defaults reproduce today's Home

    func test_recentRows_defaultsToTwo() {
        XCTAssertEqual(SettingsManager(defaults: defaults).recentRows, 2)
    }

    func test_recentArtworkSize_defaultsToDefault() {
        XCTAssertEqual(SettingsManager(defaults: defaults).recentArtworkSize, .default)
    }

    // MARK: - Persistence

    func test_recentRows_persists() {
        SettingsManager(defaults: defaults).recentRows = 4
        XCTAssertEqual(SettingsManager(defaults: defaults).recentRows, 4)
    }

    func test_recentArtworkSize_persists() {
        SettingsManager(defaults: defaults).recentArtworkSize = .small
        XCTAssertEqual(SettingsManager(defaults: defaults).recentArtworkSize, .small)
    }

    // MARK: - EDGE: out-of-range and unparseable input

    /// The setter clamps what it stores.
    func test_recentRows_clampsOnWrite() {
        let s = SettingsManager(defaults: defaults)
        s.recentRows = 99
        XCTAssertEqual(defaults.integer(forKey: "recentRows"), 4)
        s.recentRows = 0
        XCTAssertEqual(defaults.integer(forKey: "recentRows"), 1)
    }

    /// EDGE: and the getter clamps independently, for a value stored in defaults
    /// some other way than through the setter. Writing straight to `defaults`
    /// here is the point — going through `recentRows =` would clamp before the
    /// getter ever saw it, and the test would pass with the getter's own clamp
    /// deleted.
    func test_recentRows_clampsOnRead_whenTheStoredValueBypassedTheSetter() {
        defaults.set(99, forKey: "recentRows")
        XCTAssertEqual(SettingsManager(defaults: defaults).recentRows, 4)
        defaults.set(0, forKey: "recentRows")
        XCTAssertEqual(SettingsManager(defaults: defaults).recentRows, 1)
        defaults.set(-7, forKey: "recentRows")
        XCTAssertEqual(SettingsManager(defaults: defaults).recentRows, 1)
    }

    /// An artwork size this build does not know reads back as `.default` — and
    /// the stored string is left ALONE. A getter that normalized it would
    /// downgrade a newer client's choice on every device the user owns, which
    /// is the whole reason the fallback is read-only.
    func test_recentArtworkSize_fallsBackToDefault_withoutRewritingTheStoredValue() {
        defaults.set("gigantic", forKey: "recentArtworkSize")
        XCTAssertEqual(SettingsManager(defaults: defaults).recentArtworkSize, .default)
        XCTAssertEqual(defaults.string(forKey: "recentArtworkSize"), "gigantic",
                       "reading must not normalize the stored value — a newer client's size has to survive this build")
    }

    // MARK: - Sync payload

    func test_asProfilePayload_carriesBothKeys() {
        let s = SettingsManager(defaults: defaults)
        s.recentRows = 3
        s.recentArtworkSize = .small
        let payload = s.asProfilePayload()
        XCTAssertEqual(payload["recentRows"], .int(3))
        XCTAssertEqual(payload["recentArtworkSize"], .string("small"))
    }

    /// Scenario: a value set on web arrives here and applies.
    func test_serverValues_applyLocally() {
        let s = SettingsManager(defaults: defaults)
        _ = s.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: "default",
                               payload: ["recentRows": .int(4), "recentArtworkSize": .string("small")],
                               updatedAt: nil),
            profileName: "default")
        XCTAssertEqual(s.recentRows, 4)
        XCTAssertEqual(s.recentArtworkSize, .small)
    }

    /// EDGE: the server may serialize an int as a double. `asInt` already
    /// tolerates that for every other numeric key; pin it for this one too.
    func test_serverValues_tolerateDoubleEncodedRowCount() {
        let s = SettingsManager(defaults: defaults)
        _ = s.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: "default", payload: ["recentRows": .double(3.0)], updatedAt: nil),
            profileName: "default")
        XCTAssertEqual(s.recentRows, 3)
    }

    // Concurrency-safety: `onChange` sets it at most once; read after the apply returns.
    private final class Flag: @unchecked Sendable { var fired = false }

    /// STATE-15: an out-of-range remote value is adopted once, clamped. Every later sync sees the same remote value and must not
    /// run it through the setter again (a defaults write and a re-render per sync, and nothing to push).
    func test_anOutOfRangeRemoteRecentRows_isNotReappliedOnEverySync() {
        let s = SettingsManager(defaults: defaults)
        let remote = ProProfileSettings(profileName: "default", payload: ["recentRows": .int(99)], updatedAt: nil)
        _ = s.applyFromProfileConfirmingPush(remote, profileName: "default")     // fresh adopt: clamped to 4, base 4
        XCTAssertEqual(s.recentRows, 4, "precondition")
        let flag = Flag()
        withObservationTracking { _ = s.recentRows } onChange: { flag.fired = true }
        let push = s.applyFromProfileConfirmingPush(remote, profileName: "default")
        XCTAssertFalse(flag.fired, "the same remote value re-applied recentRows")
        XCTAssertNil(push["recentRows"])
        XCTAssertEqual(s.recentRows, 4)
    }
}
