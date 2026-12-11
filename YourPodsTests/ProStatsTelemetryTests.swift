import XCTest
@testable import YourPods

// MARK: - ProStatsEvent Schema Tests

/// Model-level schema tests for `ProStatsEvent`'s dedup UUID and timestamp.
///
/// These encode with a **local** `JSONEncoder`, not the client's, so they pin the
/// model's `CodingKeys` and nothing more — they cannot see the encoder the app
/// actually ships with, which is how the `.convertToSnakeCase` wire bug survived
/// here. The production wire format is pinned in `ProStatsWireFormatTests`, which
/// drives the real client. Add wire assertions there, not here.
final class ProStatsEventSchemaTests: XCTestCase {

    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private func makeEvent() -> ProStatsEvent {
        ProStatsEvent(
            podcastUrl: "https://feeds.example.com/podcast.xml",
            episodeUrl: "https://cdn.example.com/ep1.mp3",
            episodeGuid: "abc-123",
            eventType: .listen,
            fromPosSec: 0,
            toPosSec: 120.5,
            durationSec: 60.25,
            contentSec: 120.5,
            speed: 2.0,
            deviceId: "yourpods-ios"
        )
    }

    /// CORRECTED 2026-07-24. This previously asserted the dedup UUID
    /// was emitted under `"id"`, which pinned a key the server has never read:
    /// `IngestStatsEvents`' `eventItem` decodes it as `clientUuid` and dedups on
    /// `ON CONFLICT (client_uuid)`. The old expectation was green while the
    /// dedup key was being discarded on every upload.
    ///
    /// Note this class re-encodes the model with its own bare `JSONEncoder()`,
    /// so it never saw the production encoder at all — that is why the
    /// `.convertToSnakeCase` bug survived here too. The wire is pinned properly
    /// in `ProStatsWireFormatTests`, which drives the real client.
    func test_proStatsEvent_encodesDedupUuid_asClientUuid() throws {
        let event = makeEvent()
        let data = try encoder.encode(event)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        XCTAssertEqual(json?["clientUuid"] as? String, event.id,
                       "Event JSON must carry the dedup UUID as 'clientUuid'")
        XCTAssertNil(json?["id"],
                     "'id' is not a key the server reads — emitting it discards the dedup UUID")
    }

    func test_proStatsEvent_encodesTimestampField() throws {
        let event = makeEvent()
        let data = try encoder.encode(event)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        XCTAssertNotNil(json?["timestamp"] as? String,
                        "Event JSON must include a 'timestamp' field")
    }

    func test_proStatsEvent_idIsUUIDBetweenEvents() throws {
        let event1 = makeEvent()
        let event2 = makeEvent()

        XCTAssertNotEqual(event1.id, event2.id,
                          "Each event must have a unique UUID")
    }

    func test_proStatsEvent_timestampIsISO8601() throws {
        let event = makeEvent()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        // Try with fractional seconds first, then without
        var parsed = formatter.date(from: event.timestamp)
        if parsed == nil {
            formatter.formatOptions = [.withInternetDateTime]
            parsed = formatter.date(from: event.timestamp)
        }

        XCTAssertNotNil(parsed,
                        "Event timestamp '\(event.timestamp)' must be valid ISO 8601")
    }

    func test_proStatsEvent_idSurvivesRoundTrip() throws {
        let event = makeEvent()
        let data = try encoder.encode(event)
        let decoded = try decoder.decode(ProStatsEvent.self, from: data)

        XCTAssertEqual(decoded.id, event.id,
                       "id must survive encoding/decoding round-trip")
    }

    func test_proStatsEvent_timestampSurvivesRoundTrip() throws {
        let event = makeEvent()
        let data = try encoder.encode(event)
        let decoded = try decoder.decode(ProStatsEvent.self, from: data)

        XCTAssertEqual(decoded.timestamp, event.timestamp,
                       "timestamp must survive encoding/decoding round-trip")
    }
}

// MARK: - Minimum Segment Filter Tests

/// Tests for the minimum recordable segment constraint.
/// Events with contentSec ≤ 1.0 or durationSec ≤ 0.5 must be dropped.
final class MinimumSegmentFilterTests: XCTestCase {

