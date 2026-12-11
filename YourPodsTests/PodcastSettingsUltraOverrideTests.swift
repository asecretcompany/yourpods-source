import SwiftData
import XCTest
@testable import YourPods

/// The two per-podcast YourPods Ultra source overrides: which transcript
/// and which chapters open first for one podcast. `nil` means "use the global setting"
/// (`SettingsManager.ultraTranscriptSourceRaw`); the wire value is a string.
///
/// Wire contract: on `PATCH /settings/profile/podcasts` an omitted
/// key means "leave it alone" and an explicit `null` deletes the key, so a reset to Global Setting is a
/// `null`, which is what membership in `PodcastSettings.syncedWireKeys` buys. An unknown value is stored
/// and re-emitted unchanged; only the user's pick replaces it. Builds before 26.10.1 could only carry the
/// keys in `serverExtras`, so they join `PodcastSettings.promotedFromPassthrough` as a second group.
///
/// How a resolver reads a stored word is `UltraSourceResolverTests`'; here the override only stores and re-emits it, and one
/// characterization row (`mine`, which the per-podcast transcript picker now writes) pins that it survives the wire.
final class PodcastSettingsUltraOverrideTests: XCTestCase {

    private static let keys = ["ultraTranscriptSource", "ultraChaptersSource"]

    // MARK: - Storage

    /// Every installed device has per-podcast blobs written before these keys existed. They must decode,
    /// with both keys unset and nothing already there disturbed.
    func test_aBlobWrittenBeforeTheseKeysExisted_decodesBothAsUnset() throws {
        let old = #"{"volumeBoost":true,"trimSilence":false,"skipIntroSeconds":30}"#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(PodcastSettings.self, from: old)
        XCTAssertNil(decoded.ultraTranscriptSource)
        XCTAssertNil(decoded.ultraChaptersSource)
        XCTAssertEqual(decoded.volumeBoost, true)
        XCTAssertEqual(decoded.skipIntroSeconds, 30)
    }

    func test_roundTripsThroughCodable_includingAnUnknownValue() throws {
        var settings = PodcastSettings()
        settings.ultraTranscriptSource = "publisher"
        settings.ultraChaptersSource = "someFutureValue"
        let decoded = try JSONDecoder().decode(PodcastSettings.self, from: try JSONEncoder().encode(settings))
        XCTAssertEqual(decoded.ultraTranscriptSource, "publisher")
        XCTAssertEqual(decoded.ultraChaptersSource, "someFutureValue", "an unknown value is kept raw")
        XCTAssertEqual(decoded, settings)
    }

    func test_hasOverrides_isTrue_whenOnlyOneUltraKeyIsSet() {
        XCTAssertFalse(PodcastSettings().hasOverrides)
        for key in Self.keys {
            XCTAssertTrue(Self.makeSettings(key, "ultra").hasOverrides, "\(key) set, and the sheet would report no overrides")
        }
    }

    /// A build that did not model these keys stored a server value in `serverExtras` and echoed it on every
    /// push. After upgrading that copy is stale by construction, so it must not survive decoding, while
    /// genuinely unknown keys still do.
    func test_decodingABlobCarryingAnOlderBuildsEcho_dropsTheEcho_andKeepsOtherExtras() throws {
        let blob = #"{"skipIntroSeconds":30,"serverExtras":{"ultraTranscriptSource":"publisher","ultraChaptersSource":"ultra","proxyPlayback":true}}"#
        let decoded = try JSONDecoder().decode(PodcastSettings.self, from: Data(blob.utf8))
        for key in Self.keys { XCTAssertNil(decoded.serverExtras[key], "\(key): an older build's echo survived decoding") }
        XCTAssertEqual(decoded.serverExtras["proxyPlayback"], .bool(true), "another platform's key must still round-trip")
        XCTAssertNil(decoded.ultraTranscriptSource, "an echo is not this device's choice: the property stays unset")
        XCTAssertNil(decoded.ultraChaptersSource)
    }

    // MARK: - Merge

    func test_merging_adoptsTheServerValue_whenLocalIsUnset() {
        var server = PodcastSettings()
        server.ultraTranscriptSource = "publisher"
        server.ultraChaptersSource = "ultra"
        let merged = PodcastSettings().merging(serverSettings: server)
        XCTAssertEqual(merged.ultraTranscriptSource, "publisher", "cross-device adoption")
        XCTAssertEqual(merged.ultraChaptersSource, "ultra")
    }

