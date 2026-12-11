import SwiftData
import XCTest
@testable import YourPods

/// Per-podcast skip distances: how far skip forward and skip back move for one
/// podcast. `nil` means "use the global" (`SettingsManager.skipForwardSeconds` / `.skipBackwardSeconds`).
///
/// Wire: `skipForwardSec` / `skipBackwardSec`, a JSON integer from 1 to 300. An out-of-range value, `0`, a
/// non-integer or a string reads as absent and is not re-emitted. On `PATCH /settings/profile/podcasts` a `null` deletes the
/// key, so a reset to Global Setting is a null, which membership in `PodcastSettings.syncedWireKeys` buys. Builds
/// before this one could only carry the keys in `serverExtras`, so they join `promotedFromPassthrough` as a third group.
final class PodcastSettingsSkipDistanceTests: XCTestCase {

    private static let keys = ["skipForwardSec", "skipBackwardSec"]

    // MARK: - Wire: read

    /// `60.0` is the same number as `60` (the server and the confirmed-push record JSON-normalise whole
    /// numbers), so it reads as 60; a fraction is not a whole number of seconds and reads as unset, never rounded.
    func test_skipDistance_decodeTable() {
        let rows: [(String, AnyCodableValue?, Int?)] = [
            ("an integer", .int(60), 60),
            ("the lower bound", .int(1), 1),
            ("the upper bound", .int(300), 300),
            ("a whole-valued double", .double(60.0), 60),
            ("EDGE: a fraction is not rounded", .double(60.5), nil),
            ("EDGE: zero", .int(0), nil),
            ("EDGE: one past the upper bound", .int(301), nil),
            ("EDGE: a whole-valued double past the bound", .double(301), nil),
            ("EDGE: negative", .int(-5), nil),
            ("EDGE: a numeric string", .string("60"), nil),
            ("EDGE: a bool", .bool(true), nil),
            ("EDGE: an explicit null", .null, nil),
            ("absent", nil, nil),
        ]
        for (name, value, expected) in rows {
            XCTAssertEqual(PodcastSettings.skipDistance(from: value), expected, name)
        }
    }

    func test_fromServerPayload_readsBothKeysIntoProperties_notServerExtras() {
        let settings = PodcastSettings.fromServerPayload(["skipForwardSec": .int(60), "skipBackwardSec": .int(20)])
        XCTAssertEqual(settings.skipForwardSeconds, 60)
        XCTAssertEqual(settings.skipBackwardSeconds, 20)
        XCTAssertEqual(settings.serverExtras, [:], "a modelled key banked in extras as well would be pushed twice")
    }

    /// An invalid value is absent: not a property, and not carried in `serverExtras` either, so this device never echoes
    /// it back (it is left out of the sparse PATCH).
    func test_fromServerPayload_anInvalidValue_isUnset_andNotBanked() {
        let settings = PodcastSettings.fromServerPayload(["skipForwardSec": .int(0), "skipBackwardSec": .string("x")])
        XCTAssertNil(settings.skipForwardSeconds)
        XCTAssertNil(settings.skipBackwardSeconds)
        XCTAssertEqual(settings.serverExtras, [:])
        XCTAssertEqual(settings.toServerPayload(), [:], "an invalid server value must not be re-emitted")
    }

    // MARK: - Wire: write

    func test_toServerPayload_emitsIntsOnlyWhenSet() {
        var settings = PodcastSettings()
        XCTAssertEqual(settings.toServerPayload(), [:], "unset is absent: the additive merge reads absence as leave-it-alone")
        settings.skipForwardSeconds = 60
        settings.skipBackwardSeconds = 20
        let payload = settings.toServerPayload()
        XCTAssertEqual(payload["skipForwardSec"], .int(60))
        XCTAssertEqual(payload["skipBackwardSec"], .int(20))
    }

    /// An older build could only carry a web-set value in `serverExtras` and echoed it on every push. After upgrading,
    /// that copy is stale by construction: it must never be sent, or it beats a newer value set elsewhere.
    func test_toServerPayload_neverSendsAnOlderBuildsEcho() {
        var settings = PodcastSettings()
        settings.serverExtras = ["skipForwardSec": .int(45), "skipBackwardSec": .int(10), "proxyPlayback": .bool(true)]
        let payload = settings.toServerPayload()
        for key in Self.keys { XCTAssertNil(payload[key], "\(key): an older build's echo was pushed") }
        XCTAssertEqual(payload["proxyPlayback"], .bool(true), "another platform's key must still round-trip")
    }

    func test_bothKeys_areInSyncedWireKeys() {
        for key in Self.keys { XCTAssertTrue(PodcastSettings.syncedWireKeys.contains(key), key) }
    }