    func test_belowMinimumContentSec_dropsEvent() async {
        let buffer = StatsEventBuffer()

        // contentSec = 0.5 (below 1.0 threshold)
        let event = ProStatsEvent(
            podcastUrl: "https://feeds.example.com/podcast.xml",
            episodeUrl: "https://cdn.example.com/ep1.mp3",
            episodeGuid: "abc-123",
            eventType: .listen,
            fromPosSec: 10.0,
            toPosSec: 10.5,
            durationSec: 0.25,
            contentSec: 0.5,
            speed: 1.0,
            deviceId: "yourpods-ios"
        )

        await buffer.recordIfMeetsThreshold(event)

        let pending = await buffer.pending
        XCTAssertTrue(pending.isEmpty,
                      "Event with contentSec=0.5 must be dropped (threshold > 1.0)")
    }

    func test_belowMinimumDurationSec_dropsEvent() async {
        let buffer = StatsEventBuffer()

        // durationSec = 0.3 (below 0.5 threshold)
        let event = ProStatsEvent(
            podcastUrl: "https://feeds.example.com/podcast.xml",
            episodeUrl: "https://cdn.example.com/ep1.mp3",
            episodeGuid: "abc-123",
            eventType: .listen,
            fromPosSec: 10.0,
            toPosSec: 12.0,
            durationSec: 0.3,
            contentSec: 2.0,
            speed: 1.0,
            deviceId: "yourpods-ios"
        )

        await buffer.recordIfMeetsThreshold(event)

        let pending = await buffer.pending
        XCTAssertTrue(pending.isEmpty,
                      "Event with durationSec=0.3 must be dropped (threshold > 0.5)")
    }

    func test_atMinimumThreshold_recordsEvent() async {
        let buffer = StatsEventBuffer()

        // contentSec = 1.1 and durationSec = 0.6 (both above thresholds)
        let event = ProStatsEvent(
            podcastUrl: "https://feeds.example.com/podcast.xml",
            episodeUrl: "https://cdn.example.com/ep1.mp3",
            episodeGuid: "abc-123",
            eventType: .listen,
            fromPosSec: 10.0,
            toPosSec: 11.1,
            durationSec: 0.6,
            contentSec: 1.1,
            speed: 1.0,
            deviceId: "yourpods-ios"
        )

        await buffer.recordIfMeetsThreshold(event)

        let pending = await buffer.pending
        XCTAssertEqual(pending.count, 1,
                       "Event with contentSec=1.1 and durationSec=0.6 must be recorded")
    }

    func test_skipEvents_bypassMinimumFilter() async {
        let buffer = StatsEventBuffer()

        // Skip events have contentSec=0 and durationSec=0 — they must always be recorded
        let event = ProStatsEvent(
            podcastUrl: "https://feeds.example.com/podcast.xml",
            episodeUrl: "https://cdn.example.com/ep1.mp3",
            episodeGuid: "abc-123",
            eventType: .skipManual,
            fromPosSec: 120.0,
            toPosSec: 120.0,
            durationSec: 0,
            contentSec: 0,
            speed: 1.0,
            deviceId: "yourpods-ios"
        )

        await buffer.recordIfMeetsThreshold(event)

        let pending = await buffer.pending
        XCTAssertEqual(pending.count, 1,
                       "Skip events must bypass the minimum segment filter")
    }
}

// MARK: - Buffer Auto-Flush Tests

/// Tests for buffer-limit and periodic timer auto-flush triggers.
final class BufferAutoFlushTests: XCTestCase {

    private func makeEvent(type: ProStatsEventType = .listen) -> ProStatsEvent {
        ProStatsEvent(
            podcastUrl: "https://feeds.example.com/podcast.xml",
            episodeUrl: "https://cdn.example.com/ep1.mp3",
            episodeGuid: "abc-123",
            eventType: type,
            fromPosSec: 0,
            toPosSec: 60,
            durationSec: 30,
            contentSec: 60,
            speed: 1.0,
            deviceId: "yourpods-ios"
        )
    }

    func test_bufferLimit_triggersFlush_at50Events() async {
        let buffer = StatsEventBuffer()
        let expectation = XCTestExpectation(description: "onFlushNeeded called at buffer limit")

        await buffer.setFlushHandler {
            expectation.fulfill()
        }

        // Record exactly 50 events
        for _ in 0..<50 {
            await buffer.record(makeEvent())
        }

        await fulfillment(of: [expectation], timeout: 2.0)
    }