    /// A pin: passes before and after the change (a local non-nil value always won the merge).
    func test_merging_keepsTheLocalValue_whenBothAreSet() {
        var local = PodcastSettings(); local.ultraTranscriptSource = "ultra"; local.ultraChaptersSource = "publisher"
        var server = PodcastSettings(); server.ultraTranscriptSource = "publisher"; server.ultraChaptersSource = "ultra"
        let merged = local.merging(serverSettings: server)
        XCTAssertEqual(merged.ultraTranscriptSource, "ultra", "local non-nil was just pushed and wins")
        XCTAssertEqual(merged.ultraChaptersSource, "publisher")
    }

    // MARK: - Wire: read

    func test_fromServerPayload_readsBothKeysIntoProperties_notServerExtras() {
        let settings = PodcastSettings.fromServerPayload(["ultraTranscriptSource": .string("publisher"),
                                                          "ultraChaptersSource": .string("ultra")])
        XCTAssertEqual(settings.ultraTranscriptSource, "publisher")
        XCTAssertEqual(settings.ultraChaptersSource, "ultra")
        for key in Self.keys {
            XCTAssertNil(settings.serverExtras[key], "\(key) rides serverExtras as well as its property: the copies will diverge")
        }
    }

    /// An unknown value is stored as received and re-emitted unchanged. It is never coerced, so a later
    /// build's third value survives a round trip through this one.
    func test_fromServerPayload_storesAnUnknownValueRaw_andReEmitsItUnchanged() {
        for raw in ["both", "someFutureValue"] {
            for key in Self.keys {
                let settings = PodcastSettings.fromServerPayload([key: .string(raw)])
                XCTAssertEqual(Self.value(of: key, in: settings), raw, "\(key) <- \(raw)")
                XCTAssertEqual(settings.toServerPayload()[key], .string(raw), "\(key) <- \(raw): re-emitted unchanged")
            }
        }
    }

    /// Characterization (passes against the code as it stands, so it is not the task's RED): `mine` round-trips through the wire
    /// like any other word, for both keys, and never lands in `serverExtras`. The picker writes it for the transcript (iOS becomes a
    /// writer of these keys); a chapters `mine` can only come from another platform and is kept raw all the same.
    func test_mine_roundTripsThroughFromAndToServerPayload() {
        for key in Self.keys {
            let settings = PodcastSettings.fromServerPayload([key: .string("mine")])
            XCTAssertEqual(Self.value(of: key, in: settings), "mine", "\(key) <- mine")
            XCTAssertEqual(settings.toServerPayload()[key], .string("mine"), "\(key) <- mine: re-emitted unchanged")
            XCTAssertNil(settings.serverExtras[key], "\(key) <- mine: not banked in serverExtras as well")
            XCTAssertEqual(PodcastSettingsPushPayload.ownPayload(of: settings)[key], .string("mine"), "\(key) <- mine: and it is a value this device pushes")
        }
        XCTAssertEqual(UltraSourceResolver.value("mine", kind: .transcript), .mine)
    }

    /// Absent is not a value: an absent, null or
    /// non-string entry reads as unset and is not banked in `serverExtras` either.
    func test_fromServerPayload_readsAnAbsentOrNonStringValueAsUnset() {
        let cases: [(name: String, value: AnyCodableValue?)] = [
            ("absent", nil), ("null", .null), ("bool", .bool(true)), ("int", .int(1)),
        ]
        for key in Self.keys {
            for item in cases {
                var payload: [String: AnyCodableValue] = ["skipIntroSec": .int(15)]
                payload[key] = item.value
                let settings = PodcastSettings.fromServerPayload(payload)
                XCTAssertNil(Self.value(of: key, in: settings), "\(key) (\(item.name)) must read as unset")
                XCTAssertNil(settings.serverExtras[key], "\(key) (\(item.name)) must not be banked in serverExtras")
            }
        }
    }

    // MARK: - Wire: write

    func test_toServerPayload_emitsAStringOnlyWhenTheKeyIsSet() {
        let empty = PodcastSettings().toServerPayload()
        for key in Self.keys {
            XCTAssertNil(empty[key], "\(key): an unset key is omitted, never sent as a default")
            XCTAssertEqual(Self.makeSettings(key, "publisher").toServerPayload()[key], .string("publisher"))
        }
    }

    /// Wherever the echo lives, it never reaches the wire as if it were a choice.
    func test_toServerPayload_neverSendsAnOlderBuildsEcho() {
        var settings = PodcastSettings()
        settings.skipIntroSeconds = 30
        settings.serverExtras["ultraTranscriptSource"] = .string("publisher")
        settings.serverExtras["ultraChaptersSource"] = .string("ultra")
        settings.serverExtras["proxyPlayback"] = .bool(true)
        let payload = settings.toServerPayload()
        for key in Self.keys { XCTAssertNil(payload[key], "\(key): an older build's echo went out as if this device had chosen it") }
        XCTAssertEqual(payload["proxyPlayback"], .bool(true))
    }