    /// Choosing Global Setting must clear server-side: an explicit null.
    func test_forPush_sendsAnExplicitNull_whenAnOverrideIsCleared() {
        for key in Self.keys {
            let payload = PodcastSettingsPushPayload.forPush(
                current: [:], lastPushed: [key: .int(60)], clearable: PodcastSettings.syncedWireKeys)
            XCTAssertEqual(payload, [key: .null], "\(key): clearing by omission leaves the old value on the server")
        }
    }

    /// The server-adoption path in `PodcastManager` clears a key it is about to take from the server.
    func test_clearing_unsetsBoth_andNothingElse() {
        var settings = PodcastSettings()
        settings.skipForwardSeconds = 60
        settings.skipBackwardSeconds = 20
        settings.skipIntroSeconds = 30
        let cleared = PodcastSettingsPushPayload.clearing(Set(Self.keys), in: settings)
        XCTAssertNil(cleared.skipForwardSeconds)
        XCTAssertNil(cleared.skipBackwardSeconds)
        XCTAssertEqual(cleared.skipIntroSeconds, 30)
    }

    // MARK: - Storage

    func test_codableRoundTrip_andABlobWrittenBeforeTheseKeysExisted_decodesBothAsUnset() throws {
        let old = #"{"volumeBoost":true,"skipIntroSeconds":30}"#.data(using: .utf8)!
        let decodedOld = try JSONDecoder().decode(PodcastSettings.self, from: old)
        XCTAssertNil(decodedOld.skipForwardSeconds)
        XCTAssertNil(decodedOld.skipBackwardSeconds)
        XCTAssertEqual(decodedOld.skipIntroSeconds, 30)

        var settings = PodcastSettings()
        settings.skipForwardSeconds = 60
        settings.skipBackwardSeconds = 20
        let decoded = try JSONDecoder().decode(PodcastSettings.self, from: try JSONEncoder().encode(settings))
        XCTAssertEqual(decoded.skipForwardSeconds, 60)
        XCTAssertEqual(decoded.skipBackwardSeconds, 20)
        XCTAssertEqual(decoded, settings)
    }

    func test_hasOverrides_isTrue_whenOnlyOneSkipDistanceIsSet() {
        var forward = PodcastSettings()
        forward.skipForwardSeconds = 60
        XCTAssertTrue(forward.hasOverrides, "skip forward set, and Reset to Defaults would not offer to clear it")
        var backward = PodcastSettings()
        backward.skipBackwardSeconds = 20
        XCTAssertTrue(backward.hasOverrides)
    }

    // MARK: - Pull merge

    /// A show with any other override is merged field by field (`PodcastManager.applyPerPodcastOverridesFromServer`): a
    /// distance the server holds and this device does not must be adopted, and a local one must win.
    func test_merging_adoptsTheServersDistances_whenLocalIsUnset_andKeepsLocalOnes() {
        var local = PodcastSettings()
        local.playbackSpeed = 1.5
        local.skipBackwardSeconds = 10
        let server = PodcastSettings.fromServerPayload(["skipForwardSec": .int(60), "skipBackwardSec": .int(20)])
        let merged = local.merging(serverSettings: server)
        XCTAssertEqual(merged.skipForwardSeconds, 60, "a distance set on the web never reached a show with another override")
        XCTAssertEqual(merged.skipBackwardSeconds, 10, "the local value wins")
        XCTAssertEqual(merged.playbackSpeed, 1.5)
    }

    // MARK: - The sheet's options

    /// "Global Setting" (nil), then the distances with a numbered SF Symbol. A valid distance set elsewhere (the web allows
    /// any whole number of seconds) is shown in order rather than as a blank row, and is kept unless the listener picks
    /// another; an invalid one is not offered.
    func test_skipDistanceOptions_table() {
        let presets: [Int?] = [nil, 5, 10, 15, 30, 45, 60, 75, 90]
        let rows: [(String, Int?, [Int?])] = [
            ("nothing set", nil, presets),
            ("a preset", 60, presets),
            ("a distance set elsewhere, between presets", 20, [nil, 5, 10, 15, 20, 30, 45, 60, 75, 90]),
            ("a distance set elsewhere, past the presets", 120, presets + [120]),
            ("EDGE: below the presets", 1, [nil, 1, 5, 10, 15, 30, 45, 60, 75, 90]),
            ("EDGE: an invalid 0 is not offered", 0, presets),
            ("EDGE: an invalid 301 is not offered", 301, presets),
        ]
        for (name, current, expected) in rows {
            XCTAssertEqual(PodcastSettingsSheet.skipDistanceOptions(current: current), expected, name)
        }
    }

    // MARK: - Promotion