    func test_bufferLimit_doesNotFlush_below50() async {
        let buffer = StatsEventBuffer()
        let expectation = XCTestExpectation(description: "onFlushNeeded should NOT be called")
        expectation.isInverted = true

        await buffer.setFlushHandler {
            expectation.fulfill()
        }

        // Record 49 events — should not trigger flush
        for _ in 0..<49 {
            await buffer.record(makeEvent())
        }

        await fulfillment(of: [expectation], timeout: 1.0)
    }
}

// MARK: - Buffer Cap

/// `_pending` must be bounded on BOTH paths that grow it.
///
/// `restore(_:)` re-enqueues a failed batch: while the stats endpoint was
/// silently 400ing (every row dropped by the snake_case/camelCase mismatch),
/// every ~30s flush failed and restored, so the buffer grew for the whole life
/// of the process — unbounded memory behind a feature that was producing nothing.
///
/// `record(_:)` grows it too, and its `bufferLimit` auto-flush is not a drain:
/// `PlayerManager.flushStatsIfAuthenticated` returns immediately unless the sync
/// client is a `YourPodsProClient`, so on Vault Mode, gPodder accounts, and any
/// signed-out state the trigger fires into a no-op and nothing is ever removed.
///
/// Which end each cap drops matters: the newest events are the ones the user just
/// generated, and the oldest have already failed the most times, so both caps keep
/// the NEWEST. A count-only assertion cannot tell the two apart, so these tests
/// tag each event with a positional marker in `fromPosSec` and assert on identity.
final class StatsEventBufferCapTests: XCTestCase {

    /// `fromPosSec` doubles as a positional marker so kept-vs-dropped is provable.
    private func makeEvent(marker: Int) -> ProStatsEvent {
        ProStatsEvent(
            podcastUrl: "https://feeds.example.com/podcast.xml",
            episodeUrl: "https://cdn.example.com/ep1.mp3",
            episodeGuid: "abc-123",
            eventType: .listen,
            fromPosSec: Double(marker),
            toPosSec: Double(marker) + 60,
            durationSec: 30,
            contentSec: 60,
            speed: 1.0,
            deviceId: "yourpods-ios"
        )
    }

    /// EDGE: a restore that would push the buffer past the limit is capped, and
    /// the events kept are the newest — the failed batch (older) is trimmed from
    /// the front, never the freshly recorded events from the back.
    func test_restore_capsAtBufferLimit_droppingOldestEvents() async {
        let buffer = StatsEventBuffer()
        let limit = StatsEventBuffer.bufferLimit

        // 10 events recorded since the flush — these are the NEWEST and must survive.
        for marker in 1_000..<1_010 {
            await buffer.record(makeEvent(marker: marker))
        }

        // A failed batch of 60 older events comes back. 60 + 10 = 70 > limit.
        let failedBatch = (0..<60).map { makeEvent(marker: $0) }
        await buffer.restore(failedBatch)

        let pending = await buffer.pending
        XCTAssertEqual(
            pending.count, limit,
            "restore must cap _pending at bufferLimit — an endpoint that always fails otherwise grows the buffer forever"
        )

        let markers = pending.map { Int($0.fromPosSec) }
        XCTAssertEqual(
            markers, Array(20..<60) + Array(1_000..<1_010),
            """
            The cap must drop the OLDEST events. Kept markers were \(markers.prefix(5))…\(markers.suffix(5)); \
            expected the newest \(limit) of the 70 (old 20–59 then the 10 freshly recorded). \
            Dropping the newest end would silently discard the events the user just generated.
            """
        )
        XCTAssertTrue(
            markers.suffix(10) == Array(1_000..<1_010),
            "the events recorded since the flush must always survive a restore"
        )
    }

    /// A restore that stays within the limit is untouched — the cap must not
    /// start trimming the normal retry path.
    func test_restore_belowLimit_keepsEveryEventInOrder() async {
        let buffer = StatsEventBuffer()

        for marker in 100..<105 {
            await buffer.record(makeEvent(marker: marker))
        }
        await buffer.restore((0..<5).map { makeEvent(marker: $0) })

        let markers = await buffer.pending.map { Int($0.fromPosSec) }
        XCTAssertEqual(
            markers, Array(0..<5) + Array(100..<105),
            "a restore under the limit keeps every event, failed batch first"
        )
    }