    /// A device that carried either key in `serverExtras` before this build modelled it must not let that
    /// stale copy beat the user's new choice.
    func test_toServerPayload_theProperty_beatsAStaleServerExtrasEntry() {
        var settings = PodcastSettings()
        settings.ultraTranscriptSource = "publisher"
        settings.ultraChaptersSource = "ultra"
        settings.serverExtras["ultraTranscriptSource"] = .string("stale")
        settings.serverExtras["ultraChaptersSource"] = .string("stale")
        let payload = settings.toServerPayload()
        XCTAssertEqual(payload["ultraTranscriptSource"], .string("publisher"))
        XCTAssertEqual(payload["ultraChaptersSource"], .string("ultra"))
    }

    /// Membership is what makes a reset clearable (`PodcastSettingsPushPayload` only nulls `clearable`
    /// keys), and what keeps the trailing loop in `fromServerPayload` from banking them in extras too.
    func test_bothKeys_areInSyncedWireKeys() {
        for key in Self.keys { XCTAssertTrue(PodcastSettings.syncedWireKeys.contains(key), key) }
    }

    /// Choosing Global Setting must actually clear server-side: an explicit null, which on this endpoint
    /// deletes the key.
    func test_forPush_sendsAnExplicitNull_whenAnOverrideIsCleared() {
        for key in Self.keys {
            let payload = PodcastSettingsPushPayload.forPush(
                current: [:], lastPushed: [key: .string("publisher")], clearable: PodcastSettings.syncedWireKeys)
            XCTAssertEqual(payload, [key: .null], "\(key): clearing by omission leaves the old value on the server")
        }
    }

    // MARK: - Promotion

    /// Append a group, never edit or reorder one: `PodcastManager` records how many groups it applied. The Ultra group is the
    /// second; later groups (the skip distances, `PodcastSettingsSkipDistanceTests`) come after it.
    func test_promotedFromPassthrough_carriesTheUltraGroupSecond_andLeavesTheFirstGroupAlone() {
        let expected: [Set<String>] = [
            ["voiceBoost", "normalizeLoudness"],               // 26.9.0
            ["ultraTranscriptSource", "ultraChaptersSource"],  // 26.10.1
        ]
        XCTAssertEqual(Array(PodcastSettings.promotedFromPassthrough.prefix(2)), expected)
        XCTAssertTrue(PodcastSettings.passthroughEchoKeys.isSuperset(of:
                       ["voiceBoost", "normalizeLoudness", "ultraTranscriptSource", "ultraChaptersSource"]))
    }

    // MARK: - Helpers

    private static func makeSettings(_ key: String, _ value: String?) -> PodcastSettings {
        var settings = PodcastSettings()
        if key == "ultraTranscriptSource" { settings.ultraTranscriptSource = value } else { settings.ultraChaptersSource = value }
        return settings
    }

    private static func value(of key: String, in settings: PodcastSettings) -> String? {
        key == "ultraTranscriptSource" ? settings.ultraTranscriptSource : settings.ultraChaptersSource
    }
}

// MARK: - Per-podcast upgrade: the confirmed-push record an older build left

