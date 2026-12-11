import XCTest
import SwiftData
@testable import YourPods

// MARK: - Per-podcast settings PATCH: only what this device changed

/// The server merges each key with `||`, keeps one
/// `updated_at` per row, and has no stale-write guard, so a PATCH key overwrites whatever the web player wrote since.
/// "PATCH only the keys this device changed (sparse)."
///
/// The per-podcast push used to re-send every key it held before pulling, `serverExtras` included (other platforms'
/// `ultra*` keys among them): a value the web changed since this device's last pull was overwritten by the stale copy,
/// and the pull then read the stale copy back. A key is sent now only when its VALUE differs from what this device last
/// had the server accept; a cleared key still says `null`, which on this endpoint deletes it; and a key this build only
/// carries is never sent at all.
///
/// The server publishes no `*-request.json` fixture for `PATCH /settings/profile/podcasts`, and the body shape is unchanged: `items: [{podcastUrl, payload}]` with fewer keys in `payload`.
@MainActor
final class PodcastSettingsSparsePushTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private let profileName = "sparsepro"
    private var recordKey: String { "proPodcastSettingsBase_\(profileName)" }

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.removeObject(forKey: recordKey)
        UserDefaults.standard.removeObject(forKey: "proPodcastSettingsBasePromotions_\(profileName)")
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        manager = PodcastManager(modelContext: context)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: recordKey)
        UserDefaults.standard.removeObject(forKey: "proPodcastSettingsBasePromotions_\(profileName)")
        manager = nil; context = nil; container = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    @discardableResult
    private func makeSubscribedPodcast(url: String = "https://example.com/feed") -> Podcast {
        let podcast = Podcast(url: url, title: "Test Pod")
        context.insert(podcast)
        manager.subscriptions.append(podcast)
        return podcast
    }

    private func collect() -> [(podcastUrl: String, payload: [String: AnyCodableValue])] {
        manager.collectDirtyPodcastSettings(profileName: profileName)
    }

    /// One cycle that succeeds: collect, then commit what was sent.
    @discardableResult
    private func pushAndConfirm() -> [String: AnyCodableValue]? {
        let batch = collect()
        manager.commitPodcastSettingsPush(batch, profileName: profileName)
        return batch.first?.payload
    }

    // MARK: - Only what changed

    func test_afterAConfirmedPush_aSecondCycleSendsNothing() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        podcast.effectiveSettings.privacyMode = true

        let first = pushAndConfirm()
        XCTAssertEqual(first?["skipIntroSec"], .int(30), "precondition: the overrides go out once")
        XCTAssertEqual(first?["privacyMode"], .bool(true))

        XCTAssertTrue(collect().isEmpty,
                      "an unchanged override is not re-sent: a re-send overwrites whatever the web wrote to it since")
    }

    func test_onlyTheChangedKeyIsSent() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        podcast.effectiveSettings.privacyMode = true
        pushAndConfirm()

        podcast.effectiveSettings.skipIntroSeconds = 45

        let payload = collect().first?.payload
        XCTAssertEqual(payload, ["skipIntroSec": .int(45)],
                       "the changed key only; privacyMode, unchanged since the last confirmed push, stays out")
    }

    /// The record holds values, not just names: the same key with a new value is a change.
    func test_aKeyPushedBefore_isSentAgain_whenItsValueChanged() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.playbackSpeed = 1.25
        pushAndConfirm()

        podcast.effectiveSettings.playbackSpeed = 1.5

        XCTAssertEqual(collect().first?.payload["playbackSpeed"], .double(1.5))
    }

    /// An unconfirmed push is not a base: the PATCH failed (or never happened), so everything is still dirty.
    func test_aPushThatWasNeverConfirmed_isDirtyAgain() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        _ = collect()                    // collected, the request failed: nothing committed

        XCTAssertEqual(collect().first?.payload["skipIntroSec"], .int(30))
    }

    /// The web changed the value after this device's last push. Nothing this device did changed it, so the next cycle
    /// says nothing about it, and the server keeps the web's value.
    func test_Scenario_aWebEdit_isNotOverwrittenByTheNextCycle() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        pushAndConfirm()
        // (the web player now PATCHes skipIntroSec: 45 — the server holds 45, this device still holds 30)

        for cycle in 1...3 {
            XCTAssertTrue(collect().isEmpty, "cycle \(cycle): this device has not changed skipIntroSec")
        }
    }

    // MARK: - Numbers compare as numbers

    /// The server JSON-normalises whole numbers, and the record round-trips through JSON: `2` and `2.0` are the same
    /// value and must never read as a change.
    func test_wholeNumbers_compareAsValues_acrossThePersistedRecord() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.playbackSpeed = 2.0      // goes out as 2.0, comes back from JSON as .int(2)
        podcast.effectiveSettings.skipIntroSeconds = 30
        pushAndConfirm()

        XCTAssertTrue(collect().isEmpty, "2.0 and 2 are one value: no phantom change every cycle")
    }

    func test_valuesEqual_table() {
        let cases: [(AnyCodableValue?, AnyCodableValue?, Bool)] = [
            (.int(2), .double(2.0), true), (.double(2.0), .int(2), true), (.double(1.25), .double(1.25), true),
            (.int(2), .double(2.5), false), (.bool(true), .bool(false), false), (.bool(true), .int(1), false),
            (.string("a"), .string("a"), true), (.string("a"), .string("b"), false),
            (nil, nil, true), (nil, .null, false), (.null, .int(0), false),
        ]
        for (a, b, expected) in cases {
            XCTAssertEqual(PodcastSettingsPushPayload.valuesEqual(a, b), expected, "\(String(describing: a)) vs \(String(describing: b))")
        }
    }

    // MARK: - Clears are still said out loud

    func test_aClearedKey_stillSendsAnExplicitNull_andOnlyThat() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.privacyMode = true
        podcast.effectiveSettings.skipIntroSeconds = 30
        pushAndConfirm()

        podcast.effectiveSettings.privacyMode = nil

        XCTAssertEqual(collect().first?.payload, ["privacyMode": .null])
    }

    /// A store recovery rebuilds the library with no overrides. With the base removed (the recovery now
    /// removes it), a rebuilt show that has no settings has nothing to say: no `null` per key, so the server keeps what the
    /// web holds. This pins the push half of that; the recovery half is `CorruptionRecoveryTests`.
    func test_aRebuiltShowWithNoSettingsAndNoBase_yieldsNoPayload() {
        makeSubscribedPodcast()

        XCTAssertTrue(collect().isEmpty, "no settings and no base: nothing to push, and above all no nulls")
        XCTAssertNil(UserDefaults.standard.object(forKey: recordKey), "collecting must not invent a base")
    }

    /// The contrast that makes the row above matter: the same rebuilt show, with the old base left behind, says `null` for
    /// every key the base recorded. That is the deletion the recovery now prevents by removing the base.
    func test_aRebuiltShowWithNoSettings_andASurvivingBase_nullsEveryRecordedKey() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        podcast.effectiveSettings.privacyMode = true
        pushAndConfirm()
        podcast.effectiveSettings = PodcastSettings()      // the rebuilt show: the base survived, the overrides did not

        XCTAssertEqual(collect().first?.payload, ["skipIntroSec": .null, "privacyMode": .null])
    }

    // MARK: - serverExtras are never echoed

    /// The failure scenario: the web sets `futureTranscriptSource`, this device banks it in `serverExtras` on a pull, the
    /// web changes it again, and the old push sent the banked copy back.
    func test_serverExtras_areNeverSent_notEvenOnTheFirstPush() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        podcast.effectiveSettings.serverExtras["futureTranscriptSource"] = .string("publisher")
        podcast.effectiveSettings.serverExtras["futureChaptersSource"] = .string("ultra")
        podcast.effectiveSettings.serverExtras["futureThing"] = .string("web-only")

        let payload = pushAndConfirm()

        XCTAssertEqual(payload, ["skipIntroSec": .int(30)],
                       "a key this build only carries belongs to the platform that wrote it")
    }

    func test_aPodcastWithOnlyExtras_isNotInTheBatch() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.serverExtras["futureTranscriptSource"] = .string("publisher")

        XCTAssertTrue(collect().isEmpty, "the server rejects an item with no payload, and there is nothing to say")
    }

    func test_serverExtras_areNeverNulled_byAReset() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        podcast.effectiveSettings.serverExtras["futureTranscriptSource"] = .string("publisher")
        pushAndConfirm()

        podcast.effectiveSettings = PodcastSettings()    // Reset to Defaults wipes the local copy of extras too

        XCTAssertEqual(collect().first?.payload, ["skipIntroSec": .null])
    }

    /// A key this build models can also be carried in extras with a value it does not recognise (`episodeSort`, a
    /// future order). Carried is not chosen: it is not sent.
    func test_aModelledKeyCarriedInExtras_isNotSent_untilTheUserChoosesIt() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        podcast.effectiveSettings.serverExtras["episodeSort"] = .string("byDuration")
        XCTAssertEqual(pushAndConfirm(), ["skipIntroSec": .int(30)])

        podcast.effectiveSettings.episodeSortOrder = .oldestFirst
        XCTAssertEqual(collect().first?.payload["episodeSort"], .string(EpisodeSortOrder.oldestFirst.rawValue),
                       "a locally chosen order is this device's change and goes out")
    }

    // MARK: - What a pull teaches the record

    /// A value adopted from the server on a pull is something the server holds: this device did not change it, so the
    /// next push must not echo it back (a web edit between the pull and the next push would be overwritten by it).
    func test_valuesAdoptedOnAPull_areNotEchoedBack() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        pushAndConfirm()

        manager.applyPerPodcastOverridesFromServer([
            ProPodcastSetting(podcastUrl: podcast.url,
                              payload: ["skipIntroSec": .int(30), "privacyMode": .bool(true), "notifications": .bool(false)],
                              settings: nil, updatedAt: nil)
        ], profileName: profileName)

        XCTAssertEqual(podcast.effectiveSettings.privacyMode, true, "precondition: the pull adopted the server's value")
        XCTAssertTrue(collect().isEmpty, "and it is not pushed back as if this device had chosen it")
    }

    /// Local wins on a field both sides hold: that stays this device's change, so it is still pushed.
    func test_aLocalValueThatBeatsTheServersOnAPull_staysDirty() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        pushAndConfirm()
        podcast.effectiveSettings.skipIntroSeconds = 45          // changed here after the push

        manager.applyPerPodcastOverridesFromServer([
            ProPodcastSetting(podcastUrl: podcast.url, payload: ["skipIntroSec": .int(30)], settings: nil, updatedAt: nil)
        ], profileName: profileName)

        XCTAssertEqual(podcast.effectiveSettings.skipIntroSeconds, 45)
        XCTAssertEqual(collect().first?.payload, ["skipIntroSec": .int(45)])
    }

    // MARK: - What the pull teaches the settings (rv-2)

    /// A key this device has not changed since the server last accepted it (local equals the confirmed-push record) is not a
    /// local decision: when the server's value differs, the web changed it, and this device takes the server's value. Before,
    /// the merge kept the local value whenever one was set, so the device stayed at 30 while the web said 45, and since local
    /// equalled the record it never pushed either: a permanent silent divergence.
    private func pull(_ payload: [String: AnyCodableValue], for podcast: Podcast) {
        manager.applyPerPodcastOverridesFromServer(
            [ProPodcastSetting(podcastUrl: podcast.url, payload: payload, settings: nil, updatedAt: nil)],
            profileName: profileName)
    }

    func test_aKeyThatIsNotDirty_takesTheServersValue_andIsNotPushedBack() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        pushAndConfirm()

        pull(["skipIntroSec": .int(45)], for: podcast)

        XCTAssertEqual(podcast.effectiveSettings.skipIntroSeconds, 45, "the web's edit reaches this device")
        XCTAssertTrue(collect().isEmpty, "and nothing is pushed back: local now equals the server")
    }

    func test_aDirtyKey_keepsTheLocalValue_andStillPushes() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        pushAndConfirm()
        podcast.effectiveSettings.skipIntroSeconds = 50          // changed here since the push

        pull(["skipIntroSec": .int(45)], for: podcast)

        XCTAssertEqual(podcast.effectiveSettings.skipIntroSeconds, 50, "a local change is not overwritten by the pull")
        XCTAssertEqual(collect().first?.payload, ["skipIntroSec": .int(50)], "and it goes out")
    }

    func test_eachKeyIsDecidedOnItsOwn() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        podcast.effectiveSettings.privacyMode = true
        podcast.effectiveSettings.markedPlayedBefore = Date(timeIntervalSince1970: 1_700_000_000)   // local only: never on the wire
        pushAndConfirm()
        podcast.effectiveSettings.skipIntroSeconds = 50          // dirty

        pull(["skipIntroSec": .int(45), "privacyMode": .bool(false)], for: podcast)

        XCTAssertEqual(podcast.effectiveSettings.skipIntroSeconds, 50, "dirty: kept")
        XCTAssertEqual(podcast.effectiveSettings.privacyMode, false, "clean: the server's value")
        XCTAssertEqual(podcast.effectiveSettings.markedPlayedBefore, Date(timeIntervalSince1970: 1_700_000_000),
                       "a field the wire does not carry is untouched")
        XCTAssertEqual(collect().first?.payload, ["skipIntroSec": .int(50)])
    }

    // MARK: - Skip seconds this build cannot read, or reads rounded (07.2, server review)

    /// A server skip value this build cannot read is left alone: the local value stays, and the next push carries nothing
    /// for the key. Never a `null`, which on this endpoint deletes the server's value. "Cannot read": a non-number, a
    /// number with no Int representation. (A negative number is readable: it clamps to 0, below.)
    func test_anUnreadableServerSkipValue_isLeftAlone_andNeverPushed() {
        let unreadable: [(name: String, value: AnyCodableValue)] = [
            ("beyond Int", .double(1e20)), ("beyond Int, negative", .double(-1e20)),
            ("not a number", .string("15")),
        ]
        for (index, row) in unreadable.enumerated() {
            let podcast = makeSubscribedPodcast(url: "https://example.com/unreadable-\(index)")
            podcast.effectiveSettings.skipIntroSeconds = 30
            podcast.effectiveSettings.skipOutroSeconds = 20
            pushAndConfirm()

            pull(["skipIntroSec": row.value, "skipOutroSec": row.value], for: podcast)

            XCTAssertEqual(podcast.effectiveSettings.skipIntroSeconds, 30, "\(row.name): the local value stays")
            XCTAssertEqual(podcast.effectiveSettings.skipOutroSeconds, 20, "\(row.name): the local value stays")
            let payload = collect().first(where: { $0.podcastUrl == podcast.url })?.payload ?? [:]
            XCTAssertNil(payload["skipIntroSec"], "\(row.name): nothing, and never a null, is pushed for the key")
            XCTAssertNil(payload["skipOutroSec"], "\(row.name): nothing, and never a null, is pushed for the key")
        }
    }

    /// A per-show skip distance outside 1–300, `0`, a fraction or a string reads as absent, and
    /// "a client never rewrites one": the local value stays and the push carries nothing for the key, never a `null` (which on
    /// this endpoint deletes the value another client wrote).
    func test_anUnreadableServerSkipDistance_isLeftAlone_andNeverPushed() {
        let unreadable: [(name: String, value: AnyCodableValue)] = [
            ("above 300", .int(500)), ("zero", .int(0)), ("negative", .int(-5)),
            ("a fraction", .double(7.5)), ("a string", .string("60")),
        ]
        for (index, row) in unreadable.enumerated() {
            let podcast = makeSubscribedPodcast(url: "https://example.com/unreadable-distance-\(index)")
            podcast.effectiveSettings.skipForwardSeconds = 60
            podcast.effectiveSettings.skipBackwardSeconds = 20
            pushAndConfirm()

            pull(["skipForwardSec": row.value, "skipBackwardSec": row.value], for: podcast)

            XCTAssertEqual(podcast.effectiveSettings.skipForwardSeconds, 60, "\(row.name): the local value stays")
            XCTAssertEqual(podcast.effectiveSettings.skipBackwardSeconds, 20, "\(row.name): the local value stays")
            let payload = collect().first(where: { $0.podcastUrl == podcast.url })?.payload ?? [:]
            XCTAssertNil(payload["skipForwardSec"], "\(row.name): nothing, and never a null, is pushed for the key")
            XCTAssertNil(payload["skipBackwardSec"], "\(row.name): nothing, and never a null, is pushed for the key")
        }
    }

    /// The web reads a negative skip as 0: a per-show "no skip" that overrides the global. This build clamps it to 0 on read
    /// and compares it clamped, so the stored negative is not pushed back as 0 unless the listener edits it.
    func test_aNegativeServerSkipValue_readsAsZero_andIsNotEchoedBack() {
        let fresh = makeSubscribedPodcast(url: "https://example.com/negative-fresh")
        let clean = makeSubscribedPodcast(url: "https://example.com/negative-clean")
        clean.effectiveSettings.skipIntroSeconds = 30
        pushAndConfirm()

        pull(["skipIntroSec": .int(-5)], for: fresh)
        pull(["skipIntroSec": .double(-2.5)], for: clean)

        XCTAssertEqual(fresh.effectiveSettings.skipIntroSeconds, 0)
        XCTAssertEqual(clean.effectiveSettings.skipIntroSeconds, 0)
        XCTAssertTrue(collect().isEmpty, "a stored negative is not pushed back as 0")
    }

    /// Never declare full state: after a rounded read, an edit to a DIFFERENT key sends only that key,
    /// never the rounded skip value.
    func test_afterARoundedRead_editingAnotherKey_sendsOnlyThatKey() {
        let podcast = makeSubscribedPodcast(url: "https://example.com/fraction-other-key")
        pull(["skipIntroSec": .double(15.6)], for: podcast)
        XCTAssertEqual(podcast.effectiveSettings.skipIntroSeconds, 16, "precondition")

        podcast.effectiveSettings.privacyMode = true

        XCTAssertEqual(collect().first(where: { $0.podcastUrl == podcast.url })?.payload, ["privacyMode": .bool(true)])
    }

    /// The web stores fractions (15.6). This build reads them rounded (16); a rounded read is the server's value, not a
    /// local edit, so it is never pushed back as 16, whether the show had no settings here or a clean value.
    func test_aFractionalServerSkipValue_isReadRounded_andNotEchoedBack() {
        let fresh = makeSubscribedPodcast(url: "https://example.com/fraction-fresh")
        let clean = makeSubscribedPodcast(url: "https://example.com/fraction-clean")
        clean.effectiveSettings.skipIntroSeconds = 30
        pushAndConfirm()

        pull(["skipIntroSec": .double(15.6)], for: fresh)
        pull(["skipIntroSec": .double(15.6)], for: clean)

        XCTAssertEqual(fresh.effectiveSettings.skipIntroSeconds, 16)
        XCTAssertEqual(clean.effectiveSettings.skipIntroSeconds, 16)
        XCTAssertTrue(collect().isEmpty, "a stored 15.6 is not pushed back as 16")
        pull(["skipIntroSec": .double(15.6)], for: clean)
        XCTAssertTrue(collect().isEmpty, "and a second pull of the same value changes nothing")
    }

    /// The web cleared the key (the row exists, the key does not): the clean local value goes too, without this device
    /// announcing a clear of its own.
    func test_aKeyTheWebCleared_isClearedHere_andNotNulledBack() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        podcast.effectiveSettings.privacyMode = true
        pushAndConfirm()

        pull(["privacyMode": .bool(true)], for: podcast)         // skipIntroSec is gone from the row

        XCTAssertNil(podcast.effectiveSettings.skipIntroSeconds)
        XCTAssertEqual(podcast.effectiveSettings.privacyMode, true)
        XCTAssertTrue(collect().isEmpty, "the server already lacks the key: no null to send")
    }

    /// The two Ultra overrides join the sparse merge too: an unchanged local choice adopts a web
    /// edit or deletion, and never echoes that adoption back as a new local change.
    func test_ultraSourceOverrides_adoptRemoteEditsAndClears_whenLocallyUnchanged() {
        let rows: [(key: String, property: WritableKeyPath<PodcastSettings, String?>)] = [
            ("ultraTranscriptSource", \.ultraTranscriptSource),
            ("ultraChaptersSource", \.ultraChaptersSource),
        ]
        for row in rows {
            for remote: String? in ["ultra", nil] {
                let podcast = makeSubscribedPodcast(url: "https://example.com/\(row.key)/\(remote ?? "clear")")
                podcast.effectiveSettings[keyPath: row.property] = "publisher"
                pushAndConfirm()

                pull(remote.map { [row.key: .string($0)] } ?? [:], for: podcast)

                XCTAssertEqual(podcast.effectiveSettings[keyPath: row.property], remote, row.key)
                XCTAssertTrue(collect().isEmpty, "the adopted server value must not be pushed back: \(row.key)")
            }
        }
    }

    /// A key this device never pushed, or whose value is unknown (an older build's record), is not clean: the existing merge
    /// applies (the local value wins and goes out).
    func test_aKeyNeverPushed_keepsTheLocalValue() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30          // never pushed

        pull(["skipIntroSec": .int(45)], for: podcast)

        XCTAssertEqual(podcast.effectiveSettings.skipIntroSeconds, 30)
        XCTAssertEqual(collect().first?.payload, ["skipIntroSec": .int(30)])
    }

    /// A key written to the server in this very cycle is not stale news: the pull that follows the push can race a newer web
    /// write, but it must not take a value this device has just written. (The orchestrator passes the batch it pushed.)
    func test_aKeyPushedInTheSameCycle_isNotTakenBackFromThePull() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        pushAndConfirm()                                          // an earlier cycle
        podcast.effectiveSettings.skipIntroSeconds = 50
        let batch = collect()                                     // this cycle's push
        manager.commitPodcastSettingsPush(batch, profileName: profileName)

        manager.applyPerPodcastOverridesFromServer(
            [ProPodcastSetting(podcastUrl: podcast.url, payload: ["skipIntroSec": .int(30)], settings: nil, updatedAt: nil)],
            profileName: profileName, pushedThisCycle: batch)

        XCTAssertEqual(podcast.effectiveSettings.skipIntroSeconds, 50, "the pull's older answer does not undo the push just made")
    }

    /// `clearing` has to know every key the wire carries, or a new key would silently keep the stale-local behaviour.
    func test_clearing_coversEveryModelledWireKey() {
        var settings = PodcastSettings.fromServerPayload([
            "skipIntroSec": .int(1), "skipOutroSec": .int(2), "autopilot": .string("playNext"), "playbackSpeed": .double(1.5),
            "autoDownload": .bool(true), "downloadCleanup": .string("1week"), "autoDownloadEpisodeLimit": .int(3),
            "archiveOnComplete": .bool(true), "privacyMode": .bool(true), "notifications": .bool(true),
            "autoHideUnplayedDays": .int(7), "episodeSort": .string("oldestFirst"), "trimSilence": .bool(true),
            "volumeBoost": .bool(true), "voiceBoost": .bool(true), "normalizeLoudness": .bool(true),
            "ultraTranscriptSource": .string("publisher"), "ultraChaptersSource": .string("publisher"),
            "skipForwardSec": .int(60), "skipBackwardSec": .int(20),
        ])
        settings.serverExtras["futureTranscriptSource"] = .string("publisher")
        XCTAssertEqual(Set(PodcastSettingsPushPayload.ownPayload(of: settings).keys), PodcastSettings.syncedWireKeys,
                       "precondition: the sample sets every modelled key")

        for key in PodcastSettings.syncedWireKeys {
            let cleared = PodcastSettingsPushPayload.clearing([key], in: settings)
            XCTAssertEqual(Set(PodcastSettingsPushPayload.ownPayload(of: cleared).keys), PodcastSettings.syncedWireKeys.subtracting([key]),
                           "clearing \(key) clears exactly that key")
        }
        let none = PodcastSettingsPushPayload.clearing(PodcastSettings.syncedWireKeys, in: settings)
        XCTAssertTrue(PodcastSettingsPushPayload.ownPayload(of: none).isEmpty)
        XCTAssertEqual(none.serverExtras["futureTranscriptSource"], .string("publisher"), "extras are never touched")
    }

    // MARK: - An older build's record (keys only)

    /// An older build recorded which keys it had pushed, not their values. Read as "pushed, value unknown": what the
    /// device still holds is named once (the old behaviour for one more cycle), a cleared key reads as a clear, and
    /// from the confirmed push on the record has values.
    func test_anOlderBuildsRecord_isReadAsPushedWithUnknownValue_thenUpgrades() throws {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        podcast.effectiveSettings.privacyMode = true
        UserDefaults.standard.set(
            try JSONEncoder().encode([podcast.url: ["skipIntroSec", "privacyMode", "playbackSpeed"]]), forKey: recordKey)

        let first = pushAndConfirm()
        XCTAssertEqual(first?["skipIntroSec"], .int(30))
        XCTAssertEqual(first?["privacyMode"], .bool(true))
        XCTAssertEqual(first?["playbackSpeed"], .null, "pushed before, not held now: a clear")

        XCTAssertTrue(collect().isEmpty, "after the confirmed push the record has values and nothing is dirty")
    }

    // MARK: - An out-of-vocabulary autopilot is never rewritten or nulled

    /// The out-of-vocabulary rule for the per-podcast `autopilot`, which holds in the per-podcast payload as it does globally: a word this build does not know is never rewritten and never deleted by a per-podcast push. On this endpoint a `null`
    /// deletes the key, so a push that "cleared" a word it could not read would erase another device's choice. Row two is the path that
    /// can: this device pushed a known word, then the server's became one this build does not know. The pull reads the clean key as the
    /// server's (unset here), and the record still names it as pushed.
    func test_anOutOfVocabularyAutopilot_isNeverPushedOrNulled_table() {
        let rows: [(name: String, pushedBefore: AutoQueueMode?)] = [
            ("a show whose autopilot this device never set", nil),
            ("a show whose autopilot this device pushed before the server's became unknown", .priority),
        ]
        for (index, row) in rows.enumerated() {
            let podcast = makeSubscribedPodcast(url: "https://example.com/oov-autopilot-\(index)")
            if let mode = row.pushedBefore {
                podcast.effectiveSettings.autoQueueMode = mode
                pushAndConfirm()
            }
            for cycle in 1...2 {
                pull(["autopilot": .string("someFutureMode")], for: podcast)
                let payload = collect().first { $0.podcastUrl == podcast.url }?.payload ?? [:]
                XCTAssertNil(payload["autopilot"], "\(row.name), cycle \(cycle): neither the word as a change nor a null that deletes it")
                manager.commitPodcastSettingsPush(collect(), profileName: profileName)
            }
            XCTAssertNil(podcast.effectiveSettings.autoQueueMode, "\(row.name): read as unset, the default")
        }
    }

    /// The hold is not a block: a pick made here afterwards is a real edit and goes out, and a later word this build knows is adopted.
    func test_afterAnOutOfVocabularyAutopilot_aLocalPickGoesOut_andALaterKnownWordIsAdopted() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.autoQueueMode = .priority
        pushAndConfirm()
        pull(["autopilot": .string("someFutureMode")], for: podcast)

        podcast.effectiveSettings.autoQueueMode = .normal
        XCTAssertEqual(pushAndConfirm(), ["autopilot": .string("addToQueue")], "a pick after the unknown word is a real edit")

        pull(["autopilot": .string("playNext")], for: podcast)
        XCTAssertEqual(podcast.effectiveSettings.autoQueueMode, .priority, "a later word this build knows is adopted")
        XCTAssertTrue(collect().isEmpty, "and is not pushed back")
    }

    // MARK: - An out-of-vocabulary downloadCleanup or episodeSort is never rewritten or nulled

    /// The same rule as `autopilot` above, for the two other per-podcast enum keys, `downloadCleanup` and
    /// `episodeSort`. This device pushed a word it knows, then another client wrote one it does not. The pull
    /// reads the clean key as the server's, and the record would still name the old word: the next push would send a `null`, which on
    /// this endpoint deletes the other client's choice (a client MUST NOT send `episodeSort: null`).
    func test_anOutOfVocabularyDownloadCleanupOrEpisodeSort_isNeverPushedOrNulled_table() {
        let rows: [(key: String, word: String, pick: (inout PodcastSettings) -> Void)] = [
            ("downloadCleanup", "3days", { $0.downloadCleanupPolicy = .oncePlayed }),
            ("episodeSort", "byDuration", { $0.episodeSortOrder = .oldestFirst }),
        ]
        for (index, row) in rows.enumerated() {
            let podcast = makeSubscribedPodcast(url: "https://example.com/oov-\(index)")
            var settings = podcast.effectiveSettings
            row.pick(&settings)
            podcast.effectiveSettings = settings
            pushAndConfirm()
            for cycle in 1...2 {
                pull([row.key: .string(row.word)], for: podcast)
                let payload = collect().first { $0.podcastUrl == podcast.url }?.payload ?? [:]
                XCTAssertNil(payload[row.key], "\(row.key), cycle \(cycle): neither the word as a change nor a null that deletes it")
                manager.commitPodcastSettingsPush(collect(), profileName: profileName)
            }
        }
    }

    func test_isOutOfVocabulary_table() {
        let rows: [(key: String, value: AnyCodableValue?, expected: Bool)] = [
            ("autopilot", .string("someFutureMode"), true),
            ("autopilot", .string("normal"), true),        // a LOCAL word, not a wire word
            ("autopilot", .string("addToQueue"), false),
            ("autopilot", .string("playNext"), false),
            ("autopilot", .string("off"), false),
            ("autopilot", .null, false),
            ("autopilot", .int(1), false),
            ("autopilot", nil, false),
            ("skipIntroSec", .string("someFutureMode"), false),   // not an enum key covered here
        ]
        for row in rows {
            XCTAssertEqual(PodcastSettings.isOutOfVocabulary(row.value, forWireKey: row.key), row.expected,
                           "\(row.key) = \(String(describing: row.value))")
        }
    }

    func test_isOutOfVocabulary_downloadCleanupAndEpisodeSort_table() {
        let rows: [(key: String, value: AnyCodableValue?, expected: Bool)] = [
            ("downloadCleanup", .string("3days"), true),
            ("downloadCleanup", .string("afterOneWeek"), true),   // a LOCAL raw value, not a wire word
            ("downloadCleanup", .string("1week"), false),
            ("downloadCleanup", .string("never"), false),
            ("episodeSort", .string("byDuration"), true),
            ("episodeSort", .string("oldestFirst"), false),
            ("episodeSort", .null, false),
            ("episodeSort", nil, false),
        ]
        for row in rows {
            XCTAssertEqual(PodcastSettings.isOutOfVocabulary(row.value, forWireKey: row.key), row.expected,
                           "\(row.key) = \(String(describing: row.value))")
        }
    }

    // MARK: - The wire value of the extras filter

    func test_ownPayload_isTheModelledKeysOnly() {
        var settings = PodcastSettings()
        settings.skipIntroSeconds = 30
        settings.serverExtras["futureTranscriptSource"] = .string("publisher")
        settings.serverExtras["episodeSort"] = .string("byDuration")

        XCTAssertEqual(PodcastSettingsPushPayload.ownPayload(of: settings), ["skipIntroSec": .int(30)])
        XCTAssertEqual(settings.toServerPayload()["futureTranscriptSource"], .string("publisher"),
                       "control: toServerPayload() still round-trips extras, which is why the push must not use it")
    }
}