    /// EDGE: exactly at the limit is not over it.
    func test_restore_exactlyAtLimit_dropsNothing() async {
        let buffer = StatsEventBuffer()
        let limit = StatsEventBuffer.bufferLimit

        await buffer.restore((0..<limit).map { makeEvent(marker: $0) })

        let pending = await buffer.pending
        XCTAssertEqual(pending.count, limit, "a restore of exactly bufferLimit events drops nothing")
        XCTAssertEqual(pending.map { Int($0.fromPosSec) }, Array(0..<limit))
    }

    // MARK: - record() cap

    /// The record path is bounded too. With no flush handler attached, nothing
    /// drains the buffer — which is exactly the steady state on Vault Mode,
    /// gPodder, and signed-out, where `flushStatsIfAuthenticated` returns without
    /// touching the buffer. Recording past the limit must hold at the limit and
    /// keep the NEWEST events.
    func test_record_capsAtBufferLimit_droppingOldestEvents() async {
        let buffer = StatsEventBuffer()
        let limit = StatsEventBuffer.bufferLimit

        for marker in 0..<(limit + 10) {
            await buffer.record(makeEvent(marker: marker))
        }

        let markers = await buffer.pending.map { Int($0.fromPosSec) }
        XCTAssertEqual(
            markers.count, limit,
            "record must hold _pending at bufferLimit — the auto-flush trigger is a no-op for every non-cloud account, so nothing else bounds it"
        )
        XCTAssertEqual(
            markers, Array(10..<(limit + 10)),
            """
            The record cap must drop the OLDEST events. Kept markers were \
            \(markers.prefix(3))…\(markers.suffix(3)); expected the newest \(limit) of the \
            \(limit + 10) recorded. Dropping the newest end would discard what the user just did.
            """
        )
    }

    /// The cap must not mask the auto-flush trigger. Holding the count at exactly
    /// `bufferLimit` keeps `>= bufferLimit` true, so every further record still
    /// signals — a cap applied after the trigger check, or one that left the count
    /// below the limit, would silence the drain for a Pro account that needs it.
    func test_record_atCap_stillFiresFlushTrigger() async {
        let buffer = StatsEventBuffer()
        let limit = StatsEventBuffer.bufferLimit

        let expectation = XCTestExpectation(description: "onFlushNeeded fires at the limit AND again while capped")
        expectation.expectedFulfillmentCount = 2
        expectation.assertForOverFulfill = false

        // Handler deliberately does NOT flush — this stands in for the no-op path
        // and keeps the buffer pinned at the cap.
        await buffer.setFlushHandler { expectation.fulfill() }

        for marker in 0..<limit {
            await buffer.record(makeEvent(marker: marker))   // fires once, at the limit
        }
        await buffer.record(makeEvent(marker: limit))        // over the limit: caps, must still fire

        await fulfillment(of: [expectation], timeout: 2.0)

        let count = await buffer.pending.count
        XCTAssertEqual(count, limit, "the buffer stays pinned at the cap while the trigger keeps firing")
    }

    // MARK: - upload(via:) — a permanent rejection is never retried

    /// A 400 from `/stats/events` means the server rejected every event in the batch
    /// ("no valid events"); resending the same batch gets the same answer forever. The
    /// App Store 26.8 build restored it on every failure and re-POSTed it every ~30s —
    /// 431 rejected posts in one day. Drop on a permanent 4xx; keep on anything that
    /// can succeed later (5xx, 429, 408, auth, network). Batches are capped at
    /// `bufferLimit`, far under the server's 1 MB body cap, so an oversized body is
    /// not a way to get a 400 here.
    func test_upload_dropsBatchOnPermanent4xx_restoresOnTransient() async {
        let cases: [(error: Error, expectKept: Bool)] = [
            (YourPodsProError.httpError(400), false),
            (YourPodsProError.httpError(422), false),
            (YourPodsProError.httpError(408), true),
            (YourPodsProError.rateLimited(retryAfterSec: 30), true),
            (YourPodsProError.serverError(503), true),
            (YourPodsProError.unauthorized, true),
            (YourPodsProError.connectionFailed(host: "h", reason: "offline"), true),
            (YourPodsProError.requestCancelled, true),
        ]
        for (i, c) in cases.enumerated() {
            let buffer = StatsEventBuffer()
            await buffer.record(makeEvent(marker: i))

            let uploaded = await buffer.upload { _ in throw c.error }

            XCTAssertFalse(uploaded, "case \(i)")
            let count = await buffer.pending.count
            XCTAssertEqual(count, c.expectKept ? 1 : 0, "case \(i) \(c.error): kept=\(c.expectKept)")
        }
    }