    /// Append a group, never edit or reorder one: `PodcastManager` records how many groups it applied per profile.
    func test_promotedFromPassthrough_appendsTheSkipGroupLast_andLeavesEarlierGroupsAlone() {
        let expected: [Set<String>] = [
            ["voiceBoost", "normalizeLoudness"],               // 26.9.0
            ["ultraTranscriptSource", "ultraChaptersSource"],  // 26.10.1
            ["skipForwardSec", "skipBackwardSec"],             // after 26.11.0
        ]
        XCTAssertEqual(PodcastSettings.promotedFromPassthrough, expected)
    }
}

// MARK: - Per-podcast upgrade: the confirmed-push record an older build left

/// The upgrade half, in the shape of `PodcastSettingsUltraPromotionCleanupTests`. A build that did not model the skip
/// distances carried a web-set value in `serverExtras`, echoed it on every push and recorded it in the confirmed-push record
/// (`proPodcastSettingsBase_<profile>`). After upgrading, that record reads "pushed last time, unset now", and a push would
/// send a null that DELETES the web's value. The cleanup forgets the echo once, as the third promotion group.
@MainActor
final class PodcastSettingsSkipDistancePromotionCleanupTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private let profileName = "skipDistanceUpgrade"
    private var recordKey: String { "proPodcastSettingsBase_\(profileName)" }
    private var promotionsKey: String { "proPodcastSettingsBasePromotions_\(profileName)" }

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.removeObject(forKey: recordKey)
        UserDefaults.standard.removeObject(forKey: promotionsKey)
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        manager = PodcastManager(modelContext: context)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: recordKey)
        UserDefaults.standard.removeObject(forKey: promotionsKey)
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    /// Scenario: a device on 26.11.0 (both earlier groups applied) upgrades. Its record holds a genuine Ultra clear and the
    /// skip distance an older build echoed. Only the skip group is forgotten: the Ultra reset still clears, and the echo never
    /// goes out, not as the stale value and not as a null.
    func test_Scenario_upgradeFrom2611_forgetsTheSkipEchoes_butKeepsEarlierGroupsGenuineEntries() throws {
        UserDefaults.standard.set(2, forKey: promotionsKey)
        let podcast = Podcast(url: "https://example.com/feed", title: "Test Pod")
        context.insert(podcast)
        manager.subscriptions.append(podcast)
        podcast.effectiveSettings.skipIntroSeconds = 30
        podcast.effectiveSettings.serverExtras["skipForwardSec"] = .int(45)       // the echo
        UserDefaults.standard.set(try JSONEncoder().encode([podcast.url: ["skipIntroSec", "ultraChaptersSource",
                                                                           "skipForwardSec", "skipBackwardSec"]]),
                                  forKey: recordKey)

        let payload = manager.collectDirtyPodcastSettings(profileName: profileName).first?.payload

        XCTAssertEqual(payload?["skipIntroSec"], .int(30), "precondition: the podcast is still pushed")
        XCTAssertEqual(payload?["ultraChaptersSource"], .null, "26.10.1 modelled it, so this entry is genuine and must still clear")
        XCTAssertNil(payload?["skipForwardSec"], "an older build's echo, or a null deleting the web's value, went out")
        XCTAssertNil(payload?["skipBackwardSec"])
        XCTAssertEqual(UserDefaults.standard.integer(forKey: promotionsKey), 3, "the skip group is now applied")
    }

    /// Scenario: this device set 45 and the server confirmed it; the web then changed it to 60. The key is clean here, so the
    /// pull takes the server's 60, and the next push must not send a null that deletes it.
    func test_Scenario_aWebChangeToAConfirmedDistance_isAdopted_andNeverNulled() {
        UserDefaults.standard.set(PodcastSettings.promotedFromPassthrough.count, forKey: promotionsKey)
        let podcast = Podcast(url: "https://example.com/feed", title: "Test Pod")
        context.insert(podcast)
        manager.subscriptions.append(podcast)
        podcast.effectiveSettings.playbackSpeed = 1.5
        podcast.effectiveSettings.skipForwardSeconds = 45
        manager.commitPodcastSettingsPush(manager.collectDirtyPodcastSettings(profileName: profileName), profileName: profileName)

        manager.applyPerPodcastOverridesFromServer(
            [ProPodcastSetting(podcastUrl: podcast.url, payload: ["playbackSpeed": .double(1.5), "skipForwardSec": .int(60)],
                               settings: nil, updatedAt: nil)],
            profileName: profileName)

        XCTAssertEqual(podcast.effectiveSettings.skipForwardSeconds, 60, "the web's change was not adopted")
        let payload = manager.collectDirtyPodcastSettings(profileName: profileName).first?.payload
        XCTAssertNotEqual(payload?["skipForwardSec"], .null, "the next push deletes the web's value from the server")
    }
}