/// The upgrade half, in the shape of `VoiceBoostNormalizePerPodcastUpgradeTests`: a key this device never
/// set is never pushed (as a value or as a clear) and the server's value is adopted.
///
/// A build that did not model the two keys carried another device's value in `serverExtras`, echoed it on
/// every push, and recorded it in the confirmed-push record (`proPodcastSettingsBase_<profile>`) like any
/// key it sent. After upgrading, that record reads "pushed last time, unset now" and
/// `PodcastSettingsPushPayload` would send a null that DELETES the other device's choice. The cleanup
/// forgets the echo once per promotion group, tracked by `proPodcastSettingsBasePromotions_<profile>`.
@MainActor
final class PodcastSettingsUltraPromotionCleanupTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private let profileName = "ultraOverrideUpgrade"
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

    /// What an older build recorded after pushing a payload that echoed these keys out of `serverExtras`.
    private func recordAsAnOlderBuild(_ keys: [String], for url: String) throws {
        UserDefaults.standard.set(try JSONEncoder().encode([url: keys]), forKey: recordKey)
    }

    @discardableResult
    private func makeSubscribedPodcast(url: String = "https://example.com/feed") -> Podcast {
        let podcast = Podcast(url: url, title: "Test Pod")
        context.insert(podcast)
        manager.subscriptions.append(podcast)
        return podcast
    }

    private func onlyPayload() -> [String: AnyCodableValue]? {
        manager.collectDirtyPodcastSettings(profileName: profileName).first?.payload
    }

    /// Scenario: a device that already ran 26.9.0's cleanup (counter 1) upgrades to 26.10.1. Its record
    /// holds a genuine `voiceBoost` entry (the user reset it on 26.9.0) and the two Ultra keys an older
    /// build echoed. Only the second group is forgotten: the genuine reset still clears, the echoes never
    /// go out (not as the stale value, not as a null that would delete another device's choice).
    func test_Scenario_upgradeFrom269_forgetsTheUltraEchoes_butKeepsTheFirstGroupsGenuineEntries() throws {
        UserDefaults.standard.set(1, forKey: promotionsKey)
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        podcast.effectiveSettings.serverExtras["ultraTranscriptSource"] = .string("publisher")   // the echo
        try recordAsAnOlderBuild(["skipIntroSec", "voiceBoost", "ultraTranscriptSource", "ultraChaptersSource"], for: podcast.url)

        let payload = onlyPayload()

        XCTAssertEqual(payload?["skipIntroSec"], .int(30), "precondition: the podcast is still pushed")
        XCTAssertEqual(payload?["voiceBoost"], .null, "26.9.0 modelled voiceBoost, so this record entry is genuine and the reset must still clear")
        XCTAssertNil(payload?["ultraTranscriptSource"], "an older build's echo went out as if this device had chosen it")
        XCTAssertNil(payload?["ultraChaptersSource"], "a null here deletes another device's choice from the server")
        XCTAssertEqual(UserDefaults.standard.integer(forKey: promotionsKey), PodcastSettings.promotedFromPassthrough.count, "every group is now applied")
    }

    /// Scenario: a device coming straight from 26.8 (no counter) has both groups to apply at once.
    func test_Scenario_upgradeFrom268_forgetsBothGroups() throws {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        try recordAsAnOlderBuild(["skipIntroSec", "voiceBoost", "normalizeLoudness", "ultraTranscriptSource", "ultraChaptersSource"],
                                 for: podcast.url)

        let payload = onlyPayload()

        XCTAssertEqual(payload?["skipIntroSec"], .int(30), "precondition: the podcast is still pushed")
        for key in ["voiceBoost", "normalizeLoudness", "ultraTranscriptSource", "ultraChaptersSource"] {
            XCTAssertNil(payload?[key], "\(key): an older build's record became a push or a clear")
        }
        XCTAssertEqual(UserDefaults.standard.integer(forKey: promotionsKey), PodcastSettings.promotedFromPassthrough.count)
    }

    /// The record is forgotten once, at upgrade, not forever. A choice made on this build and then reset to
    /// Global Setting still reaches the server as a clear. (A pin: passes before and after the change.)
    func test_aClearMadeOnThisBuild_stillSendsANull_andTheRecordIsNotForgottenAgain() throws {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        try recordAsAnOlderBuild(["skipIntroSec", "ultraChaptersSource"], for: podcast.url)
        _ = onlyPayload()                                              // first sync after upgrading: the cleanup runs once

        podcast.effectiveSettings.ultraChaptersSource = "publisher"
        manager.commitPodcastSettingsPush(manager.collectDirtyPodcastSettings(profileName: profileName),
                                          profileName: profileName)
        podcast.effectiveSettings.ultraChaptersSource = nil            // back to Global Setting

        XCTAssertEqual(onlyPayload()?["ultraChaptersSource"], .null,
                       "a reset this device's user made must still clear the server")
    }

    /// The server's values are adopted on pull: wholesale for a podcast with no local overrides, field by
    /// field for one that has some.
    func test_theServersUltraValues_areAdoptedOnPull() {
        let adopted = makeSubscribedPodcast(url: "https://example.com/adopted")
        manager.applyPerPodcastOverridesFromServer([
            ProPodcastSetting(podcastUrl: adopted.url,
                              payload: ["ultraTranscriptSource": .string("publisher")],
                              settings: nil, updatedAt: nil)
        ])
        XCTAssertEqual(adopted.effectiveSettings.ultraTranscriptSource, "publisher")
        XCTAssertNil(adopted.effectiveSettings.ultraChaptersSource, "a key the server does not hold stays unset")

        let merged = makeSubscribedPodcast(url: "https://example.com/merged")
        merged.effectiveSettings.skipIntroSeconds = 30                 // has overrides: the field-level merge
        manager.applyPerPodcastOverridesFromServer([
            ProPodcastSetting(podcastUrl: merged.url,
                              payload: ["skipIntroSec": .int(30), "ultraChaptersSource": .string("publisher")],
                              settings: nil, updatedAt: nil)
        ])
        XCTAssertEqual(merged.effectiveSettings.ultraChaptersSource, "publisher")
        XCTAssertEqual(merged.effectiveSettings.skipIntroSeconds, 30, "and nothing already there is disturbed")
    }
}