    /// Success clears the batch and reports how many went up; an empty buffer never calls out.
    func test_upload_success_clearsBatch_andEmptyBufferMakesNoRequest() async {
        let buffer = StatsEventBuffer()
        var calls = 0
        let emptyResult = await buffer.upload { _ in calls += 1 }
        XCTAssertFalse(emptyResult)
        XCTAssertEqual(calls, 0, "an empty buffer must not POST")

        await buffer.record(makeEvent(marker: 1))
        let ok = await buffer.upload { events in calls += 1; XCTAssertEqual(events.count, 1) }
        XCTAssertTrue(ok)
        let count = await buffer.pending.count
        XCTAssertEqual(count, 0)
    }
}


// MARK: - Buffered events stay with the profile they were recorded under (audit 03.7)

@MainActor
final class StatsBufferAccountScopeTests: XCTestCase {
    private func listen(_ guid: String) -> ProStatsEvent {
        ProStatsEvent(podcastUrl: "https://example.com/feed", episodeUrl: "https://example.com/\(guid).mp3", episodeGuid: guid,
                      eventType: .listen, fromPosSec: 0, toPosSec: 60, durationSec: 60, contentSec: 60, speed: 1, deviceId: "d")
    }

    private func makePlayer(defaults: UserDefaults) async throws -> (PlayerManager, SettingsManager) {
        let settings = SettingsManager(defaults: defaults)
        let audio = AudioManager()
        try await audio.awaitQueueRestoration()
        let player = PlayerManager(audioManager: audio, migrationDefaults: defaults, allowsLaunchMigrations: false)
        player.settingsManager = settings
        return (player, settings)
    }

    func test_aSyncedProfilesBufferedEvents_neverReachTheNextProfilesAccount() async throws {
        let rows: [(name: String, firstProfile: String?, firstIsSynced: Bool, nextProfile: String, expectedPending: Int)] = [
            ("another profile: nothing of the previous one is left to upload", "stats-a", true, "stats-b", 0),
            ("control: re-wiring the same profile keeps its events", "stats-a", true, "stats-a", 1),
            ("control: a player with no profile and no client (Vault) is left as it was", nil, false, "stats-b", 1),
        ]
        for row in rows {
            let suite = "StatsScope-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let (player, settings) = try await makePlayer(defaults: defaults)
            settings.activeProfileId = row.firstProfile
            player.setSyncClient(row.firstIsSynced ? QueueCASSpy() : nil, deviceId: "a")
            await player.statsBuffer.record(listen("a-1"))

            settings.activeProfileId = row.nextProfile
            player.setSyncClient(QueueCASSpy(), deviceId: "b")
            await player.statsBufferRewire?.value

            let pending = await player.statsBuffer.pending
            XCTAssertEqual(pending.count, row.expectedPending, row.name)
            player.cancelInFlightPlaybackSync()
        }
    }

    /// The server dedupes listening events on `clientUuid` across every account, so an event sent under another account's
    /// token belongs to that account for good. A profile's events therefore wait in that profile's own buffer: nothing is
    /// uploaded at the switch (the token is whichever account is signed in by then), and a late restore cannot cross over.
    func test_aProfilesEvents_waitInItsOwnBuffer_untilThatProfileIsBack() async throws {
        let suite = "StatsScope-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (player, settings) = try await makePlayer(defaults: defaults)
        settings.activeProfileId = "stats-a"
        player.setSyncClient(QueueCASSpy(), deviceId: "a")
        let buffersA = player.statsBuffer
        let recorded = listen("a-1")
        await buffersA.record(recorded)

        settings.activeProfileId = "stats-b"
        player.setSyncClient(QueueCASSpy(), deviceId: "b")
        await player.statsBufferRewire?.value

        XCTAssertFalse(player.statsBuffer === buffersA, "profile B uploads from the buffer profile A recorded into")
        let heldForA = await buffersA.pending
        XCTAssertEqual(heldForA.map(\.id), [recorded.id], "A's event is held as recorded, with its clientUuid, not sent at the switch")
        await buffersA.restore([listen("a-late")])          // an upload of A's that was in flight at the switch fails
        let reachableFromB = await player.statsBuffer.pending
        XCTAssertTrue(reachableFromB.isEmpty, "a late restore of A's events reached the buffer B uploads from")

        settings.activeProfileId = "stats-a"
        player.setSyncClient(QueueCASSpy(), deviceId: "a")
        await player.statsBufferRewire?.value
        XCTAssertTrue(player.statsBuffer === buffersA, "A is back: its held events are the ones its next upload sends")
        player.cancelInFlightPlaybackSync()
    }

