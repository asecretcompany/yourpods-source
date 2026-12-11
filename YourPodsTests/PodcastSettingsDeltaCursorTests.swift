import XCTest
import SwiftData
@testable import YourPods

/// The YourPods Pro sync pulls per-podcast settings as a delta (the sync contract,
/// `GET /settings/profile/podcasts?since=`).
///
/// The cursor is the `timestamp` of the previous answer, sent back verbatim as an opaque string. The server parses it as
/// RFC 3339 and, when it cannot, answers a full pull without a word, so a cursor this app re-formatted, or sent with a bare
/// `+` in its offset, would not fail anywhere: it would just stop being a delta. Hence the tests through the real client.
///
/// What the delta must never do is trust a cursor that has stopped describing this device's library. A show the cursor
/// never covered (subscribed on the web, say) may hold server overrides older than the cursor, which a delta would never
/// deliver, so the pull is full until a cursor has covered it.
@MainActor
final class PodcastSettingsDeltaCursorTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var settings: SettingsManager!
    private var suiteName: String!
    private var localProfileId: String!
    private var profileName: String!
    /// Every standard-domain key a test created, removed in `tearDown`.
    private var keysToRemove: [String] = []

    private let t1 = "2026-10-22T10:00:00.123456Z"
    private let t2 = "2026-10-22T10:05:00.5Z"
    private let t3 = "2026-10-22T10:10:00.000001Z"

    override func setUp() async throws {
        try await super.setUp()
        localProfileId = "delta-cursor-local-\(UUID().uuidString)"
        profileName = "delta-cursor-\(UUID().uuidString)"
        suiteName = "PodcastSettingsDeltaCursorTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let profile = ServerProfile(id: localProfileId, name: "Delta", baseUrl: "https://api.yourpods.app",
                                    username: "test", deviceId: "test-device",
                                    profileType: .yourpodsPro, proProfileName: profileName)
        defaults.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
        defaults.set(localProfileId, forKey: "activeProfileId")
        settings = SettingsManager.withTestAccounts(defaults: defaults)

        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        manager = PodcastManager(modelContext: context)
        manager.settingsManager = settings
        keysToRemove = [cursorKey(localProfileId, profileName),
                        "proPodcastSettingsBase_\(profileName!)",
                        "proPodcastSettingsBasePromotions_\(profileName!)",
                        "proPodcastSettingsBaseAccount_\(profileName!)",
                        "proPodcastSettingsFirstPullOwed_\(profileName!)",
                        "proPodcastSettingsFirstPullAfterSwitch_\(profileName!)",
                        "proPodcastSettingsCarriedFromAnotherAccount_\(profileName!)"]
    }

    override func tearDown() async throws {
        for key in keysToRemove { UserDefaults.standard.removeObject(forKey: key) }
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        manager = nil
        settings = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func cursorKey(_ localProfileId: String, _ profileName: String) -> String {
        "podcastSettingsCursor_\(localProfileId)_\(profileName)"
    }

    /// The stored cursor as the JSON it is on disk (`{timestamp, coveredPodcastUrls}`), or nil when there is none.
    private func storedCursor() -> (timestamp: String, covered: [String])? {
        guard let data = UserDefaults.standard.data(forKey: cursorKey(localProfileId, profileName)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let timestamp = object["timestamp"] as? String else { return nil }
        return (timestamp, object["coveredPodcastUrls"] as? [String] ?? [])
    }

    /// When the stored cursor says the last full pull was made, or nil when it says nothing.
    private func storedFullPullAt() -> Date? {
        guard let data = UserDefaults.standard.data(forKey: cursorKey(localProfileId, profileName)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let seconds = object["fullPullAt"] as? Double else { return nil }
        return Date(timeIntervalSinceReferenceDate: seconds)
    }

    private func since(at now: Date = Date()) -> String? {
        manager.podcastSettingsSince(localProfileId: localProfileId, profileName: profileName, now: now)
    }

    /// Stores a cursor as the sync would, by default after a full pull made just now. A cursor is left by a sync that landed,
    /// so the device then has a base for the signed-in account ("test"): its next sync is not a first one.
    private func record(_ timestamp: String?, afterFullPull: Bool = true, at now: Date = Date()) {
        manager.recordPodcastSettingsCursor(timestamp, afterFullPull: afterFullPull,
                                            localProfileId: localProfileId, profileName: profileName, now: now)
        UserDefaults.standard.set(SettingsManager.testAccountKey("test"), forKey: "proPodcastSettingsBaseAccount_\(profileName!)")
    }

    @discardableResult
    private func subscribe(_ url: String, skipIntroSeconds: Int? = nil) -> Podcast {
        let podcast = Podcast(url: url, title: url)
        if let skipIntroSeconds {
            var overrides = PodcastSettings()
            overrides.skipIntroSeconds = skipIntroSeconds
            podcast.settings = overrides
        }
        context.insert(podcast)
        manager.subscriptions.append(podcast)
        return podcast
    }

    private func row(_ url: String, skipIntroSec: Int) -> ProPodcastSetting {
        ProPodcastSetting(podcastUrl: url, payload: ["skipIntroSec": .int(skipIntroSec)], settings: nil, updatedAt: nil)
    }

    private func page(_ timestamp: String?, rows: [ProPodcastSetting] = []) -> PodcastSettingsPage {
        PodcastSettingsPage(settings: rows, timestamp: timestamp)
    }

    private func runSettingsSync(_ client: any SyncClient) async {
        await ProSyncOrchestrator(client: client).syncSettings(settingsManager: settings, podcastManager: manager)
    }

    // MARK: - The cursor is stored verbatim and sent verbatim

    func test_firstPull_sendsNoSince_andStoresTheTimestampVerbatim() async throws {
        let show = subscribe("https://example.com/delta-first.xml")
        let spy = SettingsPageSpy(pages: [page(t1)])

        await runSettingsSync(spy)

        let sent = await spy.requestedSince
        XCTAssertEqual(sent, [nil], "no cursor yet: the first pull is a full one")
        let stored = try XCTUnwrap(storedCursor(), "the answer's timestamp was not stored")
        XCTAssertEqual(stored.timestamp, t1, "stored unchanged: never parsed, never reformatted")
        XCTAssertEqual(stored.covered, [show.url], "and with the subscriptions it was taken against")
        XCTAssertEqual(since(), t1)
    }

    /// The whole path with the real client: the stored cursor leaves the orchestrator, crosses the client and reaches the
    /// wire as the same string. A `+01:00` offset is the sharp case: unencoded, the server's query parser reads `+` as a
    /// space, the RFC 3339 parse fails, and the delta silently becomes a full pull.
    func test_nextPull_sendsTheStoredCursor_unchanged() async throws {
        let cursor = "2026-10-22T11:00:00.123456+01:00"
        record(cursor)
        DeltaCursorURLProtocol.reset(body: #"{"profileName":"x","settings":[],"timestamp":"2026-10-22T11:05:00.000007+01:00"}"#)

        await runSettingsSync(makeRealClient())

        let pulls = DeltaCursorURLProtocol.requests.filter { $0.path == "/api/yourpods/settings/profile/podcasts" }
        XCTAssertEqual(pulls.count, 1, "exactly one per-podcast settings request must reach the wire — saw \(DeltaCursorURLProtocol.requests)")
        let url = try XCTUnwrap(pulls.first)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.queryItems?.first { $0.name == "since" }?.value, cursor,
                       "what the server decodes must be the stored string, character for character: \(url.absoluteString)")
        XCTAssertTrue(components.percentEncodedQuery?.contains("since=2026-10-22T11%3A00%3A00.123456%2B01%3A00") == true,
                      "the offset's '+' must be percent-encoded: \(url.absoluteString)")
        XCTAssertEqual(storedCursor()?.timestamp, "2026-10-22T11:05:00.000007+01:00", "and the answer's timestamp replaces it, verbatim")
    }

    // MARK: - What a delta page does and does not say

    /// A delta page lists what changed. A show that is not on it has not changed, which says nothing about what its
    /// overrides should be: it must stay exactly as it was, and its confirmed-push record must not forget a key.
    func test_anUnchangedPodcastAbsentFromADeltaPage_staysClean() async throws {
        let unchanged = subscribe("https://example.com/delta-unchanged.xml", skipIntroSeconds: 30)
        let changed = subscribe("https://example.com/delta-changed.xml")
        manager.commitPodcastSettingsPush([(podcastUrl: unchanged.url, payload: ["skipIntroSec": .int(30)])], profileName: profileName)
        record(t1)
        XCTAssertTrue(manager.collectDirtyPodcastSettings(profileName: profileName).isEmpty, "precondition: nothing is dirty")
        let spy = SettingsPageSpy(pages: [page(t2, rows: [row(changed.url, skipIntroSec: 45)])])

        await runSettingsSync(spy)

        let sent = await spy.requestedSince
        XCTAssertEqual(sent, [t1], "precondition: this was a delta pull")
        XCTAssertEqual(changed.effectiveSettings.skipIntroSeconds, 45, "precondition: the page's row was applied")
        XCTAssertEqual(unchanged.effectiveSettings.skipIntroSeconds, 30, "the show the page does not name is untouched")
        XCTAssertTrue(manager.collectDirtyPodcastSettings(profileName: profileName).isEmpty,
                      "and still clean: an absent show must not read as a clear (or a change) to push")
        let base = UserDefaults.standard.data(forKey: "proPodcastSettingsBase_\(profileName!)")
            .flatMap { try? JSONDecoder().decode([String: [String: AnyCodableValue]].self, from: $0) }
        XCTAssertEqual(base?[unchanged.url]?["skipIntroSec"], .int(30), "its confirmed-push record forgot nothing")
    }

    func test_anEmptyDeltaPage_stillAdvancesTheCursor() async throws {
        record(t1)
        let spy = SettingsPageSpy(pages: [page(t2), page(t3)])

        await runSettingsSync(spy)
        XCTAssertEqual(storedCursor()?.timestamp, t2, "an empty page carries the server's pre-query stamp: it is the new cursor")

        await runSettingsSync(spy)
        let sent = await spy.requestedSince
        XCTAssertEqual(sent, [t1, t2], "the second pull sends the cursor the empty page advanced to")
        XCTAssertEqual(storedCursor()?.timestamp, t3)
    }

    func test_aResponseWithoutTimestamp_leavesNoCursor() async throws {
        let show = subscribe("https://example.com/delta-no-timestamp.xml")
        record(t1)
        let spy = SettingsPageSpy(pages: [page(nil, rows: [row(show.url, skipIntroSec: 45)]), page(t2)])

        await runSettingsSync(spy)

        XCTAssertEqual(show.effectiveSettings.skipIntroSeconds, 45, "the rows are applied all the same")
        XCTAssertNil(UserDefaults.standard.object(forKey: cursorKey(localProfileId, profileName)),
                     "an answer with no cursor leaves none behind: the old one no longer describes what was applied")
        XCTAssertNil(since())

        await runSettingsSync(spy)
        let sent = await spy.requestedSince
        XCTAssertEqual(sent, [t1, nil], "so the next pull is a full one")
    }

    // MARK: - A cursor that cannot be trusted

    /// `syncSettings` runs before the subscription step, so a show subscribed on the web is not in the
    /// library when this cycle's cursor is recorded; it arrives in the same cycle, after the pull. The server may hold
    /// overrides for it written long before the cursor, which no delta delivers.
    func test_aSubscriptionTheCursorNeverCovered_forcesAFullPull() async throws {
        let known = subscribe("https://example.com/delta-known.xml")
        let spy = SettingsPageSpy(pages: [page(t1)])

        await runSettingsSync(spy)
        XCTAssertEqual(storedCursor()?.covered, [known.url], "the first cursor covers the one show subscribed then")

        // The subscription step of that cycle adds a show whose overrides the server already holds.
        let late = subscribe("https://example.com/delta-late.xml")
        XCTAssertNil(since(), "a show the cursor never covered voids it")

        let fullAnswer = page(t2, rows: [row(known.url, skipIntroSec: 20), row(late.url, skipIntroSec: 45)])
        await spy.setPages([fullAnswer, page(t3)])
        await runSettingsSync(spy)

        XCTAssertEqual(late.effectiveSettings.skipIntroSeconds, 45, "its overrides arrive on the next sync")
        XCTAssertEqual(Set(storedCursor()?.covered ?? []), [known.url, late.url], "the new cursor covers both")

        await runSettingsSync(spy)
        let sent = await spy.requestedSince
        XCTAssertEqual(sent, [nil, nil, t2], "full, full (the uncovered show), then a delta once the cursor covers everything")
    }

    /// The same hole through a different door: a show subscribed from the UI while the pull is in flight is in the library
    /// when the page is applied, but a delta page does not carry it, so the cursor must not claim to have covered it.
    func test_aShowSubscribedWhileTheDeltaPullIsInFlight_recordsNoCursor() async throws {
        subscribe("https://example.com/delta-before.xml")
        record(t1)
        let spy = SettingsPageSpy(pages: [page(t2)])
        await spy.setDuringPull { [self] in subscribe("https://example.com/delta-during.xml") }

        await runSettingsSync(spy)

        let sent = await spy.requestedSince
        XCTAssertEqual(sent, [t1], "precondition: a delta pull was in flight when the show arrived")
        XCTAssertEqual(manager.subscriptions.count, 2, "precondition: the show arrived")
        XCTAssertNil(storedCursor(), "no cursor is recorded: it would say the page covered a show it cannot have")
        XCTAssertNil(since(), "so the next pull is a full one")
    }

    /// Every way a pull can end without a usable answer leaves the old cursor, and the page a cancelled pull still returned is
    /// not applied: the row on it would otherwise move a show's settings while the cursor stayed behind. The last row is the
    /// first cancel gate on its own; `test_aCancelThatLandsAfterTheApply_keepsTheOldCursor` is the second.
    func test_aFailedOrCancelledPull_keepsTheOldCursor() async throws {
        let show = subscribe("https://example.com/delta-failed.xml")
        let rows: [(label: String, failure: SettingsPageSpy.Failure)] = [
            ("a network error", .network),
            ("a thrown cancellation", .throwsCancellation),
            ("a cancel that lands in the pull and is not thrown", .cancelsTheCaller),
        ]
        for row in rows {
            record(t1)
            let cancelBox = CancelBox()
            let spy = SettingsPageSpy(pages: [page(t2, rows: [self.row(show.url, skipIntroSec: 45)])], failure: row.failure, cancelBox: cancelBox)

            cancelBox.task = Task { await ProSyncOrchestrator(client: spy).syncSettings(settingsManager: settings, podcastManager: manager) }
            await cancelBox.task?.value

            let sent = await spy.requestedSince
            XCTAssertEqual(sent, [t1], "[\(row.label)] precondition: the pull was attempted")
            XCTAssertEqual(storedCursor()?.timestamp, t1, "[\(row.label)] the cursor must not move on a pull that did not complete")
            XCTAssertNil(show.effectiveSettings.skipIntroSeconds, "[\(row.label)] the page of a pull that did not complete is not applied")
        }
    }

    /// The second cancel gate on its own: the cancel lands while the page is being applied, after the first gate has passed.
    /// The apply finishes (it is straight-line main-actor code), but the cursor must not be recorded by a cancelled sync.
    /// The cancel is delivered from the first write the apply makes, through Observation, which fires synchronously.
    func test_aCancelThatLandsAfterTheApply_keepsTheOldCursor() async throws {
        let show = subscribe("https://example.com/delta-cancel-after-apply.xml")
        record(t1)
        let spy = SettingsPageSpy(pages: [page(t2, rows: [row(show.url, skipIntroSec: 45)])])
        let cancelBox = CancelBox()
        withObservationTracking({ _ = show.settings }, onChange: { cancelBox.task?.cancel() })

        cancelBox.task = Task { await ProSyncOrchestrator(client: spy).syncSettings(settingsManager: settings, podcastManager: manager) }
        await cancelBox.task?.value

        XCTAssertEqual(show.effectiveSettings.skipIntroSeconds, 45, "precondition: the page was applied, so the first gate had passed")
        XCTAssertEqual(cancelBox.task?.isCancelled, true, "precondition: the sync was cancelled during the apply")
        XCTAssertEqual(storedCursor()?.timestamp, t1, "a cancelled sync does not advance the cursor")
    }

    // MARK: - A full pull at least once a day

    /// The server's cursor is the newest `updated_at` delivered, and `updated_at` is the writing transaction's START time
    /// (the sync contract), so a row committed behind the stamp of an earlier read is skipped for good. The old pull of
    /// everything on every sync healed that; a full pull once a day bounds it.
    func test_theCursorIsTrustedForADay_thenTheNextPullIsFull() {
        let pulled = Date(timeIntervalSinceReferenceDate: 782_000_000)
        let hour: TimeInterval = 3600
        let rows: [(label: String, age: TimeInterval, expectsDelta: Bool)] = [
            ("just pulled", 0, true),
            ("23 hours old", 23 * hour, true),
            ("24 hours old", 24 * hour, false),
            ("25 hours old", 25 * hour, false),
            ("a clock that moved back", -hour, false),
        ]
        for row in rows {
            record(t1, afterFullPull: true, at: pulled)

            XCTAssertEqual(since(at: pulled.addingTimeInterval(row.age)), row.expectsDelta ? t1 : nil, "[\(row.label)]")
        }
    }

    /// A cursor without the field (never shipped, but also what a hand-edited or partly written blob looks like) cannot
    /// say when a full pull last happened, so it asks for one.
    func test_aStoredCursorWithoutFullPullAt_needsAFullPull() {
        let blob = #"{"timestamp":"\#(t1)","coveredPodcastUrls":[]}"#
        UserDefaults.standard.set(Data(blob.utf8), forKey: cursorKey(localProfileId, profileName))

        XCTAssertNil(since(), "no full-pull time recorded: the pull is full")
    }

    /// What the sync does with the time: a full pull stamps it, a delta pull carries the old one forward untouched, and a
    /// cursor a day old goes out as a full pull and is stamped again.
    func test_fullPullAt_isSetByAFullPull_andCarriedByADelta() async throws {
        let hour: TimeInterval = 3600
        let rows: [(label: String, seedAge: TimeInterval?, expectsDelta: Bool)] = [
            ("no cursor yet", nil, false),
            ("a cursor 23 hours old", 23 * hour, true),
            ("a cursor 25 hours old", 25 * hour, false),
        ]
        for row in rows {
            let seededAt = row.seedAge.map { Date().addingTimeInterval(-$0) }
            if let seededAt { record(t1, afterFullPull: true, at: seededAt) } else { record(nil) }
            let spy = SettingsPageSpy(pages: [page(t2)])
            let before = Date()

            await runSettingsSync(spy)

            let after = Date()
            let sent = await spy.requestedSince
            XCTAssertEqual(sent, [row.expectsDelta ? t1 : nil], "[\(row.label)] since")
            XCTAssertEqual(storedCursor()?.timestamp, t2, "[\(row.label)] the answer's cursor is stored")
            let stamped = try XCTUnwrap(storedFullPullAt(), "[\(row.label)] no full-pull time stored")
            if row.expectsDelta {
                XCTAssertEqual(stamped, seededAt, "[\(row.label)] a delta pull carries the old time forward, never resets it")
            } else {
                XCTAssertTrue(stamped >= before && stamped <= after, "[\(row.label)] a full pull stamps now: \(stamped)")
            }
        }
    }

    // MARK: - Scope and lifetime

    func test_cursor_isPerLocalProfile_andClearedWithTheProfile() {
        let otherLocal = "delta-cursor-other-\(UUID().uuidString)"
        let forkName = "delta-cursor-fork-\(UUID().uuidString)"
        keysToRemove += [cursorKey(otherLocal, profileName), cursorKey(localProfileId, forkName)]

        record(t1)
        manager.recordPodcastSettingsCursor(t2, afterFullPull: true, localProfileId: otherLocal, profileName: profileName)
        manager.recordPodcastSettingsCursor(t3, afterFullPull: true, localProfileId: localProfileId, profileName: forkName)

        XCTAssertEqual(since(), t1)
        XCTAssertEqual(manager.podcastSettingsSince(localProfileId: otherLocal, profileName: profileName), t2,
                       "another local profile has its own cursor for the same wire profile")
        XCTAssertEqual(manager.podcastSettingsSince(localProfileId: localProfileId, profileName: forkName), t3,
                       "and one local profile has its own per wire profile")

        manager.clearProfileData(profileId: localProfileId)

        XCTAssertNil(UserDefaults.standard.object(forKey: cursorKey(localProfileId, profileName)), "removed with its profile")
        XCTAssertNil(UserDefaults.standard.object(forKey: cursorKey(localProfileId, forkName)), "every wire profile's, removed")
        XCTAssertEqual(manager.podcastSettingsSince(localProfileId: otherLocal, profileName: profileName), t2,
                       "another profile's cursor is not touched")
    }

    /// Recovery deletes every `Podcast` row. A cursor that survived would describe a library that no longer exists, and the
    /// rebuilt one would pull a delta of settings it has never applied. Removed, never zeroed.
    func test_storeRecovery_clearsTheCursor() {
        let otherLocal = "delta-cursor-other-\(UUID().uuidString)"
        keysToRemove.append(cursorKey(otherLocal, profileName))
        record(t1)
        manager.recordPodcastSettingsCursor(t2, afterFullPull: true, localProfileId: otherLocal, profileName: profileName)
        XCTAssertNotNil(UserDefaults.standard.object(forKey: cursorKey(localProfileId, profileName)), "precondition: the cursor is stored")

        YourPodsApp.clearSyncStateForStoreRecovery()

        for key in [cursorKey(localProfileId, profileName), cursorKey(otherLocal, profileName)] {
            XCTAssertNil(UserDefaults.standard.object(forKey: key), "\(key) must be removed (not zeroed) by store recovery")
        }
    }

    /// `removeSubscription` reloads the library through the standard defaults' active profile. A profile with no stored URLs
    /// adopts every show in the store, so the shows these tests build are the library. Undone in `tearDown`.
    private func useStandardActiveProfile() {
        UserDefaults.standard.set(localProfileId, forKey: "activeProfileId")
        keysToRemove += ["activeProfileId", "subscriptionUrls_\(localProfileId!)", "pendingSubscriptionRemovals_\(localProfileId!)",
                         "pendingSubscriptionAdds_\(localProfileId!)"]
    }

    /// Unsubscribing and subscribing again before a sync runs: the record of what the server
    /// accepted still lists the show's keys, so the push (which runs before the pull) would send a `null` for each and delete
    /// the server's overrides; and the cursor still lists the show as covered, so the next pull would be a delta that never
    /// delivers what the web holds. Unsubscribing forgets both.
    func test_unsubscribeThenResubscribe_pushesNoNull_andThePullIsFull() async {
        useStandardActiveProfile()
        let url = "https://example.com/delta-resubscribe.xml"
        let podcast = subscribe(url, skipIntroSeconds: 30)
        manager.commitPodcastSettingsPush([(podcastUrl: url, payload: ["skipIntroSec": .int(30)])], profileName: profileName)
        record(t1)
        XCTAssertEqual(since(), t1, "precondition: the cursor covers the show")
        XCTAssertTrue(manager.collectDirtyPodcastSettings(profileName: profileName).isEmpty, "precondition: the server holds the override")

        await manager.removeSubscription(podcast)
        subscribe(url)                       // subscribed again before any sync

        XCTAssertTrue(manager.collectDirtyPodcastSettings(profileName: profileName).isEmpty,
                      "a re-subscribed show with no overrides says nothing: no null per key the old record listed")
        XCTAssertNil(since(), "and the cursor no longer covers it, so the pull is full and brings the web's overrides back")
    }

    /// Only the unsubscribed show is forgotten: the other shows keep their record and their place in the cursor.
    func test_unsubscribe_forgetsOnlyThatShow() async {
        useStandardActiveProfile()
        let gone = subscribe("https://example.com/delta-gone.xml", skipIntroSeconds: 30)
        let kept = subscribe("https://example.com/delta-kept.xml", skipIntroSeconds: 45)
        manager.commitPodcastSettingsPush([(podcastUrl: gone.url, payload: ["skipIntroSec": .int(30)]),
                                           (podcastUrl: kept.url, payload: ["skipIntroSec": .int(45)])], profileName: profileName)
        record(t1)

        await manager.removeSubscription(gone)

        XCTAssertEqual(storedCursor()?.covered, [kept.url], "the cursor still covers the kept show")
        XCTAssertEqual(storedCursor()?.timestamp, t1, "and keeps its timestamp, verbatim")
        XCTAssertNotNil(storedFullPullAt(), "and the stamp of its last full pull")
        kept.effectiveSettings.skipIntroSeconds = nil
        XCTAssertEqual(manager.collectDirtyPodcastSettings(profileName: profileName).map(\.podcastUrl), [kept.url],
                       "the kept show's record is intact: clearing its override still says null")
    }

    func test_aStoredCursorThatDoesNotDecode_isNoCursor() {
        record(t1)
        XCTAssertEqual(since(), t1, "precondition: a readable cursor is used")

        UserDefaults.standard.set(Data("not json".utf8), forKey: cursorKey(localProfileId, profileName))

        XCTAssertNil(since(), "an unreadable cursor is a full pull, not a crash and not a stale delta")
    }

    // MARK: - The confirmed-push record belongs to one account

    /// Signs the test's local profile in to `account`, on the same local profile and wire name.
    private func signIn(_ account: String) throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let profile = ServerProfile(id: localProfileId, name: "Delta", baseUrl: "https://api.yourpods.app",
                                    username: account, deviceId: "test-device",
                                    profileType: .yourpodsPro, proProfileName: profileName)
        defaults.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
    }

    private func row(_ url: String, _ payload: [String: AnyCodableValue]) -> ProPodcastSetting {
        ProPodcastSetting(podcastUrl: url, payload: payload, settings: nil, updatedAt: nil)
    }

    /// Account A confirmed a per-show override; account B, on the same wire name, holds another override for the show and not
    /// that key. B's first sync must neither clear the device's value (A's record would read it as "unchanged here, removed on
    /// the server") nor push before it has read B's document; and it pushes
    /// nothing after that read either: the key only the device holds is carried from account A, kept here and never sent.
    func test_anotherAccountsRecord_neverClearsAShowsOverride_andTheFirstSyncPushesNothingItCarries() async throws {
        try signIn("a@example.com")
        let url = "https://example.com/i2-switch.xml"
        let show = subscribe(url, skipIntroSeconds: 30)
        let accountA = SettingsPageSpy(pages: [page(t1, rows: [row(url, ["skipIntroSec": .int(30)])])])
        await runSettingsSync(accountA)
        XCTAssertTrue(manager.collectDirtyPodcastSettings(profileName: profileName).isEmpty,
                      "precondition: account A's server holds the override")

        try signIn("b@example.com")
        let accountB = SettingsPageSpy(pages: [page(t2, rows: [row(url, ["skipOutroSec": .int(20)])]), page(t3)])
        await runSettingsSync(accountB)

        let calls = await accountB.calls
        XCTAssertEqual(calls, ["pull"], "account B's first sync reads B's document, and pushes nothing")
        XCTAssertEqual(show.settings?.skipIntroSeconds, 30, "the device's override is not cleared by account A's record")
        XCTAssertEqual(show.settings?.skipOutroSeconds, 20, "and account B's override is adopted")
        let firstSince = await accountB.requestedSince
        XCTAssertEqual(firstSince, [nil], "that read is a full one")
        let pushes = await accountB.pushedBatches
        XCTAssertEqual(pushes, [], "the key account B lacks is carried from account A: not seeded into B, and no null")
    }

    /// The first pull after an account change is a first reconcile for that account, and the values the device
    /// carries from account A are not held for account B. A key both hold, differently, takes account B's value under every
    /// strategy, `deviceWins` included; it is not pushed over it.
    func test_theFirstPullAfterAnAccountChange_takesTheAccountsValue_forAKeyItHolds_underEveryStrategy() async throws {
        for (index, strategy) in [SyncStrategy.serverWins, .ask, .deviceWins].enumerated() {
            for key in keysToRemove { UserDefaults.standard.removeObject(forKey: key) }
            manager.subscriptions.removeAll()
            settings.syncConflictStrategy = strategy
            try signIn("a@example.com")
            let url = "https://example.com/i2-both-\(index).xml"
            let show = subscribe(url, skipIntroSeconds: 30)
            await runSettingsSync(SettingsPageSpy(pages: [page(t1, rows: [row(url, ["skipIntroSec": .int(30)])])]))

            try signIn("b@example.com")
            let accountB = SettingsPageSpy(pages: [page(t2, rows: [row(url, ["skipIntroSec": .int(45)])]), page(t3)])
            await runSettingsSync(accountB)
            await runSettingsSync(accountB)

            XCTAssertEqual(show.settings?.skipIntroSeconds, 45, "\(strategy): account B's value")
            let pushes = await accountB.pushedBatches
            XCTAssertTrue(pushes.allSatisfy { $0[url] == nil }, "\(strategy): nothing is pushed over account B's value: \(pushes)")
        }
    }

    /// Through both settings steps: the device's own `syncConflictStrategy`
    /// is one of the values it carries from account A. After the switch it neither decides B's first reconcile nor is pushed
    /// over B's stored strategy (which the Nextcloud bridge reads); B's strategy is adopted, and a per-show key both hold takes
    /// B's value.
    func test_afterAnAccountSwitch_theDevicesOwnConflictStrategy_isNotPushedOverTheAccounts_andSettlesNothing() async throws {
        try signIn("a@example.com")
        settings.syncConflictStrategy = .deviceWins
        let url = "https://example.com/i3-strategy.xml"
        let show = subscribe(url, skipIntroSeconds: 30)
        let accountA = SettingsPageSpy(pages: [page(t1, rows: [row(url, ["skipIntroSec": .int(30)])])])
        await accountA.setGlobalProfile(["syncConflictStrategy": .string("deviceWins")])
        await runSettingsSync(accountA)

        try signIn("b@example.com")
        let accountB = SettingsPageSpy(pages: [page(t2, rows: [row(url, ["skipIntroSec": .int(45)])]), page(t3)])
        await accountB.setGlobalProfile(["syncConflictStrategy": .string("serverWins")])
        await runSettingsSync(accountB)

        XCTAssertEqual(settings.syncConflictStrategy, .serverWins, "account B's strategy is adopted")
        let globalPatches = await accountB.globalPatches
        XCTAssertTrue(globalPatches.allSatisfy { $0["syncConflictStrategy"] == nil },
                      "the device's strategy from account A is not pushed over account B's: \(globalPatches)")
        XCTAssertEqual(show.settings?.skipIntroSeconds, 45, "the per-show key both hold takes account B's value")
        let pushes = await accountB.pushedBatches
        XCTAssertTrue(pushes.allSatisfy { $0[url] == nil }, "nothing is pushed over it: \(pushes)")
    }

    /// The first pull for the new account is owed until one lands: a failed one pushes nothing, and the next sync pulls first.
    /// What the device alone holds is carried from account A and is not pushed after it either.
    func test_theFirstPullAfterAnAccountChange_isOwedUntilOneLands() async throws {
        try signIn("a@example.com")
        let url = "https://example.com/i2-owed.xml"
        subscribe(url, skipIntroSeconds: 30)
        await runSettingsSync(SettingsPageSpy(pages: [page(t1, rows: [row(url, ["skipIntroSec": .int(30)])])]))

        try signIn("b@example.com")
        let failing = SettingsPageSpy(pages: [], failure: .network)
        await runSettingsSync(failing)
        let failedCalls = await failing.calls
        XCTAssertEqual(failedCalls, ["pull"], "a failed first pull pushes nothing")

        let accountB = SettingsPageSpy(pages: [page(t2)])
        await runSettingsSync(accountB)
        let calls = await accountB.calls
        let since = await accountB.requestedSince
        XCTAssertEqual(calls, ["pull"], "still the first pull for account B, in full, and nothing is pushed after it")
        XCTAssertEqual(since, [nil])
        let pushes = await accountB.pushedBatches
        XCTAssertEqual(pushes, [], "the key account B lacks is carried from account A, so it is not seeded")
    }

    /// A record with no owner (written before this build) is the active account's: a single-account listener keeps it, and a
    /// change made here goes out on the next sync as before.
    func test_aRecordWithNoOwner_isAdopted_andALocalChangeStillGoesOutFirst() async throws {
        try signIn("a@example.com")
        let url = "https://example.com/i2-upgrade.xml"
        subscribe(url, skipIntroSeconds: 45)
        manager.commitPodcastSettingsPush([(podcastUrl: url, payload: ["skipIntroSec": .int(30)])], profileName: profileName)
        let spy = SettingsPageSpy(pages: [page(t1, rows: [row(url, ["skipIntroSec": .int(30)])])])

        await runSettingsSync(spy)

        let pushes = await spy.pushedBatches
        XCTAssertEqual(pushes, [[url: ["skipIntroSec": .int(45)]]])
        // The legacy migration: an existing device re-asserts its own change, push before pull, as
        // before. It is not a fresh device, so it does not pull first.
        let calls = await spy.calls
        XCTAssertEqual(calls, ["push", "pull"], "an unowned record with entries keeps push-then-pull")
    }

    /// The sync contract's legacy guard (`proFirstSyncCompleted_`) marks an existing device even with no
    /// per-podcast record: 26.8 keeps none, and a Sync-tier device never had one confirmed. Such a device keeps the
    /// shipped first per-podcast sync (push the device's overrides, then pull), whichever settings step of this build runs
    /// first, including the background path's global reconcile, which marks the guard itself. Only a device with no record
    /// for this account and no guard from before this build pulls first; a device with an owned record is in steady state.
    /// The device holds 30 for skipIntroSec and alone holds skipOutroSec 10; the account holds 45; the strategy is `ask`.
    func test_aDeviceWithTheLegacyFirstSyncGuard_keepsTheShippedFirstPerPodcastSync_andOnlyAFreshDevicePullsFirst_table() async throws {
        enum Device {
            case pro26_8, pro26_8FirstSyncBackgroundOnly, syncTierThenPro, freshInstallFirstSyncBackgroundOnly, alreadyMigrated
        }
        let rows: [(device: Device, legacy: Bool)] = [
            (.pro26_8, true), (.pro26_8FirstSyncBackgroundOnly, true), (.syncTierThenPro, true),
            (.freshInstallFirstSyncBackgroundOnly, false), (.alreadyMigrated, true),
        ]
        for (index, entry) in rows.enumerated() {
            let label = "\(entry.device)"
            for key in keysToRemove { UserDefaults.standard.removeObject(forKey: key) }
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            let profile = ServerProfile(id: localProfileId, name: "Delta", baseUrl: "https://api.yourpods.app",
                                        username: "test", deviceId: "test-device",
                                        profileType: .yourpodsPro, proProfileName: profileName)
            defaults.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
            defaults.set(localProfileId, forKey: "activeProfileId")
            settings = SettingsManager.withTestAccounts(defaults: defaults)
            manager.settingsManager = settings
            manager.subscriptions.removeAll()
            let show = subscribe("https://example.com/legacy-guard-\(index).xml", skipIntroSeconds: 30)
            show.settings?.skipOutroSeconds = 10
            let globalOnly = ProProfileSettings(profileName: profileName, payload: [:], updatedAt: nil)
            let spy = SettingsPageSpy(pages: [page(t1, rows: [row(show.url, ["skipIntroSec": .int(45)])]), page(t2)])

            switch entry.device {
            case .pro26_8:
                // A shipped build's guard; this build's sync runs the global step (which claims first), then the per-podcast one.
                defaults.set(true, forKey: "proFirstSyncCompleted_\(profileName!)")
                await spy.setGlobalProfile([:])
            case .pro26_8FirstSyncBackgroundOnly:
                defaults.set(true, forKey: "proFirstSyncCompleted_\(profileName!)")
                _ = settings.applyFromProfile(globalOnly, profileName: profileName)   // the background path's global reconcile
            case .syncTierThenPro:
                defaults.set(true, forKey: "proFirstSyncCompleted_\(profileName!)")
                settings.recordProVerdict(isPro: false)
                settings.proSettingsReadGated = true
                _ = settings.applyFromProfile(nil, profileName: profileName)          // the global read answered 402
                let free = SettingsPageSpy(pages: [])
                await runSettingsSync(free)
                let freeCalls = await free.calls
                XCTAssertEqual(freeCalls, [], "\(label): precondition, a Sync-tier account sends no per-podcast request")
                settings.recordProVerdict(isPro: true)
            case .freshInstallFirstSyncBackgroundOnly:
                _ = settings.applyFromProfile(globalOnly, profileName: profileName)   // marks the guard, from this build
                XCTAssertTrue(settings.proFirstSyncCompleted(profileName: profileName), "\(label): precondition")
            case .alreadyMigrated:
                defaults.set(true, forKey: "proFirstSyncCompleted_\(profileName!)")
                defaults.set(SettingsManager.testAccountKey("test"), forKey: "proSettingsBaseAccount_\(profileName!)")
                UserDefaults.standard.set(SettingsManager.testAccountKey("test"), forKey: "proPodcastSettingsBaseAccount_\(profileName!)")
                manager.commitPodcastSettingsPush([(podcastUrl: show.url, payload: ["skipIntroSec": .int(20)])], profileName: profileName)
            }

            await runSettingsSync(spy)

            let calls = await spy.calls
            let pushes = await spy.pushedBatches
            if entry.legacy {
                XCTAssertEqual(calls, ["push", "pull"], "\(label): the device's overrides go out before the pull, as the shipped build did")
                XCTAssertEqual(show.settings?.skipIntroSeconds, 30, "\(label): the value set on this device is kept")
                XCTAssertEqual(pushes, [[show.url: ["skipIntroSec": .int(30), "skipOutroSec": .int(10)]]], "\(label)")
            } else {
                XCTAssertEqual(calls, ["pull", "push"], "\(label): a fresh install of this build reads the account first")
                XCTAssertEqual(show.settings?.skipIntroSeconds, 45, "\(label): ask takes the account's value for a key both hold")
                XCTAssertEqual(pushes, [[show.url: ["skipOutroSec": .int(10)]]], "\(label): only the key the device alone holds")
            }
        }
    }

    // MARK: - A device with no base for this account pulls before its first push

    /// Every value of every push, flattened: a `null` anywhere in it would delete a key on this endpoint.
    private func nulls(in pushes: [[String: [String: AnyCodableValue]]]) -> [String] {
        pushes.flatMap { batch in batch.flatMap { url, payload in payload.filter { $0.value == .null }.map { "\(url) \($0.key)" } } }
    }

    /// A fresh device (no record and no owner for this account, and no legacy record): the first sync reads the account's
    /// document before it pushes anything. The push that follows in the same sync carries only the keys the device alone
    /// holds, sparse, with no `null`; a key only the account holds is adopted.
    func test_aFreshDevice_pullsBeforeItsFirstPush_thenPushesOnlyTheKeysItAloneHolds_withNoNull() async throws {
        let shared = subscribe("https://example.com/fresh-shared.xml", skipIntroSeconds: 30)
        let deviceOnly = subscribe("https://example.com/fresh-device-only.xml", skipIntroSeconds: 15)
        let accountOnly = subscribe("https://example.com/fresh-account-only.xml")
        let spy = SettingsPageSpy(pages: [page(t1, rows: [row(shared.url, ["skipOutroSec": .int(20)]),
                                                          row(accountOnly.url, ["skipIntroSec": .int(40)])]),
                                          page(t2)])

        await runSettingsSync(spy)

        let calls = await spy.calls
        XCTAssertEqual(calls, ["pull", "push"], "the account's document is read before anything is pushed")
        let pushes = await spy.pushedBatches
        XCTAssertEqual(pushes, [[shared.url: ["skipIntroSec": .int(30)], deviceOnly.url: ["skipIntroSec": .int(15)]]],
                       "only the keys the device alone holds go out, sparse")
        XCTAssertEqual(shared.settings?.skipIntroSeconds, 30)
        XCTAssertEqual(shared.settings?.skipOutroSeconds, 20, "a key only the account holds is adopted")
        XCTAssertEqual(accountOnly.settings?.skipIntroSeconds, 40)

        await runSettingsSync(spy)
        let allPushes = await spy.pushedBatches
        XCTAssertEqual(allPushes.count, 1, "the next sync has nothing left to push: \(allPushes)")
        XCTAssertEqual(nulls(in: allPushes), [], "no null across the first two syncs")
    }

    /// Review m3: a cancel during a fresh device's first per-podcast pull pushes nothing and leaves that pull owed, so the next
    /// sync still reads the account in full before it pushes. Rows: a thrown cancellation, a cancel that lands in the pull and
    /// is not thrown (the gate before the apply), and a cancel that lands while the page is applied (the gate after it).
    func test_aCancelDuringAFreshDevicesFirstPull_pushesNothing_andTheFirstPullStaysOwed() async throws {
        enum Cancel { case thrown, inThePull, duringTheApply }
        for (index, cancel) in [Cancel.thrown, .inThePull, .duringTheApply].enumerated() {
            for key in keysToRemove { UserDefaults.standard.removeObject(forKey: key) }
            manager.subscriptions.removeAll()
            let show = subscribe("https://example.com/fresh-cancel-\(index).xml", skipIntroSeconds: 30)
            show.settings?.skipOutroSeconds = 10
            let cancelBox = CancelBox()
            let failure: SettingsPageSpy.Failure? = switch cancel {
            case .thrown: .throwsCancellation
            case .inThePull: .cancelsTheCaller
            case .duringTheApply: nil
            }
            let cancelled = SettingsPageSpy(pages: [page(t1, rows: [row(show.url, ["skipIntroSec": .int(45)])])],
                                            failure: failure, cancelBox: cancelBox)
            if cancel == .duringTheApply {
                withObservationTracking({ _ = show.settings }, onChange: { cancelBox.task?.cancel() })
            }

            cancelBox.task = Task { await ProSyncOrchestrator(client: cancelled).syncSettings(settingsManager: settings, podcastManager: manager) }
            await cancelBox.task?.value

            XCTAssertEqual(cancelBox.task?.isCancelled, true, "\(cancel): precondition, the sync was cancelled")
            let cancelledCalls = await cancelled.calls
            XCTAssertEqual(cancelledCalls, ["pull"], "\(cancel): a cancelled first pull pushes nothing")
            let next = SettingsPageSpy(pages: [page(t2, rows: [row(show.url, ["skipIntroSec": .int(45)])])])
            await runSettingsSync(next)
            let nextCalls = await next.calls
            let nextSince = await next.requestedSince
            XCTAssertEqual(nextCalls, ["pull", "push"], "\(cancel): the next sync still reads the account before it pushes")
            XCTAssertEqual(nextSince, [nil], "\(cancel): in full")
            let pushes = await next.pushedBatches
            XCTAssertEqual(pushes, [[show.url: ["skipOutroSec": .int(10)]]], "\(cancel): then only the key the device alone holds")
        }
    }

    /// The three-way merge with an empty base, on the account's first sync on this device: a key both sides hold is a conflict, settled
    /// by the listener's `syncConflictStrategy` exactly as the global merge settles one (`serverWins` and `ask` take the
    /// account's value, `deviceWins` keeps the device's and pushes it); a key only the device holds is kept and pushed; a key
    /// only the account holds is adopted, on a show with overrides here and on one without. No `null`, and nothing left to push
    /// after. After a switch from another account (its record dropped), the strategy settles disagreement between this account's own devices, not leftovers from another account, so the
    /// account's value wins for a key both hold under every strategy, also when its first pull lands only on a later sync; and
    /// the key only the device holds is carried from that account, so it is kept here and never pushed.
    func test_anAccountsFirstSync_settlesAKeyBothHold_byTheStrategy_orForTheAccountAfterASwitch_table() async throws {
        let cases: [(strategy: SyncStrategy, afterSwitch: Bool, deviceKeepsBoth: Bool)] = [
            (.serverWins, false, false), (.ask, false, false), (.deviceWins, false, true),
            (.serverWins, true, false), (.ask, true, false), (.deviceWins, true, false),
        ]
        for (index, entry) in cases.enumerated() {
            for key in keysToRemove { UserDefaults.standard.removeObject(forKey: key) }
            settings.syncConflictStrategy = entry.strategy
            let label = "\(entry.strategy), \(entry.afterSwitch ? "after a switch" : "same account")"
            // skipIntroSec: both hold it (30 here, 45 on the account); skipOutroSec: only the device; skipForwardSec: only the
            // account. The second show has no override here, and the account holds one for it.
            let show = subscribe("https://example.com/strategy-\(index).xml", skipIntroSeconds: 30)
            show.settings?.skipOutroSeconds = 10
            let bare = subscribe("https://example.com/strategy-bare-\(index).xml")
            if entry.afterSwitch {
                // Account A confirmed the device's values; then B is signed in, and B's first pull fails once.
                try signIn("a@example.com")
                await runSettingsSync(SettingsPageSpy(pages: [page(t1)]))
                try signIn("b@example.com")
                let failing = SettingsPageSpy(pages: [], failure: .network)
                await runSettingsSync(failing)
                let failedCalls = await failing.calls
                XCTAssertEqual(failedCalls, ["pull"], "\(label): precondition, B's failed first pull pushes nothing")
            } else {
                try signIn("test")
            }
            let spy = SettingsPageSpy(pages: [page(t1, rows: [row(show.url, ["skipIntroSec": .int(45), "skipForwardSec": .int(60)]),
                                                              row(bare.url, ["skipIntroSec": .int(40)])]),
                                              page(t2)])

            await runSettingsSync(spy)

            let calls = await spy.calls
            XCTAssertEqual(calls, entry.afterSwitch ? ["pull"] : ["pull", "push"], "\(label): pull, merge, then push what is owed")
            XCTAssertEqual(show.settings?.skipIntroSeconds, entry.deviceKeepsBoth ? 30 : 45, "\(label): the key both hold")
            XCTAssertEqual(show.settings?.skipOutroSeconds, 10, "\(label): the key only the device holds is kept")
            XCTAssertEqual(show.settings?.skipForwardSeconds, 60, "\(label): the key only the account holds is adopted")
            XCTAssertEqual(bare.settings?.skipIntroSeconds, 40, "\(label): a show with no override here adopts the account's")
            var expected: [String: AnyCodableValue] = entry.afterSwitch ? [:] : ["skipOutroSec": .int(10)]
            if entry.deviceKeepsBoth { expected["skipIntroSec"] = .int(30) }
            let pushes = await spy.pushedBatches
            XCTAssertEqual(pushes, expected.isEmpty ? [] : [[show.url: expected]],
                           "\(label): the push carries what the device holds and keeps, sparse")

            await runSettingsSync(spy)
            let allPushes = await spy.pushedBatches
            XCTAssertEqual(allPushes.count, expected.isEmpty ? 0 : 1, "\(label): nothing is left to push: \(allPushes)")
            XCTAssertEqual(nulls(in: allPushes), [], "\(label): no null")
            manager.subscriptions.removeAll()
        }
    }

    /// On a fresh device's first sync, an account value this build cannot read (a skip distance outside 1–300) or
    /// does not know (an out-of-vocabulary `autopilot` word) is never a conflict and never rewritten, under
    /// any strategy: the unreadable one leaves the device's own value in place and unpushed; the unknown word is held as the
    /// account's (the show reads its default), as the global merge holds one. Nothing is pushed for either, then or after.
    func test_aFreshDevicesFirstSync_neverRewritesAnAccountValueItCannotRead_table() async throws {
        for (index, strategy) in [SyncStrategy.serverWins, .ask, .deviceWins].enumerated() {
            for key in keysToRemove { UserDefaults.standard.removeObject(forKey: key) }
            settings.syncConflictStrategy = strategy
            let show = subscribe("https://example.com/unreadable-\(index).xml")
            var overrides = PodcastSettings()
            overrides.skipForwardSeconds = 30
            overrides.autoQueueMode = .priority
            show.settings = overrides
            let spy = SettingsPageSpy(pages: [page(t1, rows: [row(show.url, ["skipForwardSec": .int(900),
                                                                             "autopilot": .string("someNewMode")])]),
                                              page(t2)])

            await runSettingsSync(spy)
            await runSettingsSync(spy)

            XCTAssertEqual(show.settings?.skipForwardSeconds, 30, "\(strategy): the device keeps its own skip distance")
            XCTAssertNil(show.settings?.autoQueueMode, "\(strategy): the unknown word is held; the show reads its default")
            let pushes = await spy.pushedBatches
            XCTAssertTrue(pushes.allSatisfy { $0[show.url] == nil }, "\(strategy): neither value is rewritten: \(pushes)")
            manager.subscriptions.removeAll()
        }
    }

    /// One strategy per sync: the global step may adopt the account's stored `syncConflictStrategy`, but both settings steps
    /// settle their conflicts by the strategy this device had when the sync began, so they never disagree within one cycle.
    /// Here the device is on the default (`ask`), the account stores `deviceWins`, and both hold a per-show key.
    func test_bothSettingsSteps_settleByTheStrategyTheSyncBeganWith() async throws {
        let show = subscribe("https://example.com/strategy-capture.xml", skipIntroSeconds: 30)
        let spy = SettingsPageSpy(pages: [page(t1, rows: [row(show.url, ["skipIntroSec": .int(45)])])])
        await spy.setGlobalProfile(["syncConflictStrategy": .string("deviceWins")])

        await runSettingsSync(spy)

        XCTAssertEqual(settings.syncConflictStrategy, .deviceWins, "precondition: the global step adopted the account's strategy")
        XCTAssertEqual(show.settings?.skipIntroSeconds, 45, "the per-show conflict is settled by ask, the strategy the sync began with")
        let pushes = await spy.pushedBatches
        XCTAssertTrue(pushes.allSatisfy { $0[show.url] == nil }, "nothing is pushed over the account's value: \(pushes)")
    }

    /// Review m7: the previous account never confirmed a per-show value (it was Sync tier, so the per-podcast step never ran
    /// past the tier gate), so its record is empty. The new account still has no base on this device, and its first sync
    /// pulls before it pushes, so the device's override never lands over a value the account holds. A's record was dropped,
    /// so this is a switch: what the device alone holds is carried from A and is not pushed.
    func test_anotherAccountThatConfirmedNothing_stillLeavesTheNewAccountToPullFirst() async throws {
        try signIn("a@example.com")
        let show = subscribe("https://example.com/m7.xml", skipIntroSeconds: 30)
        settings.recordProVerdict(isPro: false)
        let accountA = SettingsPageSpy(pages: [])
        await runSettingsSync(accountA)
        let accountACalls = await accountA.calls
        XCTAssertEqual(accountACalls, [], "precondition: a Sync-tier account sends no per-podcast request")

        try signIn("b@example.com")
        settings.recordProVerdict(isPro: true)
        let accountB = SettingsPageSpy(pages: [page(t1, rows: [row(show.url, ["skipOutroSec": .int(20)])])])
        await runSettingsSync(accountB)

        let calls = await accountB.calls
        XCTAssertEqual(calls, ["pull"], "account B's document is read, and nothing carried from account A is pushed into it")
        let pushes = await accountB.pushedBatches
        XCTAssertEqual(pushes, [])
        XCTAssertEqual(show.settings?.skipIntroSeconds, 30, "the device keeps its override")
    }

    // MARK: - The account's first successful read

    /// How the account's first successful read is reached: at once, or after reads that did not land.
    private enum FirstRead: CaseIterable {
        case landsFirstTime
        /// The account is Sync tier for two syncs (the global read answers 402, so the tier gate stops the per-podcast step),
        /// then Pro.
        case after402
        /// Both reads fail once without an answer.
        case afterAFailure
        /// The global read lands; the per-podcast read answers 402 once (the verdict was not known before it).
        case afterAPerShow402
    }

    /// A fresh device for one table row: the test's local profile, signed in to the default account, on settings defaults of its own.
    private func resetDevice() throws {
        for key in keysToRemove { UserDefaults.standard.removeObject(forKey: key) }
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(localProfileId, forKey: "activeProfileId")
        settings = SettingsManager.withTestAccounts(defaults: defaults)
        manager.settingsManager = settings
        manager.subscriptions.removeAll()
        try signIn("test")
    }

    /// Through both settings steps: an account's first pull is its first
    /// SUCCESSFUL read. A 402 (the account is Sync tier) or a failed read is not one: nothing is sent while it lasts (what a
    /// free account sends does not grow), and after a switch from another account the switch survives it, so the read that
    /// lands later settles every key both sides hold to the account's value under every strategy. A same-account fresh device
    /// keeps the strategy rule. Keys: globally `playbackSpeed` both hold (1.7 here, 1.25 on the account), `appBadgeEnabled` and
    /// `sleepTimerAutoEnabled` only the device, `skipForwardSec` only the account; per show `skipIntroSec` both (30 / 45),
    /// `skipOutroSec` only the device, `skipForwardSec` only the account. A later sync then has nothing to push and changes
    /// nothing here.
    ///
    /// Values carried from another account are never pushed. After a switch the keys only the device
    /// holds stay here, applied and unsent, so the account's first successful sync sends no PATCH at all; and the account
    /// still lacking them on the later sync (a sleep key globally, a show row without the key per show) is not read as the
    /// account deleting them. A same-account fresh device still seeds them, sparse.
    func test_theAccountsFirstSuccessfulRead_settlesEveryKey_whateverReadsFailedBeforeIt_table() async throws {
        var rows: [(strategy: SyncStrategy, afterSwitch: Bool, firstRead: FirstRead)] = []
        for strategy in [SyncStrategy.serverWins, .ask, .deviceWins] {
            for afterSwitch in [false, true] {
                for firstRead in FirstRead.allCases { rows.append((strategy, afterSwitch, firstRead)) }
            }
        }
        for (index, entry) in rows.enumerated() {
            let label = "\(entry.strategy), \(entry.afterSwitch ? "after a switch" : "same account, fresh"), \(entry.firstRead)"
            try resetDevice()
            settings.syncConflictStrategy = entry.strategy
            settings.playbackSpeed = 1.7
            settings.appBadgeEnabled = true
            settings.sleepTimerAutoEnabled = true
            let url = "https://example.com/first-read-\(index).xml"
            let show = subscribe(url, skipIntroSeconds: 30)
            show.settings?.skipOutroSeconds = 10
            if entry.afterSwitch {
                try signIn("a@example.com")
                let accountA = SettingsPageSpy(pages: [page(t1)])
                await accountA.setGlobalProfile([:])
                await runSettingsSync(accountA)
                XCTAssertTrue(settings.proFirstSyncCompleted(profileName: profileName), "\(label): precondition, account A reconciled")
                try signIn("b@example.com")
            }
            let accountWins = entry.afterSwitch || entry.strategy != .deviceWins
            // After a switch the keys only the device holds are carried from the other account, so nothing is
            // pushed at all; a same-account fresh device seeds them, sparse.
            var expectedGlobal: [String: AnyCodableValue] = entry.afterSwitch ? [:]
                : ["appBadgeEnabled": .bool(true), "sleepTimerAutoEnabled": .bool(true)]
            if !accountWins { expectedGlobal["playbackSpeed"] = .double(1.7) }
            var expectedPerShow: [String: AnyCodableValue] = entry.afterSwitch ? [:] : ["skipOutroSec": .int(10)]
            if !accountWins { expectedPerShow["skipIntroSec"] = .int(30) }
            let accountPayload: [String: AnyCodableValue] = ["skipIntroSec": .int(45), "skipForwardSec": .int(60)]
            // The later sync's page is what the account then holds: its own values and whatever this device pushed into it.
            let accountB = SettingsPageSpy(pages: [page(t2, rows: [row(url, accountPayload)]),
                                                   page(t3, rows: [row(url, accountPayload.merging(expectedPerShow) { _, pushed in pushed })])])
            // The strategy key converges, so it is never the subject here.
            await accountB.setGlobalProfile(["playbackSpeed": .double(1.25), "skipForwardSec": .int(60),
                                             "syncConflictStrategy": .string(entry.strategy.rawValue)])
            // The offline same-account fresh device stays open and out of scope: its failed global read still
            // PATCHes the keys set here, so the global half of that row is not this test's subject.
            let checksGlobal = entry.afterSwitch || entry.firstRead != .afterAFailure

            switch entry.firstRead {
            case .landsFirstTime:
                break
            case .after402:
                await accountB.setGlobalReadFailure(.subscriptionRequired)
                await runSettingsSync(accountB)
                await runSettingsSync(accountB)
                await accountB.setGlobalReadFailure(nil)
                let gatedPatches = await accountB.globalPatches
                let gatedCalls = await accountB.calls
                XCTAssertEqual(gatedPatches, [], "\(label): a Sync-tier account is sent no global PATCH")
                XCTAssertEqual(gatedCalls, [], "\(label): and no per-podcast request")
                XCTAssertEqual(settings.proFirstSyncCompleted(profileName: profileName), !entry.afterSwitch,
                               "\(label): after a switch a 402 is not the account's first read, which stays owed")
            case .afterAFailure:
                await accountB.setGlobalReadFailure(.network)
                await accountB.setFailure(.network)
                await runSettingsSync(accountB)
                await accountB.setGlobalReadFailure(nil)
                await accountB.setFailure(nil)
                let failedCalls = await accountB.calls
                XCTAssertEqual(failedCalls, ["pull"], "\(label): a failed first per-podcast pull pushes nothing")
                if entry.afterSwitch {
                    let failedPatches = await accountB.globalPatches
                    XCTAssertEqual(failedPatches, [], "\(label): no global PATCH before the account has been read")
                    XCTAssertFalse(settings.proFirstSyncCompleted(profileName: profileName), "\(label): the first reconcile stays owed")
                }
            case .afterAPerShow402:
                await accountB.setFailure(.subscriptionRequired)
                await runSettingsSync(accountB)
                await accountB.setFailure(nil)
                let gatedCalls = await accountB.calls
                XCTAssertEqual(gatedCalls, ["pull"], "\(label): the per-podcast read's 402 stops the step before any PATCH")
            }

            await runSettingsSync(accountB)

            if checksGlobal {
                XCTAssertEqual(settings.playbackSpeed, accountWins ? 1.25 : 1.7, accuracy: 0.001, "\(label): the global key both hold")
                XCTAssertEqual(settings.skipForwardSeconds, 60, "\(label): the global key only the account holds is adopted")
                XCTAssertTrue(settings.proFirstSyncCompleted(profileName: profileName), "\(label): the first reconcile is done")
            }
            XCTAssertEqual(show.settings?.skipIntroSeconds, accountWins ? 45 : 30, "\(label): the per-show key both hold")
            XCTAssertEqual(show.settings?.skipForwardSeconds, 60, "\(label): the per-show key only the account holds is adopted")

            await runSettingsSync(accountB)

            XCTAssertTrue(settings.appBadgeEnabled, "\(label): the global keys only the device holds are kept here")
            XCTAssertTrue(settings.sleepTimerAutoEnabled, "\(label)")
            XCTAssertEqual(show.settings?.skipOutroSeconds, 10, "\(label): the per-show key only the device holds is kept here")
            XCTAssertEqual(show.settings?.skipIntroSeconds, accountWins ? 45 : 30, "\(label): a later sync changes nothing")
            if checksGlobal {
                XCTAssertEqual(settings.playbackSpeed, accountWins ? 1.25 : 1.7, accuracy: 0.001, "\(label): a later sync changes nothing")
                let globalPatches = await accountB.globalPatches
                XCTAssertEqual(globalPatches, expectedGlobal.isEmpty ? [] : [expectedGlobal],
                               "\(label): one global PATCH at most, sparse, and nothing left for the later sync")
            }
            let pushes = await accountB.pushedBatches
            XCTAssertEqual(pushes, expectedPerShow.isEmpty ? [] : [[url: expectedPerShow]],
                           "\(label): one per-podcast PATCH at most, sparse, and nothing left for the later sync")
            XCTAssertEqual(nulls(in: pushes), [], "\(label): no null")
            if entry.afterSwitch {
                let calls = await accountB.calls
                XCTAssertFalse(calls.contains("push"), "\(label): no per-podcast PATCH at all: \(calls)")
            }
        }
    }

    /// A switch the global step saw but the per-podcast step never did. Only background syncs (the global step
    /// alone) ran under account A on this build, so the per-podcast record still has no owner when the listener switches to B.
    /// B's first per-podcast sync must still be a post-switch first pull: not the legacy adoption of A's record (push-first and
    /// steady state against it, which clears a shared value B's row omits), and not the same-account fresh rule
    /// (which lets `deviceWins` push A-era values over B's). B's value wins for a key both hold; a key only the device holds stays
    /// here, unsent. Rows: a shipped device whose unowned record holds A's confirmed values, and a fresh install
    /// whose record is empty; and the shipped device again with B's own first sync background-only too, so the stamp the
    /// global step left has to last until a foreground sync. The strategy is `deviceWins`, the one under which the fresh rule
    /// would differ.
    func test_aSwitchOnlyTheGlobalStepSaw_isStillASwitchForThePerPodcastStep_table() async throws {
        let rows: [(shippedRecord: Bool, bFirstInBackground: Bool)] = [(true, false), (false, false), (true, true)]
        for (index, entry) in rows.enumerated() {
            let shippedRecord = entry.shippedRecord
            let label = (shippedRecord ? "shipped device, unowned record" : "fresh install, empty record")
                + (entry.bFirstInBackground ? ", B's first sync in the background" : "")
            try resetDevice()
            settings.syncConflictStrategy = .deviceWins
            let url = "https://example.com/global-only-switch-\(index).xml"
            let show = subscribe(url, skipIntroSeconds: 30)
            show.settings?.skipOutroSeconds = 10
            let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            if shippedRecord {
                suite.set(true, forKey: "proFirstSyncCompleted_\(profileName!)")
                manager.commitPodcastSettingsPush([(podcastUrl: url, payload: ["skipIntroSec": .int(30), "skipOutroSec": .int(10)])],
                                                  profileName: profileName)
            }
            // Account A, background only: the global reconcile runs, step 1b never does.
            try signIn("a@example.com")
            _ = settings.applyFromProfile(ProProfileSettings(profileName: profileName, payload: ["syncConflictStrategy": .string("deviceWins")],
                                                             updatedAt: nil), profileName: profileName)
            XCTAssertNil(UserDefaults.standard.string(forKey: "proPodcastSettingsBaseAccount_\(profileName!)"),
                         "\(label): precondition, the per-podcast step never claimed for account A")

            try signIn("b@example.com")
            let accountRow = row(url, ["skipIntroSec": .int(45)])
            let accountB = SettingsPageSpy(pages: [page(t1, rows: [accountRow]), page(t2, rows: [accountRow])])
            await accountB.setGlobalProfile(["syncConflictStrategy": .string("deviceWins")])
            if entry.bFirstInBackground {
                _ = settings.applyFromProfile(ProProfileSettings(profileName: profileName, payload: ["syncConflictStrategy": .string("deviceWins")],
                                                                 updatedAt: nil), profileName: profileName)
            }
            await runSettingsSync(accountB)

            let calls = await accountB.calls
            XCTAssertEqual(calls, ["pull"], "\(label): B's first per-podcast sync reads first and pushes nothing")
            XCTAssertEqual(show.settings?.skipIntroSeconds, 45, "\(label): B's value wins for the key both hold")
            XCTAssertEqual(show.settings?.skipOutroSeconds, 10, "\(label): the key only the device holds is not cleared")

            await runSettingsSync(accountB)
            let pushes = await accountB.pushedBatches
            XCTAssertEqual(pushes, [], "\(label): and is never pushed into B")
            XCTAssertEqual(show.settings?.skipOutroSeconds, 10, "\(label): nor cleared by a later pull that omits it")
        }
    }

    /// How account B leaves `syncConflictStrategy` unset: the three forms the Nextcloud bridge reads as unset.
    private enum UnsetStrategy: CaseIterable { case absent, storedNull, emptyString }

    /// The default settings profile's per-test keys, for a test that needs the name the Nextcloud bridge reads (the strategy seed
    /// stores nothing on a fork).
    private func useTheDefaultProfileName() {
        profileName = "yourpodssync"
        keysToRemove += ["proPodcastSettingsBase_yourpodssync", "proPodcastSettingsBasePromotions_yourpodssync",
                         "proPodcastSettingsBaseAccount_yourpodssync", "proPodcastSettingsFirstPullOwed_yourpodssync",
                         "proPodcastSettingsFirstPullAfterSwitch_yourpodssync",
                         "proPodcastSettingsCarriedFromAnotherAccount_yourpodssync", cursorKey(localProfileId, "yourpodssync")]
    }

    /// Values carried from another account are never pushed. The carried values go
    /// into B's merge base unsent, so they are not dirty: a change the listener makes on B goes out sparse as usual (a carried
    /// sleep key is not wiped by a "B removed it" conflict on the way), and a value set back to exactly the carried one sends
    /// nothing (accepted by design). `syncConflictStrategy` is the one key not carried: with B leaving it unset, the device
    /// goes back to `ask` and the strategy seed stores that for B, once, in B's first sync.
    func test_afterASwitch_aCarriedValue_staysUnsent_untilTheListenerChangesItOnTheNewAccount_table() async throws {
        useTheDefaultProfileName()
        var rows: [(strategy: SyncStrategy, unset: UnsetStrategy)] = []
        for strategy in [SyncStrategy.serverWins, .ask, .deviceWins] {
            for unset in UnsetStrategy.allCases { rows.append((strategy, unset)) }
        }
        for (index, entry) in rows.enumerated() {
            let label = "\(entry.strategy), B's strategy \(entry.unset)"
            try resetDevice()
            settings.syncConflictStrategy = entry.strategy
            settings.sleepTimerAutoEnabled = true
            let url = "https://example.com/carried-\(index).xml"
            let show = subscribe(url, skipIntroSeconds: 30)
            show.settings?.skipOutroSeconds = 10
            // Account A holds every value the device has, its strategy included, so nothing PATCHes the strategy under A.
            try signIn("a@example.com")
            let accountA = SettingsPageSpy(pages: [page(t1, rows: [row(url, ["skipIntroSec": .int(30), "skipOutroSec": .int(10)])])])
            await accountA.setGlobalProfile(["syncConflictStrategy": .string(entry.strategy.rawValue), "sleepTimerAutoEnabled": .bool(true)])
            await runSettingsSync(accountA)
            let storedKey = SettingsManager.conflictStrategyStoredKey(profileId: localProfileId)
            let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            XCTAssertFalse(suite.bool(forKey: storedKey), "\(label): precondition, no PATCH stored the strategy under account A")

            try signIn("b@example.com")
            var accountGlobal: [String: AnyCodableValue] = ["playbackSpeed": .double(1.0)]
            switch entry.unset {
            case .absent: break
            case .storedNull: accountGlobal["syncConflictStrategy"] = .null
            case .emptyString: accountGlobal["syncConflictStrategy"] = .string("")
            }
            let accountRow = row(url, ["skipIntroSec": .int(30)])
            let accountB = SettingsPageSpy(pages: [page(t2, rows: [accountRow]), page(t3, rows: [accountRow]), page(t3, rows: [accountRow])])
            await accountB.setGlobalProfile(accountGlobal)
            await runSettingsSync(accountB)

            var patches = await accountB.globalPatches
            var pushes = await accountB.pushedBatches
            XCTAssertEqual(patches, [["syncConflictStrategy": .string("ask")]],
                           "\(label): B's first sync sends no carried key; its one PATCH is the strategy seed storing `ask` for B")
            XCTAssertEqual(pushes, [], "\(label): and no per-podcast PATCH")
            XCTAssertEqual(settings.syncConflictStrategy, .ask, "\(label): the strategy is not carried: the device is back on `ask`")
            XCTAssertTrue(settings.sleepTimerAutoEnabled, "\(label)")
            XCTAssertEqual(show.settings?.skipOutroSeconds, 10, "\(label)")

            // Changed and set back to exactly the carried values before the next sync: nothing goes out.
            settings.sleepTimerAutoEnabled = false
            settings.sleepTimerAutoEnabled = true
            show.settings?.skipOutroSeconds = 20
            show.settings?.skipOutroSeconds = 10
            await runSettingsSync(accountB)
            patches = await accountB.globalPatches
            pushes = await accountB.pushedBatches
            XCTAssertEqual(patches, [["syncConflictStrategy": .string("ask")]],
                           "\(label): a value set back to the carried one sends nothing")
            XCTAssertEqual(pushes, [], "\(label)")

            // The listener changes them on B: each goes out, sparse, and the strategy reaches the account. `serverWins` is a
            // strategy under which a "B removed it" conflict would have won.
            settings.syncConflictStrategy = .serverWins
            settings.sleepTimerAutoEnabled = false
            show.settings?.skipOutroSeconds = 20
            await runSettingsSync(accountB)
            patches = await accountB.globalPatches
            pushes = await accountB.pushedBatches
            XCTAssertEqual(patches.count, 2, "\(label): one PATCH for the changes made on B: \(patches)")
            XCTAssertEqual(patches.last?["syncConflictStrategy"], .string("serverWins"), "\(label): the listener's own strategy for B")
            XCTAssertEqual(patches.last?["sleepTimerAutoEnabled"], .bool(false), "\(label): a carried sleep key changed on B goes out")
            XCTAssertFalse(settings.sleepTimerAutoEnabled, "\(label): and is not wiped by a 'B removed it' conflict")
            XCTAssertEqual(pushes, [[url: ["skipOutroSec": .int(20)]]], "\(label): the per-show change goes out, sparse")
            XCTAssertEqual(settings.syncConflictStrategy, .serverWins, "\(label)")
        }
    }

    /// What account B stores for `syncConflictStrategy` on the default settings profile.
    private enum StoredStrategy: CaseIterable {
        case absent, storedNull, emptyString, ask, serverWins, deviceWins

        var strategy: SyncStrategy? {
            switch self {
            case .absent, .storedNull, .emptyString: nil
            case .ask: .ask
            case .serverWins: .serverWins
            case .deviceWins: .deviceWins
            }
        }

        func store(in global: inout [String: AnyCodableValue]) {
            switch self {
            case .absent: break
            case .storedNull: global["syncConflictStrategy"] = .null
            case .emptyString: global["syncConflictStrategy"] = .string("")
            case .ask, .serverWins, .deviceWins: global["syncConflictStrategy"] = .string(strategy?.rawValue ?? "")
            }
        }
    }

    /// The server's rule for the strategy after a switch: "After a switch, the
    /// strategy is the one key the device does not carry. If B has a stored value, B's value wins. If B stores none (absent,
    /// null or ""), the device goes back to the built-in `ask`, and the strategy-seed push stores `ask` for B, once per account. A's
    /// choice is never sent." The device stored its strategy for account A first (the seed's marker is set), and still stores
    /// `ask` once for B: the marker is per account. A second sync sends nothing.
    ///
    /// When: the device goes back to `ask` as soon as the switch is detected, in
    /// the first sync under B, before B has been read. While B's reads answer 402 or fail it is on `ask` and nothing is sent.
    /// A strategy the listener picks on B in that window is B's own: it survives B's first successful read when B stores none,
    /// and is what the strategy seed stores; when B stores a value, B's value wins (the post-switch first read takes the account's value for
    /// every key both hold). A same-account fresh device is unchanged: it keeps its strategy unless the account's value wins by
    /// the strategy rule, and the strategy seed stores it when the account has none.
    func test_afterASwitch_theStrategyIsNotCarried_BsValueWins_orTheDeviceGoesBackToAskAndStoresItOnce_table() async throws {
        useTheDefaultProfileName()
        var rows: [(device: SyncStrategy, afterSwitch: Bool, stored: StoredStrategy, firstRead: FirstRead, pick: SyncStrategy?)] = []
        for device in [SyncStrategy.ask, .serverWins, .deviceWins] {
            for stored in StoredStrategy.allCases {
                rows.append((device, true, stored, .landsFirstTime, nil))
                for firstRead in [FirstRead.after402, .afterAFailure] {
                    for pick in [nil, SyncStrategy.deviceWins] { rows.append((device, true, stored, firstRead, pick)) }
                }
                rows.append((device, false, stored, .landsFirstTime, nil))
            }
        }
        for entry in rows {
            let label = "\(entry.device), \(entry.afterSwitch ? "after a switch" : "same account, fresh"), B stores \(entry.stored), "
                + "\(entry.firstRead), picked on B: \(entry.pick.map(\.rawValue) ?? "nothing")"
            try resetDevice()
            settings.syncConflictStrategy = entry.device
            if entry.afterSwitch {
                // Account A leaves the strategy unset, so this device stores its own there (the merge's seed or the strategy seed).
                try signIn("a@example.com")
                let accountA = SettingsPageSpy(pages: [])
                await accountA.setGlobalProfile(["playbackSpeed": .double(1.0)])
                await runSettingsSync(accountA)
                let patchesA = await accountA.globalPatches
                XCTAssertEqual(patchesA, [["syncConflictStrategy": .string(entry.device.rawValue)]],
                               "\(label): precondition, the device stored its strategy for account A")
                XCTAssertTrue(try XCTUnwrap(UserDefaults(suiteName: suiteName))
                    .bool(forKey: SettingsManager.conflictStrategyStoredKey(profileId: localProfileId)), "\(label): precondition")
            }
            try signIn("b@example.com")
            var accountGlobal: [String: AnyCodableValue] = ["playbackSpeed": .double(1.0)]
            entry.stored.store(in: &accountGlobal)
            let accountB = SettingsPageSpy(pages: [])
            await accountB.setGlobalProfile(accountGlobal)

            let expected: SyncStrategy
            let expectedPatches: [[String: AnyCodableValue]]
            if entry.afterSwitch {
                // B's stored value wins over a pick made on B before B was read; with none, the pick (or `ask`) is stored once.
                let held = entry.pick ?? .ask
                expected = entry.stored.strategy ?? held
                expectedPatches = entry.stored.strategy == nil ? [["syncConflictStrategy": .string(held.rawValue)]] : []
            } else if let stored = entry.stored.strategy {
                // The same-account fresh rule: a key both hold goes by the device's strategy (only `deviceWins` keeps its own).
                let keepsOwn = entry.device == .deviceWins && stored != .deviceWins
                expected = keepsOwn ? .deviceWins : stored
                expectedPatches = keepsOwn ? [["syncConflictStrategy": .string("deviceWins")]] : []
            } else {
                expected = entry.device
                expectedPatches = [["syncConflictStrategy": .string(entry.device.rawValue)]]
            }

            if entry.firstRead != .landsFirstTime {
                await accountB.setGlobalReadFailure(entry.firstRead == .after402 ? .subscriptionRequired : .network)
                await runSettingsSync(accountB)
                XCTAssertEqual(settings.syncConflictStrategy, .ask, "\(label): the switch is detected: the device is on `ask` at once")
                if let pick = entry.pick { settings.syncConflictStrategy = pick }
                await runSettingsSync(accountB)
                await accountB.setGlobalReadFailure(nil)
                let early = await accountB.globalPatches
                XCTAssertEqual(early, [], "\(label): nothing is sent before B's first successful read")
                XCTAssertEqual(settings.syncConflictStrategy, entry.pick ?? .ask,
                               "\(label): reset once, at detection: a pick made on B after it stays")
            }
            await runSettingsSync(accountB)
            var patches = await accountB.globalPatches
            XCTAssertEqual(settings.syncConflictStrategy, expected, "\(label): the device's strategy after B's first sync")
            XCTAssertEqual(patches, expectedPatches, "\(label): what B is sent")

            await runSettingsSync(accountB)
            patches = await accountB.globalPatches
            XCTAssertEqual(patches, expectedPatches, "\(label): a second sync sends nothing")
            XCTAssertEqual(settings.syncConflictStrategy, expected, "\(label): and changes nothing")
        }
    }

    /// The keys still recorded as carried from another account: global (in the settings defaults) and per show.
    private func carriedGlobalKeys() throws -> Set<String> {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        guard let data = defaults.data(forKey: "proSettingsCarriedFromAnotherAccount_\(profileName!)") else { return [] }
        return Set(try JSONDecoder().decode([String: AnyCodableValue].self, from: data).keys)
    }

    private func carriedPerShowKeys(_ url: String) throws -> Set<String> {
        guard let data = UserDefaults.standard.data(forKey: "proPodcastSettingsCarriedFromAnotherAccount_\(profileName!)") else {
            return []
        }
        return Set(try JSONDecoder().decode([String: [String: AnyCodableValue]].self, from: data)[url].map { Array($0.keys) } ?? [])
    }

    /// When account B's `null` for the key is seen: on the sync after B's first read, or already in B's first read.
    private enum NullArrives { case later, atTheFirstRead }

    /// A global key that arrives as JSON `null` is the account's
    /// value, not an omission (the global PATCH stores a `null` as a value), applied by the key's own rule. For
    /// a key omitted until picked (`sleepTimerAutoEnabled`) a `null` un-picks it: after a switch the carry ends and the key is
    /// back on its default. For a typed key (`appBadgeEnabled`) a `null` is no value this build applies: the local value is kept,
    /// as it always has been. After a switch that value is still the one carried from A, so (the follow-up) it is never sent
    /// unless the listener changes it on B, and a change is sent, sparse: the carry stays until that push lands, whether B's
    /// `null` came later or was already in B's first read. Nothing is pushed for the key on the `null`'s sync or the next.
    ///
    /// The same-account rows pin what a pulled `null` does there today, with no change made: the typed key's local value is
    /// kept and is not pushed back (the base records it), and a change the listener makes afterwards is absorbed under `ask`, the
    /// server's `null` winning a conflict that changes nothing, and sent only under `deviceWins` (reported, not changed here).
    func test_aGlobalKeyTheAccountStoresAsNull_isAppliedByItsOwnRule_andACarriedValueIsSentOnlyWhenChanged_table() async throws {
        let rows: [(key: String, typed: Bool, afterSwitch: Bool, arrives: NullArrives, strategy: SyncStrategy, changeSent: Bool)] = [
            ("appBadgeEnabled", true, true, .later, .ask, true),
            ("skipForwardSec", true, true, .later, .ask, true),
            ("skipForwardSec", true, true, .atTheFirstRead, .ask, true),
            ("sleepTimerAutoEnabled", false, true, .later, .ask, true),
            ("appBadgeEnabled", true, true, .atTheFirstRead, .ask, true),
            ("sleepTimerAutoEnabled", false, true, .atTheFirstRead, .ask, true),
            ("appBadgeEnabled", true, false, .later, .ask, false),
            ("appBadgeEnabled", true, false, .later, .deviceWins, true),
            ("sleepTimerAutoEnabled", false, false, .later, .ask, true),
        ]
        for entry in rows {
            let label = "\(entry.key), \(entry.afterSwitch ? "carried after a switch" : "same account"), null \(entry.arrives), \(entry.strategy)"
            try resetDevice()
            settings.syncConflictStrategy = entry.strategy
            settings.appBadgeEnabled = true
            settings.sleepTimerAutoEnabled = true
            settings.skipForwardSeconds = 45
            // The key's value here, as the wire carries it, and a change the listener can make to it.
            func value() -> AnyCodableValue {
                switch entry.key {
                case "appBadgeEnabled": .bool(settings.appBadgeEnabled)
                case "skipForwardSec": .int(settings.skipForwardSeconds)
                default: .bool(settings.sleepTimerAutoEnabled)
                }
            }
            try signIn("a@example.com")
            let accountA = SettingsPageSpy(pages: [])
            await accountA.setGlobalProfile(["playbackSpeed": .double(1.0), "syncConflictStrategy": .string(entry.strategy.rawValue)])
            await runSettingsSync(accountA)
            var account = accountA
            var global: [String: AnyCodableValue] = ["playbackSpeed": .double(1.0), "syncConflictStrategy": .string(entry.strategy.rawValue)]
            if entry.afterSwitch {
                try signIn("b@example.com")
                account = SettingsPageSpy(pages: [])
                if entry.arrives == .atTheFirstRead { global[entry.key] = .null }
                await account.setGlobalProfile(global)
                await runSettingsSync(account)
                let carried = try carriedGlobalKeys()
                let patches = await account.globalPatches
                XCTAssertTrue(carried.contains(entry.key) || (!entry.typed && entry.arrives == .atTheFirstRead),
                              "\(label): precondition, carried: \(carried)")
                XCTAssertEqual(patches, [], "\(label): precondition, nothing sent to B")
            } else {
                let held = await accountA.globalPatches
                XCTAssertEqual(held.first?[entry.key], value(), "\(label): precondition, the account holds the device's value")
                global.merge(held.first ?? [:]) { _, pushed in pushed }
            }
            let patchesBefore = await account.globalPatches

            global[entry.key] = .null
            await account.setGlobalProfile(global)
            await runSettingsSync(account)
            let kept: AnyCodableValue = entry.key == "skipForwardSec" ? .int(45) : .bool(entry.typed)
            XCTAssertEqual(value(), kept, "\(label): a typed key keeps the local value; one omitted until picked is un-picked")
            if entry.afterSwitch {
                XCTAssertEqual(try carriedGlobalKeys().contains(entry.key), entry.typed,
                               "\(label): a typed key stays carried (a null is no value for it); the other's carry ends")
            }
            var patches = await account.globalPatches
            XCTAssertEqual(patches, patchesBefore, "\(label): nothing is pushed for it")

            await runSettingsSync(account)
            patches = await account.globalPatches
            XCTAssertEqual(patches, patchesBefore, "\(label): nor on the next sync, while the account still stores null")

            switch entry.key {
            case "appBadgeEnabled": settings.appBadgeEnabled = false
            case "skipForwardSec": settings.skipForwardSeconds = 60
            default: settings.sleepTimerAutoEnabled = true
            }
            let changed = value()
            await runSettingsSync(account)
            patches = await account.globalPatches
            XCTAssertEqual(Array(patches.dropFirst(patchesBefore.count)), entry.changeSent ? [[entry.key: changed]] : [],
                           entry.changeSent ? "\(label): the listener's change goes out, sparse"
                                            : "\(label): known, reported: a change after a pulled null is absorbed under ask")
            if entry.afterSwitch {
                XCTAssertFalse(try carriedGlobalKeys().contains(entry.key), "\(label): the push that landed ends the carry")
            }
        }
    }

    /// Task-9 review m4: another of account B's devices sets a key this device carries from account A. The next pull adopts B's
    /// value here (globally and per show) and the carry ends; nothing is pushed.
    func test_afterASwitch_anotherOfTheAccountsDevicesSetsACarriedKey_itIsAdoptedHere_andTheCarryEnds() async throws {
        try resetDevice()
        settings.appBadgeEnabled = true
        let url = "https://example.com/carried-then-set.xml"
        let show = subscribe(url, skipIntroSeconds: 30)
        show.settings?.skipOutroSeconds = 10
        try signIn("a@example.com")
        let accountA = SettingsPageSpy(pages: [page(t1, rows: [row(url, ["skipIntroSec": .int(30), "skipOutroSec": .int(10)])])])
        await accountA.setGlobalProfile(["appBadgeEnabled": .bool(true)])
        await runSettingsSync(accountA)

        try signIn("b@example.com")
        let accountB = SettingsPageSpy(pages: [page(t2, rows: [row(url, ["skipIntroSec": .int(30)])])])
        await accountB.setGlobalProfile(["playbackSpeed": .double(1.0)])
        await runSettingsSync(accountB)
        XCTAssertTrue(try carriedGlobalKeys().contains("appBadgeEnabled"), "precondition: carried globally")
        XCTAssertTrue(try carriedPerShowKeys(url).contains("skipOutroSec"), "precondition: carried per show")

        // Another of B's devices sets both.
        await accountB.setGlobalProfile(["playbackSpeed": .double(1.0), "appBadgeEnabled": .bool(false)])
        await accountB.setPages([page(t3, rows: [row(url, ["skipIntroSec": .int(30), "skipOutroSec": .int(25)])])])
        await runSettingsSync(accountB)

        XCTAssertFalse(settings.appBadgeEnabled, "B's value is adopted here")
        XCTAssertEqual(show.settings?.skipOutroSeconds, 25, "and per show")
        XCTAssertFalse(try carriedGlobalKeys().contains("appBadgeEnabled"), "the global carry ends")
        XCTAssertFalse(try carriedPerShowKeys(url).contains("skipOutroSec"), "the per-show carry ends")
        let patches = await accountB.globalPatches
        let pushes = await accountB.pushedBatches
        XCTAssertEqual(patches, [], "nothing is pushed")
        XCTAssertEqual(pushes, [], "nothing is pushed per show")
    }

    // MARK: - The account is the Firebase UID, not the sign-in name

    /// Pins the Firebase UID the test's settings read, whatever the profile's username; nil means it cannot be read.
    private func pinUID(_ uid: String?) throws {
        try XCTUnwrap(UserDefaults(suiteName: suiteName)).set(uid ?? "", forKey: SettingsManager.testFirebaseUIDKey)
    }

    /// The account key names the server the Pro client talks to. Edit Profile saves the server URL as typed, and
    /// `YourPodsProClient` adds the scheme a typed URL lacks; such a profile still names its account, so its settings keep
    /// syncing instead of reading as an unreadable UID on every sync.
    func test_aServerURLSavedWithoutAScheme_stillNamesTheAccount() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let profile = ServerProfile(id: localProfileId, name: "Delta", baseUrl: "api.yourpods.app",
                                    username: "test", deviceId: "test-device",
                                    profileType: .yourpodsPro, proProfileName: profileName)
        defaults.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
        XCTAssertEqual(settings.activeSyncAccount, .account(SettingsManager.testAccountKey("test")))
    }

    /// The strategy goes back to `ask` only when a switch is detected. The same account under a changed
    /// name is no switch, and a UID that cannot be read detects nothing: neither resets the strategy, and nothing is sent. Once the
    /// UID reads as another account the switch is detected, the device is on `ask`, and the strategy seed stores that once.
    func test_theStrategyIsReset_onlyWhenASwitchIsDetected_neverForTheSameAccountOrAnUnreadableUID() async throws {
        useTheDefaultProfileName()
        try resetDevice()
        settings.syncConflictStrategy = .deviceWins
        try signIn("a@example.com")
        try pinUID("uid-1")
        let accountA = SettingsPageSpy(pages: [])
        await accountA.setGlobalProfile(["playbackSpeed": .double(1.0), "syncConflictStrategy": .string("deviceWins")])
        await runSettingsSync(accountA)

        try signIn("a.alias@example.com")
        await runSettingsSync(accountA)
        XCTAssertEqual(settings.syncConflictStrategy, .deviceWins, "the same account under a new name: never reset")

        try signIn("b@example.com")
        try pinUID(nil)
        let accountB = SettingsPageSpy(pages: [])
        await accountB.setGlobalProfile(["playbackSpeed": .double(1.0)])
        await runSettingsSync(accountB)
        XCTAssertEqual(settings.syncConflictStrategy, .deviceWins, "an unreadable UID detects no switch and resets nothing")
        var patches = await accountB.globalPatches
        XCTAssertEqual(patches, [], "and sends nothing")

        try pinUID("uid-2")
        await runSettingsSync(accountB)
        XCTAssertEqual(settings.syncConflictStrategy, .ask, "the switch is detected once the UID reads: back on `ask`")
        patches = await accountB.globalPatches
        XCTAssertEqual(patches, [["syncConflictStrategy": .string("ask")]], "which the strategy seed stores once for B")
        let patchesA = await accountA.globalPatches
        XCTAssertEqual(patchesA, [], "account A was never sent anything")
    }

    /// What happens to the device's sign-in after both settings steps synced under one account.
    private enum Rebind: CaseIterable {
        /// The username is edited (or the account signed back in under a changed email): the same Firebase UID.
        case sameUIDNewName
        /// The same username, another Firebase UID: another account.
        case otherUIDSameName
        /// The Firebase UID cannot be read this sync (signed out, or before first unlock), then can again.
        case uidUnavailableThenBack
    }

    /// Through both settings steps. The owner of the settings base and of the per-podcast record is the account's
    /// Firebase UID (with the server host, `SavedListAccountKey`), not the sign-in name: a changed name is the same account, so the
    /// listener's settings keep syncing (an edit goes out, push-first per show, with no first reconcile owed); another UID is a
    /// switch (its first read takes the account's value, and nothing is pushed into it); and a UID that cannot be read claims
    /// nothing: nothing is read, pushed or dropped, and it is no switch once the UID reads again.
    func test_theAccountIsTheFirebaseUID_aNewSignInNameIsNoSwitch_anotherUIDIs_andAnUnreadableUIDDropsNothing_table() async throws {
        for (index, rebind) in Rebind.allCases.enumerated() {
            let label = "\(rebind)"
            try resetDevice()
            try signIn("a@example.com")
            try pinUID("uid-1")
            settings.playbackSpeed = 1.7
            let url = "https://example.com/uid-owner-\(index).xml"
            let show = subscribe(url, skipIntroSeconds: 30)
            let accountRow = row(url, ["skipIntroSec": .int(30)])
            let accountA = SettingsPageSpy(pages: [page(t1, rows: [accountRow])])
            await accountA.setGlobalProfile(["playbackSpeed": .double(1.7)])
            await runSettingsSync(accountA)
            XCTAssertTrue(settings.proFirstSyncCompleted(profileName: profileName), "\(label): precondition, the account reconciled")
            XCTAssertTrue(manager.collectDirtyPodcastSettings(profileName: profileName).isEmpty, "\(label): precondition")

            // The same account's server, as this device left it.
            let sameAccount = SettingsPageSpy(pages: [page(t2, rows: [accountRow]), page(t3, rows: [accountRow])])
            await sameAccount.setGlobalProfile(["playbackSpeed": .double(1.7)])
            switch rebind {
            case .sameUIDNewName:
                try signIn("a.alias@example.com")
            case .otherUIDSameName:
                try pinUID("uid-2")
            case .uidUnavailableThenBack:
                try pinUID(nil)
            }
            // The listener's edits after the rebind.
            settings.playbackSpeed = 2.0
            show.settings?.skipOutroSeconds = 10

            switch rebind {
            case .sameUIDNewName:
                await runSettingsSync(sameAccount)
            case .otherUIDSameName:
                let accountB = SettingsPageSpy(pages: [page(t2, rows: [row(url, ["skipIntroSec": .int(45)])])])
                await accountB.setGlobalProfile(["playbackSpeed": .double(1.25)])
                await runSettingsSync(accountB)
                let patches = await accountB.globalPatches
                let calls = await accountB.calls
                let pushes = await accountB.pushedBatches
                XCTAssertEqual(settings.playbackSpeed, 1.25, accuracy: 0.001, "\(label): another account's first read takes its value")
                XCTAssertEqual(patches, [], "\(label): nothing is pushed into the other account")
                XCTAssertEqual(calls, ["pull"], "\(label): the other account's per-podcast step reads first")
                XCTAssertEqual(pushes, [], "\(label)")
                XCTAssertEqual(show.settings?.skipIntroSeconds, 45, "\(label)")
                continue
            case .uidUnavailableThenBack:
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
                let globalKeys = ["proSettingsBase_\(profileName!)", "proSettingsBaseAccount_\(profileName!)"]
                let perShowKeys = ["proPodcastSettingsBase_\(profileName!)", "proPodcastSettingsBaseAccount_\(profileName!)"]
                let globalState = globalKeys.map { defaults.object(forKey: $0) as? NSObject }
                let perShowState = perShowKeys.map { UserDefaults.standard.object(forKey: $0) as? NSObject }
                XCTAssertFalse(globalState.contains(nil) || perShowState.contains(nil), "\(label): precondition, all four are stored")
                await runSettingsSync(sameAccount)
                let reads = await sameAccount.globalReads
                let patches = await sameAccount.globalPatches
                let calls = await sameAccount.calls
                XCTAssertEqual(reads, 0, "\(label): nothing is read while the UID cannot be")
                XCTAssertEqual(patches, [], "\(label): nothing is pushed")
                XCTAssertEqual(calls, [], "\(label): no per-podcast request")
                XCTAssertEqual(globalKeys.map { defaults.object(forKey: $0) as? NSObject }, globalState,
                               "\(label): the settings base and its owner are kept")
                XCTAssertEqual(perShowKeys.map { UserDefaults.standard.object(forKey: $0) as? NSObject }, perShowState,
                               "\(label): the per-podcast record and its owner are kept")
                XCTAssertEqual(settings.playbackSpeed, 2.0, accuracy: 0.001, "\(label): the edit is kept")
                try pinUID("uid-1")
                await runSettingsSync(sameAccount)
            }

            // The same account: steady state goes on, and both edits go out.
            let patches = await sameAccount.globalPatches
            let calls = await sameAccount.calls
            let pushes = await sameAccount.pushedBatches
            XCTAssertEqual(patches, [["playbackSpeed": .double(2.0)]], "\(label): the edit reaches the same account")
            XCTAssertEqual(settings.playbackSpeed, 2.0, accuracy: 0.001, "\(label)")
            XCTAssertEqual(calls.first, "push", "\(label): the per-podcast step stays push-first: no first pull is owed")
            XCTAssertEqual(pushes, [[url: ["skipOutroSec": .int(10)]]], "\(label): the per-show edit goes out, sparse")
            XCTAssertFalse(manager.podcastSettingsFirstPullFollowsAccountSwitch(profileName: profileName), "\(label): no switch")
        }
    }

    // MARK: - The client

    /// Through `any SyncClient`, the way the orchestrator holds it: a requirement the real client does not match
    /// signature for signature would land on the protocol's default, and `since` would never leave the app.
    func test_pullPodcastSettingsPage_throughAnySyncClient_sendsSince() async throws {
        let rows: [(since: String?, query: String)] = [
            (nil, "profileName=yourpodspro"),
            ("2026-10-22T10:00:00.123456Z", "profileName=yourpodspro&since=2026-10-22T10%3A00%3A00.123456Z"),
            ("2026-10-22T11:00:00.5+01:00", "profileName=yourpodspro&since=2026-10-22T11%3A00%3A00.5%2B01%3A00"),
        ]
        for row in rows {
            DeltaCursorURLProtocol.reset(body: #"{"profileName":"yourpodspro","settings":[],"timestamp":"2026-10-22T12:00:00.000001Z"}"#)
            let client = makeRealClient()

            _ = try await client.pullPodcastSettingsPage(profileName: "yourpodspro", since: row.since)

            let requests = DeltaCursorURLProtocol.requests
            XCTAssertEqual(requests.count, 1, "[\(row.since ?? "nil")] exactly one request must reach the wire")
            let url = try XCTUnwrap(requests.first, "[\(row.since ?? "nil")] no request was captured")
            let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(components.path, "/api/yourpods/settings/profile/podcasts")
            XCTAssertEqual(components.percentEncodedQuery, row.query)
            XCTAssertEqual(components.queryItems?.first { $0.name == "since" }?.value, row.since,
                           "what the server decodes is the string that was passed in")
            XCTAssertEqual(DeltaCursorURLProtocol.methods, ["GET"])
        }
    }

    func test_pullPodcastSettingsPage_returnsTheTimestampVerbatim_andToleratesItsAbsence() async throws {
        let one = #"{"podcastUrl":"https://example.com/a.xml","payload":{"skipIntroSec":30},"updatedAt":"2026-10-22T10:00:00.123456Z"}"#
        let rows: [(label: String, body: String, timestamp: String?, count: Int)] = [
            ("fractional UTC", #"{"profileName":"x","settings":[\#(one)],"timestamp":"2026-10-22T10:00:00.123456Z"}"#,
             "2026-10-22T10:00:00.123456Z", 1),
            ("an offset", #"{"profileName":"x","settings":[],"timestamp":"2026-10-22T11:00:00.5+01:00"}"#,
             "2026-10-22T11:00:00.5+01:00", 0),
            ("absent", #"{"profileName":"x","settings":[\#(one)]}"#, nil, 1),
            ("null", #"{"profileName":"x","settings":[],"timestamp":null}"#, nil, 0),
            ("not a string", #"{"profileName":"x","settings":[],"timestamp":1761127200}"#, nil, 0),
            ("no settings key", #"{"profileName":"x","timestamp":"2026-10-22T10:00:00Z"}"#, "2026-10-22T10:00:00Z", 0),
        ]
        for row in rows {
            DeltaCursorURLProtocol.reset(body: row.body)
            let client = makeRealClient()

            let answer = try await client.pullPodcastSettingsPage(profileName: "x", since: nil)

            XCTAssertEqual(answer.timestamp, row.timestamp, "[\(row.label)] timestamp")
            XCTAssertEqual(answer.settings.count, row.count, "[\(row.label)] settings")
            if row.count == 1 {
                XCTAssertEqual(answer.settings.first?.podcastUrl, "https://example.com/a.xml", "[\(row.label)]")
                XCTAssertEqual(answer.settings.first?.resolvedPayload["skipIntroSec"], .int(30), "[\(row.label)]")
            }
        }
    }

    /// A client with no delta endpoint (gPodder, the protocol default) pulls in full and has no cursor to give back, so
    /// the app never stores one for it.
    func test_theDefaultPage_isAFullPull_withNoTimestamp() async throws {
        let client = FullPullOnlyClient(rows: [row("https://example.com/default.xml", skipIntroSec: 30)])
        let anyClient: any SyncClient = client

        let answer = try await anyClient.pullPodcastSettingsPage(profileName: "x", since: "2026-10-22T10:00:00Z")

        let requested = await client.requestedSince
        XCTAssertEqual(requested, [nil], "the default pulls in full: a cursor it cannot honour is not passed on as a Date")
        XCTAssertNil(answer.timestamp)
        XCTAssertEqual(answer.settings.map(\.podcastUrl), ["https://example.com/default.xml"])
    }

    // MARK: - Real client

    private func makeRealClient() -> any SyncClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DeltaCursorURLProtocol.self]
        return YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: DeltaCursorStubAuth(),
                                 session: URLSession(configuration: config))
    }
}

// MARK: - Test support

/// Answers every request with `body` and records the URL and method of each. Static, because `URLSession` builds the
/// protocol instance itself.
private final class DeltaCursorURLProtocol: URLProtocol, @unchecked Sendable {
    // Concurrency-safety: `lock` guards every access to the three statics below; URLSession loads on its own queues.
    private static let lock = NSLock()
    nonisolated(unsafe) private static var recordedRequests: [(url: URL, method: String)] = []
    nonisolated(unsafe) private static var responseBody = "{}"

    static func reset(body: String) {
        lock.lock(); defer { lock.unlock() }
        recordedRequests = []
        responseBody = body
    }

    static var requests: [URL] {
        lock.lock(); defer { lock.unlock() }
        return recordedRequests.map(\.url)
    }

    static var methods: [String] {
        lock.lock(); defer { lock.unlock() }
        return recordedRequests.map(\.method)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let body: String = {
            Self.lock.lock(); defer { Self.lock.unlock() }
            Self.recordedRequests.append((url, request.httpMethod ?? "GET"))
            return Self.responseBody
        }()
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class DeltaCursorStubAuth: AuthProvider, @unchecked Sendable {
    var isAuthenticated: Bool { true }
    var currentUserEmail: String? { "test@example.com" }
    func signIn(email: String, password: String) async throws -> String { "stub-token" }
    func createUser(email: String, password: String) async throws -> String { "stub-token" }
    func getValidToken() async throws -> String { "stub-token" }
    func signOut() async {}
}

/// A Pro-shaped client whose per-podcast settings answers come from a script, and which records the `since` of every
/// request. The signature of `pullPodcastSettingsPage` is the protocol's, word for word: a spy that differs falls through
/// to the default and the test would then fail for a reason that has nothing to do with the orchestrator.
actor SettingsPageSpy: SyncClient {
    enum Failure: Sendable {
        /// The pull throws a URL error.
        case network
        /// The pull cancels the task that is calling it, then throws `CancellationError`.
        case throwsCancellation
        /// The pull cancels the task that is calling it and answers anyway, as a request that beat the lifecycle handler would.
        case cancelsTheCaller
        /// The read answers 402: the account is Sync tier.
        case subscriptionRequired
    }

    var supportsQueueSync: Bool { false }
    /// On only when a test gives the account a global settings document (`setGlobalProfile`).
    var supportsSettingsSync: Bool { globalProfile != nil }

    private(set) var requestedSince: [String?] = []
    private var globalProfile: [String: AnyCodableValue]?
    /// How the next global settings reads fail: `.network` or `.subscriptionRequired`; nil answers the document.
    private var globalReadFailure: Failure?
    /// Every global settings PATCH, in call order.
    private(set) var globalPatches: [[String: AnyCodableValue]] = []

    func setGlobalProfile(_ payload: [String: AnyCodableValue]) { globalProfile = payload }
    func setGlobalReadFailure(_ failure: Failure?) { globalReadFailure = failure }

    /// How many global settings reads were made.
    private(set) var globalReads = 0

    func getProfileSettings(profileName: String) async throws -> ProProfileSettings? {
        globalReads += 1
        switch globalReadFailure {
        case .network?: throw URLError(.notConnectedToInternet)
        case .subscriptionRequired?: throw YourPodsProError.subscriptionRequired(nil)
        default: break
        }
        return globalProfile.map { ProProfileSettings(profileName: profileName, payload: $0, updatedAt: nil) }
    }

    func patchProfileSettings(profileName: String, payload: [String: AnyCodableValue]) async throws {
        globalPatches.append(payload)
        for (key, value) in payload { globalProfile?[key] = value }
    }
    private var pages: [PodcastSettingsPage]
    private var failure: Failure?
    private let cancelBox: CancelBox?
    private var duringPull: (@MainActor @Sendable () -> Void)?

    init(pages: [PodcastSettingsPage], failure: Failure? = nil, cancelBox: CancelBox? = nil) {
        self.pages = pages
        self.failure = failure
        self.cancelBox = cancelBox
    }

    func setPages(_ pages: [PodcastSettingsPage]) { self.pages = pages }
    /// How the next per-podcast pulls fail; nil answers the scripted pages.
    func setFailure(_ failure: Failure?) { self.failure = failure }

    /// Every per-podcast PATCH, in call order: show URL to the payload sent for it.
    private(set) var pushedBatches: [[String: [String: AnyCodableValue]]] = []
    /// Every per-podcast request, in call order: "push" for a PATCH, "pull" for a GET.
    private(set) var calls: [String] = []

    func pushPodcastSettingsBatch(profileName: String,
                                  items: [(podcastUrl: String, payload: [String: AnyCodableValue])]) async throws {
        calls.append("push")
        pushedBatches.append(Dictionary(items.map { ($0.podcastUrl, $0.payload) }, uniquingKeysWith: { _, last in last }))
    }

    /// Runs on the main actor inside the pull: a test's way to change the library while the request is in flight.
    func setDuringPull(_ hook: (@MainActor @Sendable () -> Void)?) { duringPull = hook }

    func pullPodcastSettingsPage(profileName: String, since: String?) async throws -> PodcastSettingsPage {
        calls.append("pull")
        requestedSince.append(since)
        if let duringPull { await duringPull() }
        switch failure {
        case .network:
            throw URLError(.notConnectedToInternet)
        case .throwsCancellation:
            cancelBox?.task?.cancel()
            throw CancellationError()
        case .cancelsTheCaller:
            cancelBox?.task?.cancel()
        case .subscriptionRequired:
            throw YourPodsProError.subscriptionRequired(nil)
        case nil:
            break
        }
        return pages.isEmpty ? PodcastSettingsPage(settings: [], timestamp: nil) : pages.removeFirst()
    }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }

    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: Int(Date().timeIntervalSince1970))
    }

    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}

/// A client that implements only the full pull, so `pullPodcastSettingsPage` is the protocol's default.
private actor FullPullOnlyClient: SyncClient {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    private let rows: [ProPodcastSetting]
    private(set) var requestedSince: [Date?] = []

    init(rows: [ProPodcastSetting]) { self.rows = rows }

    func pullPodcastSettings(profileName: String, since: Date?) async throws -> [ProPodcastSetting] {
        requestedSince.append(since)
        return rows
    }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }

    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: Int(Date().timeIntervalSince1970))
    }

    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}