    func test_aProfilesHeldEvents_areBackAfterAnOnDeviceSpell() async throws {
        let suite = "StatsScope-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (player, settings) = try await makePlayer(defaults: defaults)
        settings.activeProfileId = "stats-a"
        player.setSyncClient(QueueCASSpy(), deviceId: "a")
        let recorded = listen("a-1")
        await player.statsBuffer.record(recorded)

        settings.activeProfileId = nil                      // no profile, no client: on-device
        player.setSyncClient(nil, deviceId: "local")
        await player.statsBufferRewire?.value
        let onDevice = await player.statsBuffer.pending
        XCTAssertTrue(onDevice.isEmpty, "A's events are not the on-device buffer's")

        settings.activeProfileId = "stats-a"
        player.setSyncClient(QueueCASSpy(), deviceId: "a")
        await player.statsBufferRewire?.value
        let back = await player.statsBuffer.pending
        XCTAssertEqual(back.map(\.id), [recorded.id], "A's held event was stranded by the spell without a profile")
        player.cancelInFlightPlaybackSync()
    }

    /// A profile the Sync Unlock gate refuses is suspended, not wired (`suspendSyncClient`). Its listening is still its own:
    /// it must not ride into the next profile's account, at launch or after a switch to it mid-launch.
    func test_aSuspendedProfilesListening_staysWithThatProfile() async throws {
        let suite = "StatsScope-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (player, settings) = try await makePlayer(defaults: defaults)
        settings.activeProfileId = "stats-refused"          // launch: the active profile is refused, never wired
        player.suspendSyncClient(deviceId: "r")
        let refused = player.statsBuffer
        await refused.record(listen("r-1"))

        settings.activeProfileId = "stats-b"
        player.setSyncClient(QueueCASSpy(), deviceId: "b")
        await player.statsBufferRewire?.value
        let reachableFromB = await player.statsBuffer.pending
        XCTAssertTrue(reachableFromB.isEmpty, "the suspended profile's listening was carried into the next profile's buffer")
        let buffersB = player.statsBuffer

        settings.activeProfileId = "stats-refused"          // mid-launch: a switch to the refused profile
        player.suspendSyncClient(deviceId: "r")
        await player.statsBufferRewire?.value
        XCTAssertFalse(player.statsBuffer === buffersB, "listening under the suspended profile would be recorded into B's buffer")
        XCTAssertTrue(player.statsBuffer === refused, "the suspended profile is back on its own buffer")
        player.cancelInFlightPlaybackSync()
    }

    func test_listeningInProgressAtTheSwitch_isRecordedForTheProfileItWasHeardUnder() async throws {
        let suite = "StatsScope-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        clearAudioPersistenceDefaults()
        defer { clearAudioPersistenceDefaults() }
        let (player, settings) = try await makePlayer(defaults: defaults)
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        player.segmentClock = { now }
        settings.activeProfileId = "stats-a"
        player.setSyncClient(QueueCASSpy(), deviceId: "a")
        let buffersA = player.statsBuffer
        let item = QueueItem(id: "heard", title: "Heard", podcastTitle: "Pod", audioUrl: "https://example.com/heard.mp3",
                             artworkUrl: nil, durationSeconds: 7200, positionSeconds: 0,
                             podcastUrl: "https://example.com/feed", pubDate: nil)
        let audio = player.audioManager
        audio.currentItem = item
        audio.currentPosition = 600
        audio.onItemChanged?(item)                           // the segment opens at 600
        now = now.addingTimeInterval(120)
        audio.currentPosition = 720                          // two minutes heard under A

        settings.activeProfileId = "stats-b"
        player.setSyncClient(QueueCASSpy(), deviceId: "b")
        await player.statsBufferRewire?.value

        var heardUnderA = await buffersA.pending
        for _ in 0..<2_000 where heardUnderA.isEmpty { await Task.yield(); heardUnderA = await buffersA.pending }
        XCTAssertEqual(heardUnderA.map(\.toPosSec), [720], "the two minutes heard under A are A's event")
        let reachableFromB = await player.statsBuffer.pending
        XCTAssertTrue(reachableFromB.isEmpty, "listening heard under A was recorded into B's buffer")
        player.cancelInFlightPlaybackSync()
    }
}
