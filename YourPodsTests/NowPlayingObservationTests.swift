import XCTest
import SwiftData
import MediaPlayer
@testable import YourPods

/// The sync contract on the now-playing channel: a push's `clientUpdatedAt` must be the
/// instant its `positionSec` was observed, and a device that cannot say when must not send it.
///
/// `playbackEventTime` is a *transition* clock — play, seek, stop, load, and a pause that changes playback (a pause on an
/// idle item changes nothing and does not stamp it). While audio
/// plays, `playbackEventTimeForSync` reports `now`; otherwise the frozen transition time. So the
/// pair is honest only when the last thing that happened was a stamped transition. Two ways it
/// wasn't, both reported from production on 2026-10-06:
///
/// - **Relaunch.** The app stopped while playing at ~20:02 UTC. `restoreQueue()` brought back the
///   30 s-persisted position (3295) beside the 19:46:37.671 stamp of the last play. Each
///   `.background` flush then pushed that untouched item as `nowPlaying: true`. CAS applies a
///   push verbatim, so it undid a newer conflict resolution (3309 → 3295).
/// - **Involuntary stop.** A stream that dies drops the rate to 0 without `pause()`, so the
///   frozen stamp stays at the last play while the position it accompanies is from the stop.
@MainActor
final class NowPlayingObservationTests: XCTestCase {

    /// 2026-10-06 19:46:37.671 UTC — the last play, and the stamp the incident pushes carried.
    private static let lastPlay = Date(timeIntervalSince1970: 1_791_315_997.671)
    /// 2026-10-06 23:18:56 UTC — the relaunched phone's first push.
    private static let relaunch = Date(timeIntervalSince1970: 1_791_328_736)

    private let epUrl = "https://cdn.example.com/five-stocks.mp3"

    private var container: ModelContainer!
    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!
    private var podcastManager: PodcastManager!
    private var clock: StepClock!
    private var tempDir: URL!
    private var queueFixture: AudioPersistenceFixture?
    private var queueFixtures: [AudioPersistenceFixture] = []

    override func setUp() async throws {
        try await super.setUp()
        clearAudioPersistenceDefaults()
        try newQueueFixture()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("now-playing-observation-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let audioManager { _ = try await audioManager.flushQueuePersistence() }
        for fixture in queueFixtures { try fixture.cleanUp() }
        queueFixtures = []
        queueFixture = nil
        clearAudioPersistenceDefaults()
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        podcastManager = nil
        playerManager = nil
        audioManager = nil
        container = nil
        clock = nil
        try await super.tearDown()
    }

    // MARK: - Fixture

    private func makeItem(position: Int) -> QueueItem {
        QueueItem(
            id: "guid-five-stocks",
            title: "5 Stocks Are Carrying The Market",
            podcastTitle: "Test Pod",
            audioUrl: epUrl,
            artworkUrl: nil,
            durationSeconds: 5400,
            positionSeconds: position,
            podcastUrl: "https://example.com/feed.xml",
            pubDate: nil
        )
    }

    private func newQueueFixture() throws {
        let fixture = try AudioPersistenceFixture()
        queueFixture = fixture
        queueFixtures.append(fixture)
    }

    /// Table rows are independent launches; an existing snapshot must not mask a new legacy seed.
    private func resetQueueFixture() async throws {
        if let audioManager { _ = try await audioManager.flushQueuePersistence() }
        try newQueueFixture()
    }

    /// The managers use a controlled clock and an optional gated URL resolver.
    private func buildWorld(start: Date, urlResolver: (any EpisodeURLResolving)? = nil) async throws {
        let fixture = try XCTUnwrap(queueFixture)
        let clock = StepClock(start)
        self.clock = clock
        let store = QueueSnapshotStore(fileURL: fixture.fileURL, legacy: QueueLegacyState(capturing: fixture.defaults))
        if let urlResolver {
            audioManager = AudioManager(now: { clock.now }, urlResolver: urlResolver,
                                        queueDefaults: fixture.defaults, queueSnapshotStore: store)
        } else {
            audioManager = AudioManager(now: { clock.now }, queueDefaults: fixture.defaults, queueSnapshotStore: store)
        }
        try await audioManager.awaitQueueRestoration()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        podcastManager = PodcastManager(modelContext: container.mainContext)
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = podcastManager
        playerManager.settingsManager = SettingsManager()
        playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: tempDir.appendingPathComponent("baselines.json"))
    }

    /// What the previous process left on disk when it stopped mid-play: the 30 s persist's
    /// position, and the stamp of the last transition before it. A nil `stamp` leaves no saved stamp at all.
    private func seedPreviousLaunch(position: Int, stamp: Date?) throws {
        let defaults = try XCTUnwrap(queueFixture).defaults
        let data = try JSONEncoder().encode(makeItem(position: position))
        defaults.set(data, forKey: "savedCurrentItem")
        defaults.set(Double(position), forKey: "savedCurrentPosition")
        if let stamp {
            defaults.set(stamp, forKey: "savedPlaybackEventTime")
        } else {
            defaults.removeObject(forKey: "savedPlaybackEventTime")
        }
    }

    private func connect(_ client: CASMockSyncClient) async {
        playerManager.setSyncClient(client, deviceId: "device")
        await playerManager.playbackSyncTask?.value
    }

    // MARK: - (a) a relaunched, untouched item is not pushed

    func test_Scenario_relaunchedUntouchedItem_backgroundFlushPushesNothing() async throws {
        try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay)
        try await buildWorld(start: Self.relaunch)
        try await audioManager.restoreQueue()
        XCTAssertEqual(audioManager.currentItem?.audioUrl, epUrl, "precondition: the item came back from disk")
        let client = CASMockSyncClient()
        await connect(client)

        await LifecycleSaves.pushPendingState(player: playerManager, podcast: podcastManager)

        let sent = await client.pushes.filter { $0.episodeUrl == epUrl }
        XCTAssertEqual(sent, [], """
            Nothing this launch observed the restored playhead, so there is no time to stamp it with. \
            The frozen 19:46:37.671 stamp belongs to the previous launch's last play, not to 3295, \
            and a CAS push is applied verbatim — it rewound a newer resolution in production.
            """)
    }

    /// A reconcile that adopts the server's row takes the server's pair, but it is not this device's observation of the
    /// episode: an episode whose only observation here is an adopt makes no now-playing claim, at any age (the adopt-only
    /// rule). The flush used to report the adopted pair as this device's claim, stamped at the row's own instant,
    /// which the server lands verbatim. Within the 30-minute cap it is the adopt-only rule that withholds the claim; past the cap both do.
    func test_Scenario_relaunchThenAdopt_flushClaimsNothing_atAnyAge() async throws {
        let resolvedAt = Date(timeIntervalSince1970: 1_791_328_224)   // 23:10:24, the resolution
        let rows: [(name: String, savedAt: Date)] = [
            ("saved 10 minutes before the relaunch: inside the 30-minute cap, so only the adopt-only rule withholds", Self.relaunch.addingTimeInterval(-600)),
            ("saved 3 h 32 min before the relaunch: over the 30-minute cap too", Self.lastPlay),
        ]
        for row in rows {
            clearAudioPersistenceDefaults()
            try await resetQueueFixture()
            try seedPreviousLaunch(position: 3295, stamp: row.savedAt)
            try await buildWorld(start: Self.relaunch)
            try await audioManager.restoreQueue()
            let client = CASMockSyncClient()
            await connect(client)

            audioManager.adoptRemotePosition(3309, eventTime: resolvedAt)
            XCTAssertEqual(audioManager.currentPosition, 3309, "\(row.name): precondition: the adopt took the server's position")
            await LifecycleSaves.pushPendingState(player: playerManager, podcast: podcastManager)

            let claims = await client.pushes.filter { $0.episodeUrl == self.epUrl && $0.nowPlaying == true }
            XCTAssertEqual(claims, [], "\(row.name): the adopted pair is the server's own, not a claim this device makes")
        }
    }

    // MARK: - A clear for an unobserved item asserts no position, stamped at the tap

    private func waitForPush(_ client: CASMockSyncClient, where match: @escaping (CASMockSyncClient.Push) -> Bool) async -> CASMockSyncClient.Push? {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let push = await client.pushes.first(where: match) { return push }
            await Task.yield()
        }
        XCTFail("timed out waiting for the push")
        return nil
    }

    /// Removing the current episode, or Siri's stop, still clears the server's now-playing claim, so the web stops showing
    /// it. For an item nothing this launch touched the clear names no position: the restored playhead and the previous
    /// launch's stamp are not an observation. It still carries a stamp, the instant of the tap:
    /// a stop with no stamp skips the server's event-time comparison and lands verbatim, over a newer claim another device
    /// made for the same episode. A touched item keeps the stamp of its observation, which is older than the tap.
    func test_removingTheCurrentEpisode_clearsWithoutAPosition_stampedAtTheTap_unlessThisLaunchObservedIt() async throws {
        let rows: [(name: String, touched: Bool, act: (PlayerManager) -> Void, position: Double?, stamp: Date)] = [
            ("restored and untouched", false, { $0.removeCurrentEpisodeFromQueue() }, nil, Self.relaunch.addingTimeInterval(12)),
            ("touched this launch", true, { $0.removeCurrentEpisodeFromQueue() }, 3295, Self.relaunch.addingTimeInterval(30)),
            ("Siri stop, restored and untouched", false, { $0.stopPlayback() }, nil, Self.relaunch.addingTimeInterval(12)),
        ]
        for row in rows {
            clearAudioPersistenceDefaults()
            try await resetQueueFixture()
            try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay)
            try await buildWorld(start: Self.relaunch)
            try await audioManager.restoreQueue()
            let client = CASMockSyncClient()
            await connect(client)
            if row.touched {
                clock.advance(by: 30)
                audioManager.seek(to: 3295)   // the listener touched it at relaunch + 30, where it already was
            }
            clock.advance(by: 12)

            row.act(playerManager)

            let clear = await waitForPush(client) { $0.episodeUrl == self.epUrl && $0.nowPlaying == false }
            XCTAssertEqual(clear?.positionSec, row.position, row.name)
            XCTAssertEqual(clear?.clientUpdatedAt, row.stamp, row.name)
        }
    }

    /// Clear Everything (and Siri's "clear my queue") stops the player like removing the current
    /// episode does, so it owes the server the same clear. Without it the row keeps
    /// `now_playing = true` and the next sync's Case 0 adopts the cleared episode back into the
    /// empty player. The push is captured before `stop()` nils the current item, and carries the
    /// stamp and position this launch observed, if any; failing an observation, no position and
    /// the instant of the tap.
    func test_clearingTheQueue_clearsTheServersNowPlaying_forTheEpisodeItStopped() async throws {
        let rows: [(name: String, touched: Bool, position: Double?, stamp: Date)] = [
            ("restored and untouched", false, nil, Self.relaunch.addingTimeInterval(12)),
            ("touched this launch", true, 3295, Self.relaunch.addingTimeInterval(30)),
        ]
        for row in rows {
            clearAudioPersistenceDefaults()
            try await resetQueueFixture()
            try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay)
            try await buildWorld(start: Self.relaunch)
            try await audioManager.restoreQueue()
            let client = CASMockSyncClient()
            await connect(client)
            if row.touched {
                clock.advance(by: 30)
                audioManager.seek(to: 3295)   // the listener touched it at relaunch + 30, where it already was
            }
            clock.advance(by: 12)

            let cleared = await playerManager.clearAllQueue().value
            XCTAssertTrue(cleared, row.name)
            XCTAssertNil(audioManager.currentItem, row.name)
            let clear = await waitForPush(client) { $0.episodeUrl == self.epUrl && $0.nowPlaying == false }
            XCTAssertEqual(clear?.positionSec, row.position, row.name)
            XCTAssertEqual(clear?.clientUpdatedAt, row.stamp, row.name)
        }
    }

    /// The stamped stop's ordering, this device's half: no progress row filed before a stop carries a stamp newer than the stop's, so a
    /// reading from before the tap can never outrank the stop. The stop's own `forceSyncProgress` files the last such row,
    /// at the observation's stamp; an untouched item files none, and its stop carries the tap time.
    ///
    /// The server's half (a pre-tap reading that arrives AFTER the stop is kept out, because `client_updated_at` takes the
    /// GREATEST) is pinned by the server's own tests (their fixture, `playback-sync-request-stamped-stop.json`, is
    /// vendored in `Fixtures/`).
    func test_noPositionFiledBeforeTheStop_carriesAStampNewerThanTheStop() async throws {
        let rows: [(name: String, touched: Bool)] = [
            ("touched this launch", true),
            ("restored and untouched", false),
        ]
        for row in rows {
            clearAudioPersistenceDefaults()
            try await resetQueueFixture()
            try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay)
            try await buildWorld(start: Self.relaunch)
            try await audioManager.restoreQueue()
            let client = CASMockSyncClient()
            await connect(client)
            if row.touched {
                clock.advance(by: 30)
                audioManager.seek(to: 3295)   // the listener touched it at relaunch + 30, where it already was
            }
            clock.advance(by: 12)

            playerManager.removeCurrentEpisodeFromQueue()

            let pushed = await waitForPush(client) { $0.episodeUrl == self.epUrl && $0.nowPlaying == false }
            let stop = try XCTUnwrap(pushed, row.name)
            let stamp = try XCTUnwrap(stop.clientUpdatedAt, "\(row.name): every stop carries a stamp")
            let filed = podcastManager.episodeActionSync.newestPlayStateAction(guid: "guid-five-stocks", audioUrl: epUrl)
            XCTAssertEqual(filed != nil, row.touched, "\(row.name): a progress row is filed exactly when this launch observed the playhead")
            XCTAssertLessThanOrEqual(filed?.timestamp ?? 0, Int(stamp.timeIntervalSince1970), row.name)
        }
    }

    /// pause, scrub while paused, clear the queue. The scrub's write lands with a stamp past the pause (a
    /// progress row is moved past the device's newest row so that it outranks it), and the server drops a stop
    /// that is strictly older than the row. So the stop carries the stamp of the last write that landed, as
    /// the very same `Date` that was sent: the server compares at microsecond precision, so a copy rounded to
    /// milliseconds or through a `TimeInterval` store would miss by a hair.
    func test_clearingTheQueue_stopCarriesTheStampOfTheLastLandedWrite_bitExact() async throws {
        try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay)
        try await buildWorld(start: Self.relaunch)
        try await audioManager.restoreQueue()
        let client = CASMockSyncClient()
        await connect(client)
        // Played this launch and stopped again, neither stamping: so the 30-minute cap does not withhold the claim below.
        audioManager.handlePlayerRateChange(1)
        audioManager.handlePlayerRateChange(0)
        clock.advance(by: 30)
        audioManager.seek(to: 3295)                   // the touch stamps relaunch + 30
        clock.advance(by: 5)
        playerManager.seek(to: 2000)                  // the paused scrub stamps relaunch + 35
        let landed = Self.relaunch.addingTimeInterval(36.123456789)
        await client.setResponse(ProPlaybackSyncResponse(count: 1, accepted: [.init(episodeUrl: epUrl, version: 7)], conflicts: []))
        let current = try XCTUnwrap(audioManager.currentItem)
        await playerManager.pushPlaybackWithCAS(item: current, positionSec: 2000, nowPlaying: true, completed: false,
                                                client: client, eventTime: landed, attempt: 1)

        playerManager.clearAllQueue()

        let stop = await waitForPush(client) { $0.episodeUrl == self.epUrl && $0.nowPlaying == false }
        XCTAssertEqual(stop?.clientUpdatedAt?.timeIntervalSinceReferenceDate.bitPattern,
                       landed.timeIntervalSinceReferenceDate.bitPattern)
    }

    /// The other two stop sites share the stamp, and a write that did NOT land (a conflict) does not count.
    func test_stopSites_shareTheLandedStamp_andIgnoreWritesTheServerRefused() async throws {
        for (name, stop, landedWins) in [
            ("remove the current episode", { (p: PlayerManager) in p.removeCurrentEpisodeFromQueue() }, true),
            ("stop", { (p: PlayerManager) in p.stopPlayback() }, true),
            ("refused write", { (p: PlayerManager) in p.removeCurrentEpisodeFromQueue() }, false),
        ] as [(String, (PlayerManager) -> Void, Bool)] {
            clearAudioPersistenceDefaults()
            try await resetQueueFixture()
            try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay)
            try await buildWorld(start: Self.relaunch)
            try await audioManager.restoreQueue()
            let client = CASMockSyncClient()
            await connect(client)
            // Played this launch and stopped again, neither stamping: so the 30-minute cap does not withhold the claim below.
            audioManager.handlePlayerRateChange(1)
            audioManager.handlePlayerRateChange(0)
            clock.advance(by: 30)
            audioManager.seek(to: 3295)   // the listener touched it at relaunch + 30, where it already was
            let landed = Self.relaunch.addingTimeInterval(41.5)
            let response = landedWins
                ? ProPlaybackSyncResponse(count: 1, accepted: [.init(episodeUrl: epUrl, version: 7)], conflicts: [])
                : ProPlaybackSyncResponse(count: 0, accepted: [], conflicts: [])
            await client.setResponse(response)
            let current = try XCTUnwrap(audioManager.currentItem)
            await playerManager.pushPlaybackWithCAS(item: current, positionSec: 3295, nowPlaying: true, completed: false,
                                                    client: client, eventTime: landed, attempt: 1)

            stop(playerManager)

            let sent = await waitForPush(client) { $0.episodeUrl == self.epUrl && $0.nowPlaying == false }
            let expected = landedWins ? landed : Self.relaunch.addingTimeInterval(30)
            XCTAssertEqual(sent?.clientUpdatedAt?.timeIntervalSinceReferenceDate.bitPattern,
                           expected.timeIntervalSinceReferenceDate.bitPattern, name)
        }
    }

    // MARK: - Next with nothing below pauses in place and keeps the pause hold

    /// Next with nothing left below in Up Next keeps an unfinished episode loaded, paused where it is (as the
    /// web's stopHere does). It used to stop and clear the server's now-playing; a pause is not a stop
    /// (the sync contract), so the episode keeps the pause hold instead: the claim `pause()` makes, at the final position and
    /// stamped at the instant playback stopped, and no `nowPlaying: false` and no owed stop. Every Next route gets it: the lock
    /// screen, headphones and CarPlay reach the engine without passing through `PlayerManager`. 1200 of 5400 is below the bar,
    /// so no completion speaks for the episode.
    func test_Scenario_nextWithNothingBelow_pausesInPlace_andKeepsThePauseHold_fromEveryRoute() async throws {
        let rows: [(name: String, act: (AudioManager, PlayerManager) -> Void)] = [
            ("lock screen / headphones / CarPlay", { audio, _ in audio.executeRemoteAction(.nextEpisode) }),
            ("player Next button / Mac menu", { _, player in player.skipToNext() }),
        ]
        for row in rows {
            clearAudioPersistenceDefaults()
            try await resetQueueFixture()
            try seedPreviousLaunch(position: 1200, stamp: Self.lastPlay)
            try await buildWorld(start: Self.relaunch)
            try await audioManager.restoreQueue()
            let client = CASMockSyncClient()
            await connect(client)
            clock.advance(by: 30)
            audioManager.handlePlayerRateChange(1)   // it plays this launch, which also lifts the 30-minute cap
            audioManager.seek(to: 1200)   // the listener touched it at relaunch + 30, where it already was
            clock.advance(by: 12)
            XCTAssertTrue(audioManager.queue.isEmpty, "\(row.name): precondition, nothing left in Up Next")
            let before = await client.pushes.filter { $0.episodeUrl == self.epUrl }
            XCTAssertEqual(before, [], "\(row.name): precondition, nothing was pushed before Next")

            row.act(audioManager, playerManager)

            let current = try XCTUnwrap(audioManager.currentItem, "\(row.name): Next with nothing below keeps the episode loaded")
            XCTAssertEqual(current.audioUrl, epUrl, row.name)
            XCTAssertFalse(audioManager.isPlaying, "\(row.name): paused")
            let hold = await waitForPush(client) { $0.episodeUrl == self.epUrl && $0.nowPlaying == true }
            XCTAssertEqual(hold?.positionSec, 1200, "\(row.name): the pause hold names the final position")
            XCTAssertEqual(hold?.clientUpdatedAt, Self.relaunch.addingTimeInterval(42), "\(row.name): stamped by the pause")
            for _ in 0..<50 { await Task.yield() }
            let clears = await client.pushes.filter { $0.episodeUrl == self.epUrl && $0.nowPlaying == false }
            XCTAssertEqual(clears, [], "\(row.name): a pause, not a stop (the pause hold)")
            XCTAssertNil(playerManager.playbackBaselines.pendingStop(for: epUrl, owner: playerManager.stopOutboxOwner ?? ""),
                         "\(row.name): no stop is owed")
        }
    }

    // MARK: - A stop during a load clears the episode being left (audit item 5)

    /// A switch hands the outgoing episode over before the incoming one loads, and clears the outgoing one's now-playing only
    /// once the load finishes. A stop inside that window found the INCOMING episode current, never claimed by this device, and
    /// pushed it `nowPlaying: false` with its seeded position as if observed, while the episode this device last claimed kept
    /// `now_playing = true`. The stop cancels the load, so the clear that would have followed never ran. The stop now clears
    /// the episode being left, with the position and instant observed when it was left, and consumes it, so no later load
    /// clears it again. B starts at 0: a non-zero position sends the load into a seek the simulator never completes.
    ///
    /// A that this launch never observed is cleared with no position (its restored playhead is not an observation)
    /// and the instant of the stop's tap, the later of the listener's two acts. The stop consumes A before it looks for
    /// a sync client, so a stop with none still ends the switch: otherwise a later load would clear A with a stale instant.
    func test_stopDuringALoad_clearsTheEpisodeBeingLeft_notTheOneStillLoading() async throws {
        // `stamp` nil: the instant of the tap. `connected` false: no sync client, so nothing is pushed.
        let rows: [(name: String, touched: Bool, connected: Bool, position: Double?, stamp: Date?)] = [
            ("A touched, then left", true, true, 3295, Self.relaunch.addingTimeInterval(30)),
            ("A restored and untouched, then left", false, true, nil, nil),
            ("no sync client", false, false, nil, nil),
        ]
        let bUrl = "https://cdn.example.com/b.mp3"
        let b = QueueItem(
            id: "guid-b", title: "B", podcastTitle: "Test Pod", audioUrl: bUrl, artworkUrl: nil,
            durationSeconds: 1800, positionSeconds: 0, podcastUrl: "https://example.com/feed.xml", pubDate: nil
        )
        for row in rows {
            clearAudioPersistenceDefaults()
            try await resetQueueFixture()
            let resolver = GatedURLResolver()
            try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay)
            try await buildWorld(start: Self.relaunch, urlResolver: resolver)
            try await audioManager.restoreQueue()
            let client = CASMockSyncClient()
            if row.connected { await connect(client) }
            if row.touched {
                clock.advance(by: 30)
                audioManager.seek(to: 3295)   // the listener touched A at relaunch + 30, where it already was
            }
            clock.advance(by: 5)
            await resolver.hold(bUrl)
            let load = Task { await self.audioManager.playEpisode(b) }
            await resolver.waitUntilHolding(bUrl)
            XCTAssertEqual(audioManager.currentItem?.audioUrl, bUrl, "\(row.name): precondition: B is current while it loads")
            XCTAssertTrue(audioManager.isInEpisodeTransition, "\(row.name): precondition: B's load is still in flight")
            XCTAssertEqual(playerManager.previousItemForSync?.audioUrl, epUrl, "\(row.name): precondition: the switch handed A over")

            clock.advance(by: 7)   // so the tap and the switch are different instants
            let tap = clock.now
            playerManager.stopPlayback()
            var first: CASMockSyncClient.Push?
            if row.connected { first = await waitForPush(client) { $0.nowPlaying == false } }
            await resolver.release(bUrl)
            _ = await load.value

            XCTAssertNil(playerManager.previousItemForSync, "\(row.name): consumed by the stop, so no later load clears A again")
            guard row.connected else { continue }
            let stop = try XCTUnwrap(first, "\(row.name): the stop clears an episode")
            XCTAssertEqual(stop.episodeUrl, epUrl,
                           "\(row.name): the stop clears the episode this device last claimed, not the one still loading")
            XCTAssertEqual(stop.positionSec, row.position, "\(row.name): A's position as it was left, only if it was observed")
            XCTAssertEqual(stop.clientUpdatedAt, row.stamp ?? tap,
                           "\(row.name): the instant A's position was observed, or failing that the instant of the tap")
            let loadingStops = await client.pushes.filter { $0.episodeUrl == bUrl && $0.nowPlaying == false }
            XCTAssertEqual(loadingStops, [], "\(row.name): B was never claimed here, so the stop owes it nothing")
        }
    }

    /// A stop during a load that left no episode behind: a cold-start play of the restored episode, or a same-episode reload
    /// for stream recovery. Nothing was handed over, so the stop clears the current episode. This launch observed it before
    /// the load, but the load in flight was never heard: the stop names no position, and carries the instant of the
    /// tap rather than the stamp of the observation before the load.
    func test_stopDuringALoadThatLeftNoEpisode_namesNoPosition_andCarriesTheTap() async throws {
        try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay)
        try await buildWorld(start: Self.relaunch)
        try await audioManager.restoreQueue()
        let client = CASMockSyncClient()
        await connect(client)
        clock.advance(by: 30)
        audioManager.seek(to: 3295)   // observed at relaunch + 30, so only the load can keep the position out
        audioManager.testableSetTransitionState(true)   // A reloading in place: no switch, nothing handed over
        XCTAssertTrue(audioManager.playbackObservedThisLaunch, "precondition: this launch observed A")
        XCTAssertNil(playerManager.previousItemForSync, "precondition: no switch, so no episode being left")

        clock.advance(by: 12)
        let tap = clock.now
        playerManager.stopPlayback()

        let pushed = await waitForPush(client) { $0.episodeUrl == self.epUrl && $0.nowPlaying == false }
        let stop = try XCTUnwrap(pushed, "the stop still clears the current episode")
        XCTAssertNil(stop.positionSec, "a load in flight was never heard, so its position is not an observation")
        XCTAssertEqual(stop.clientUpdatedAt, tap, "the instant of the tap, not the observation from before the load")
    }

    // MARK: - A stop that fails is kept, and replayed with its own stamp

    private func waitUntilNoStopInFlight(for url: String) async {
        let deadline = Date().addingTimeInterval(10)
        while playerManager.hasStopInFlight(for: url) {
            if Date() > deadline { return XCTFail("timed out waiting for the stop's first attempt to finish") }
            await Task.yield()
        }
    }

    /// A stop that cannot reach the server (offline, a timeout) was fired once and lost, and `stop()` then nilled the item, so
    /// nothing later could clear the row: it kept `now_playing = true`. The stop is now kept on disk before the item goes, and
    /// replayed with the stamp it was made with, however much later: a month here, because a stop is never aged out. The
    /// replay names the position only if this launch observed it, exactly as the first attempt did.
    func test_Scenario_aStopThatFailsOffline_isReplayedLater_withItsOriginalStamp_afterStopNilledTheItem() async throws {
        let rows: [(name: String, touched: Bool, position: Double?, stamp: Date)] = [
            ("touched this launch", true, 3295, Self.relaunch.addingTimeInterval(30)),
            ("restored and untouched", false, nil, Self.relaunch.addingTimeInterval(35)),
        ]
        for row in rows {
            clearAudioPersistenceDefaults()
            try await resetQueueFixture()
            try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay)
            try await buildWorld(start: Self.relaunch)
            try await audioManager.restoreQueue()
            let client = CASMockSyncClient()
            await client.setFailure(URLError(.notConnectedToInternet))
            await connect(client)
            if row.touched {
                clock.advance(by: 30)
                audioManager.seek(to: 3295)   // the listener touched it at relaunch + 30, where it already was
                clock.advance(by: 5)
            } else {
                clock.advance(by: 35)
            }

            playerManager.removeCurrentEpisodeFromQueue()
            _ = await waitForPush(client) { $0.episodeUrl == self.epUrl && $0.nowPlaying == false }
            await waitUntilNoStopInFlight(for: epUrl)

            XCTAssertNil(audioManager.currentItem, "\(row.name): precondition: the stop nilled the item")
            let owner = playerManager.stopOutboxOwner ?? ""
            XCTAssertEqual(playerManager.playbackBaselines.pendingStops(owner: owner).map(\.episodeUrl), [epUrl],
                           "\(row.name): the stop that failed is kept")

            clock.advance(by: 30 * 86_400)   // a month later: a stop is never aged out
            await client.setFailure(nil)
            await client.setResponse(ProPlaybackSyncResponse(count: 1, accepted: [.init(episodeUrl: epUrl, version: 9)], conflicts: []))
            await playerManager.drainStopOutbox(using: client)

            let stops = await client.pushes.filter { $0.episodeUrl == self.epUrl && $0.nowPlaying == false }
            XCTAssertEqual(stops.count, 2, "\(row.name): the attempt that failed, then the replay: \(stops)")
            XCTAssertEqual(stops.last?.clientUpdatedAt?.timeIntervalSinceReferenceDate.bitPattern,
                           row.stamp.timeIntervalSinceReferenceDate.bitPattern, "\(row.name): the replay carries the stop's own stamp")
            XCTAssertEqual(stops.last?.positionSec, row.position, "\(row.name): and the position only if it was observed")
            XCTAssertEqual(playerManager.playbackBaselines.pendingStops(owner: owner), [], "\(row.name): the ack retires it")
        }
    }

    // MARK: - A stopped episode is not adopted back while its stop is owed

    /// Stops the restored episode `stopOffset` seconds after the relaunch on a client that is offline, so the stop is kept,
    /// owed, with the tap's stamp. The player is then empty. Returns the stop's stamp.
    @discardableResult
    private func stopTheRestoredEpisodeOffline(after stopOffset: TimeInterval = 12) async throws -> Date {
        clearAudioPersistenceDefaults()
        try await resetQueueFixture()
        try? FileManager.default.removeItem(at: tempDir)   // a row starts owing nothing: no stop left by the row before
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay)
        try await buildWorld(start: Self.relaunch, urlResolver: GatedURLResolver())   // unheld URLs echo back: no real host
        try await audioManager.restoreQueue()
        let client = CASMockSyncClient()
        await client.setFailure(URLError(.notConnectedToInternet))
        await connect(client)
        clock.advance(by: stopOffset)
        playerManager.removeCurrentEpisodeFromQueue()
        _ = await waitForPush(client) { $0.episodeUrl == self.epUrl && $0.nowPlaying == false }
        await waitUntilNoStopInFlight(for: epUrl)
        let owner = playerManager.stopOutboxOwner ?? ""
        let tap = Self.relaunch.addingTimeInterval(stopOffset)
        XCTAssertNil(audioManager.currentItem, "precondition: the stop emptied the player")
        XCTAssertEqual(playerManager.playbackBaselines.pendingStop(for: epUrl, owner: owner)?.eventTime, tap,
                       "precondition: the stop is owed, stamped at the tap")
        return tap
    }

    /// The server's row for the stopped episode as `/playback/current` still serves it: now-playing, because the stop has not
    /// landed. Position 0, so the adopt's load does not seek. No `updatedAt` unless given, so Case 0's 24 h guard is not what
    /// decides. Its times are written as the wire writes them, RFC 3339 rounded to the millisecond.
    private func stillPlayingRow(clientUpdatedAt: Date?, updatedAt: Date? = nil) -> ProPlaybackState {
        let wire = ISO8601DateFormatter()
        wire.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml", episodeUrl: epUrl, episodeGuid: "guid-five-stocks",
            positionSec: 0, durationSec: 5400, title: nil, podcastTitle: nil, artUrl: nil,
            updatedAt: updatedAt.map { wire.string(from: $0) },
            nowPlaying: true, completed: false, hidden: nil,
            clientUpdatedAt: clientUpdatedAt.map { wire.string(from: $0) }
        )
    }

    /// A stop that has not landed leaves the server's row `now_playing = true`, so the next sync found the player it emptied
    /// empty, read the row as another device's handoff, and loaded the stopped episode back (Case 0, from every caller: the
    /// launch restore, step 5e, the Mac foreground reconcile, the panel refresh). Until the server answers for the stop, the
    /// stop outranks a row it is at least as new as at the wire's millisecond precision: the stop lands over it once sent. A
    /// row newer than the stop is another device's claim made after the tap, and is adopted. A row with no stamp at all cannot
    /// outrank the stop. The rounding row carries the stop's own instant, which the wire rounds up past the stop's `Date`:
    /// the server holds the two as equal, so the stop still outranks it (an exact `Date` comparison adopted it).
    func test_emptyPlayer_doesNotReadoptAnEpisodeWhoseStopHasNotLanded() async throws {
        // Times are seconds after the relaunch.
        let rows: [(name: String, stopAt: TimeInterval, clientUpdatedAt: TimeInterval?, adopted: Bool)] = [
            ("row older than the stop", 12, 5, false),
            ("row with no stamp", 12, nil, false),
            ("EDGE: row stamped at the stop's instant, rounded up to the next millisecond on the wire", 12.0006, 12.0006, false),
            ("row newer than the stop", 12, 60, true),
        ]
        for row in rows {
            let stamp = try await stopTheRestoredEpisodeOffline(after: row.stopAt)
            let state = stillPlayingRow(clientUpdatedAt: row.clientUpdatedAt.map { Self.relaunch.addingTimeInterval($0) })
            if row.clientUpdatedAt == row.stopAt {
                XCTAssertGreaterThan(try XCTUnwrap(state.clientUpdatedAtDate), stamp, "\(row.name): precondition: the wire rounded up")
            }

            await playerManager.reconcileNowPlayingWithServer(preFetchedState: state)

            XCTAssertEqual(audioManager.currentItem?.audioUrl, row.adopted ? epUrl : nil, row.name)
        }
    }

    /// Case 2's counterpart: the listener stopped A and moved on to B, paused. The row for A still says now-playing because
    /// the stop has not landed, and a paused player switched to it. B is touched with a seek at the instant of the stop, so the
    /// older row (relaunch + 8) is within 5 s of this device's last local change and is not skipped as stale: the owed stop is
    /// what keeps it out. The newer arrival-time row pins the `clientUpdatedAt ?? updatedAt` fallback: without it the row
    /// reads as unstamped and is kept out. The rounding row is Case 0's.
    func test_pausedPlayer_doesNotSwitchToAnEpisodeWhoseStopHasNotLanded() async throws {
        // Times are seconds after the relaunch.
        let rows: [(name: String, stopAt: TimeInterval, clientUpdatedAt: TimeInterval?, updatedAt: TimeInterval?, adopted: Bool)] = [
            ("row older than the stop", 12, 8, nil, false),
            ("row with only an arrival time, older than the stop", 12, nil, 8, false),
            ("EDGE: row stamped at the stop's instant, rounded up to the next millisecond on the wire", 12.0006, 12.0006, nil, false),
            ("row newer than the stop", 12, 60, nil, true),
            ("row with only an arrival time, newer than the stop", 12, nil, 60, true),
        ]
        let bUrl = "https://cdn.example.com/b.mp3"
        for row in rows {
            let stamp = try await stopTheRestoredEpisodeOffline(after: row.stopAt)
            audioManager.currentItem = QueueItem(
                id: "guid-b", title: "B", podcastTitle: "Test Pod", audioUrl: bUrl, artworkUrl: nil,
                durationSeconds: 1800, positionSeconds: 120, podcastUrl: "https://example.com/feed.xml", pubDate: nil
            )
            audioManager.seek(to: 120)   // the listener's last local change, at the instant of the stop
            XCTAssertFalse(audioManager.isPlaying, "\(row.name): precondition: paused, so Case 2 may switch")
            let state = stillPlayingRow(clientUpdatedAt: row.clientUpdatedAt.map { Self.relaunch.addingTimeInterval($0) },
                                        updatedAt: row.updatedAt.map { Self.relaunch.addingTimeInterval($0) })
            if row.clientUpdatedAt == row.stopAt {
                XCTAssertGreaterThan(try XCTUnwrap(state.clientUpdatedAtDate), stamp, "\(row.name): precondition: the wire rounded up")
            }

            await playerManager.reconcileNowPlayingWithServer(preFetchedState: state)

            XCTAssertEqual(audioManager.currentItem?.audioUrl, row.adopted ? epUrl : bUrl, row.name)
        }
    }

    // MARK: - Switching episodes clears the outgoing one

    /// Switching episodes clears the outgoing one. Its position may go out only with the
    /// instant `trackPreviousItem` saw it, and only if this launch observed it at all: a
    /// restored, untouched item carries the previous launch's stamp beside its playhead. That
    /// clear still carries a stamp, the instant of the switch, which is a listener's act.
    /// A switch nothing tracked has no instant. `Date()` was the
    /// fallback for that, a fresh stamp on an old position.
    func test_outgoingEpisodeClear_carriesAPositionOnlyWithItsObservedInstant() async throws {
        let rows: [(name: String, touched: Bool, tracked: Bool, position: Double?, stamp: Date?)] = [
            ("restored and untouched", false, true, nil, Self.relaunch.addingTimeInterval(12)),
            ("no trackPreviousItem for this switch", true, false, nil, nil),
            ("played, then switched", true, true, 3295, Self.relaunch.addingTimeInterval(30)),
        ]
        for row in rows {
            clearAudioPersistenceDefaults()
            try await resetQueueFixture()
            try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay)
            try await buildWorld(start: Self.relaunch)
            try await audioManager.restoreQueue()
            let outgoing = try XCTUnwrap(audioManager.currentItem)
            let client = CASMockSyncClient()
            await connect(client)
            if row.touched {
                clock.advance(by: 30)
                audioManager.seek(to: 3295)   // the listener touched it at relaunch + 30, where it already was
            }
            clock.advance(by: 12)
            if row.tracked { playerManager.trackPreviousItem(outgoing) }

            audioManager.currentItem = QueueItem(
                id: "guid-next", title: "Next", podcastTitle: "Test Pod",
                audioUrl: "https://cdn.example.com/next.mp3", artworkUrl: nil,
                durationSeconds: 1800, positionSeconds: 0,
                podcastUrl: "https://example.com/feed.xml", pubDate: nil
            )
            playerManager.syncNowPlayingToProServer(nowPlaying: true, clearingPrevious: outgoing)

            let clear = await waitForPush(client) { $0.episodeUrl == self.epUrl && $0.nowPlaying == false }
            XCTAssertEqual(clear?.positionSec, row.position, row.name)
            XCTAssertEqual(clear?.clientUpdatedAt, row.stamp, row.name)
        }
    }

    /// Through the real switch: the leave hook runs as `playEpisode` starts, and the clear goes out only once the incoming
    /// episode has loaded. For a restored episode nothing this launch touched, the clear names no position and is stamped
    /// with the instant of the switch, not the instant it is sent. Unstamped, it landed verbatim, and the stop's re-assert
    /// would carry the same NULL stamp. `onItemChanged` is raised by hand while B's load is held, as the load raises it once
    /// it finishes, so the result does not depend on a fake URL loading in the simulator.
    func test_outgoingEpisodeClear_ofAnUnobservedEpisode_carriesTheSwitchInstant_andNoPosition() async throws {
        let resolver = GatedURLResolver()
        let bUrl = "https://cdn.example.com/b.mp3"
        let b = QueueItem(
            id: "guid-b", title: "B", podcastTitle: "Test Pod", audioUrl: bUrl, artworkUrl: nil,
            durationSeconds: 1800, positionSeconds: 0, podcastUrl: "https://example.com/feed.xml", pubDate: nil
        )
        try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay)
        try await buildWorld(start: Self.relaunch, urlResolver: resolver)
        try await audioManager.restoreQueue()
        let client = CASMockSyncClient()
        await connect(client)
        clock.advance(by: 12)
        await resolver.hold(bUrl)
        let load = Task { await self.audioManager.playEpisode(b) }
        await resolver.waitUntilHolding(bUrl)

        clock.advance(by: 7)          // the load takes time; the clear is sent after it
        audioManager.onItemChanged?(b)
        let clear = await waitForPush(client) { $0.episodeUrl == self.epUrl && $0.nowPlaying == false }
        await resolver.release(bUrl)
        _ = await load.value

        XCTAssertNotNil(clear, "the switch clears the episode being left")
        XCTAssertNil(clear?.positionSec, "nothing this launch observed A's restored playhead")
        XCTAssertEqual(clear?.clientUpdatedAt, Self.relaunch.addingTimeInterval(12),
                       "stamped with the instant of the switch, not the instant the clear was sent, and never NULL")
    }

    /// The plain switch is not a re-add (read-first re-add). Tapping another episode puts
    /// the one being left back on top of Up Next locally (`playEpisode(preserveCurrent: true)`), and the server hears of that only
    /// through the queue push: no `/queue/add`, so no read of the episode's row either. `/queue/sync` cannot un-complete, and the
    /// server filters completed rows out of queue answers. The client has both the per-episode read and queue sync, so the
    /// absence is the switch's, not the client's. `onItemChanged` is raised by hand while B's load is held, as in the test above.
    func test_plainSwitch_putsTheEpisodeBeingLeftOnTop_withNoReadAndNoQueueAdd() async throws {
        let resolver = GatedURLResolver()
        let bUrl = "https://cdn.example.com/b.mp3"
        let b = QueueItem(
            id: "guid-b", title: "B", podcastTitle: "Test Pod", audioUrl: bUrl, artworkUrl: nil,
            durationSeconds: 1800, positionSeconds: 0, podcastUrl: "https://example.com/feed.xml", pubDate: nil
        )
        try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay)
        try await buildWorld(start: Self.relaunch, urlResolver: resolver)
        try await audioManager.restoreQueue()
        let client = NowPlayingPushRecorder()
        playerManager.setSyncClient(client, deviceId: "device")
        await playerManager.playbackSyncTask?.value
        await client.setReadsPerEpisode(true)
        XCTAssertFalse(playerManager.queueWritesBlocked, "precondition: this account may write the server queue")
        clock.advance(by: 12)
        await resolver.hold(bUrl)
        let load = Task { await self.audioManager.playEpisode(b, preserveCurrent: true) }
        await resolver.waitUntilHolding(bUrl)
        XCTAssertEqual(audioManager.queue.first?.audioUrl, epUrl, "precondition: the switch put A back on top of Up Next")

        audioManager.onItemChanged?(b)
        await resolver.release(bUrl)
        _ = await load.value
        let deadline = Date().addingTimeInterval(10)
        while !(await client.calls.contains(where: { $0.episodeUrl == self.epUrl && $0.nowPlaying == false })),
              Date() < deadline {
            await Task.yield()
        }
        await letFireAndForgetPushesRun()

        let calls = await client.calls
        XCTAssertTrue(calls.contains { $0.episodeUrl == epUrl && $0.nowPlaying == false },
                      "precondition: the switch's own clear of A went out, so the switch path ran: \(calls)")
        let reads = await client.readRequests
        XCTAssertEqual(reads, [], "the plain switch reads no episode's row")
        let added = await client.addedToQueue
        XCTAssertEqual(added, [], "the plain switch sends no /queue/add")
    }

    // MARK: - (b) an involuntary stop stamps the stop

    func test_involuntaryStop_stampsTheInstantPlaybackStopped() async throws {
        try await buildWorld(start: Self.lastPlay)
        audioManager.currentItem = makeItem(position: 2356)
        audioManager.setWantsPlaybackForTest(true)
        audioManager.isPlaying = true

        // Sixteen minutes of playback move the position without restamping — correct while
        // playing, because the push reports `now`. Then the stream dies.
        clock.advance(by: 960)
        audioManager.currentPosition = 3309
        audioManager.handlePlayerRateChange(0)

        XCTAssertFalse(audioManager.isPlaying)
        XCTAssertEqual(audioManager.playbackEventTimeForSync, Self.lastPlay.addingTimeInterval(960), """
            3309 was observed when the engine stopped. Left at the last play, the next push pairs \
            it with a time 16 minutes earlier than anyone saw it.
            """)
    }

    /// Only a stop of playing audio that nobody asked for is a new observation. A pause or
    /// stop stamps itself before the engine reports the rate, and a cross-device adopt
    /// (`playEpisode(autoPlay: false, eventTime:)`) clears the intent first — stamping there
    /// would re-brand another device's observation as this one's.
    func test_rateChange_stampsOnlyAnInvoluntaryStopOfPlayingAudio() async throws {
        let rows: [(name: String, wantsPlayback: Bool, isPlaying: Bool, rate: Float, stamps: Bool)] = [
            ("engine stopped under a listener", true, true, 0, true),
            ("pause / stop / adopt: intent already cleared", false, true, 0, false),
            ("already stopped: no transition", true, false, 0, false),
            ("rate change while playing", true, true, 1.5, false),
            ("playback starting", true, false, 1, false),
        ]
        for row in rows {
            try await resetQueueFixture()
            try await buildWorld(start: Self.lastPlay)
            audioManager.currentItem = makeItem(position: 2356)
            audioManager.setWantsPlaybackForTest(row.wantsPlayback)
            audioManager.isPlaying = row.isPlaying
            let before = audioManager.playbackEventTime

            clock.advance(by: 960)
            audioManager.handlePlayerRateChange(row.rate)

            XCTAssertEqual(audioManager.playbackEventTime,
                           row.stamps ? Self.lastPlay.addingTimeInterval(960) : before,
                           row.name)
            XCTAssertEqual(audioManager.isPlaying, row.rate > 0, "\(row.name): isPlaying mirrors the rate")
        }
    }

    /// Terminal failure turns a playing engine off without `pause()`, and it clears the intent
    /// first. Its notification and the rate's arrive on the main queue in no guaranteed order,
    /// so when the failure runs first the rate observer sees no transition and stamps nothing.
    func test_terminalFailure_stampsTheStopOfPlayingAudio() async throws {
        let rows: [(name: String, isPlaying: Bool, stamps: Bool)] = [
            ("failure handled before the rate observer", true, true),
            ("rate observer already stamped the stop", false, false),
        ]
        for row in rows {
            try await resetQueueFixture()
            try await buildWorld(start: Self.lastPlay)
            audioManager.currentItem = makeItem(position: 3309)
            audioManager.isPlaying = row.isPlaying
            let before = audioManager.playbackEventTime

            clock.advance(by: 960)
            audioManager.enterPlaybackFailedState()

            XCTAssertEqual(audioManager.playbackEventTime,
                           row.stamps ? Self.lastPlay.addingTimeInterval(960) : before,
                           row.name)
            XCTAssertFalse(audioManager.isPlaying, row.name)
        }
    }

    // MARK: - (c) a pause that pauses nothing observes nothing

    /// Pause pressed on a restored item that nothing this launch has played: Siri, the lock screen / AirPods / CarPlay pause
    /// command, the Watch, or a sleep timer that runs out. Nothing was playing, so nothing changed: the pause observes nothing
    /// and the stamp stays at the previous launch's last play. It used to stamp the tap and mark the item observed, so the
    /// flush, step 5d and the paused tick published the restored playhead as heard at the tap, with `nowPlaying: true`, over
    /// a newer row from another device (door 2). The Siri and remote pauses also claimed now-playing at once through
    /// `recordPause`, which now claims only an observed episode.
    func test_Scenario_pauseOnAnIdleRestoredItem_observesNothing_andClaimsNothing() async throws {
        let rows: [(name: String, act: @MainActor (AudioManager, PlayerManager) async -> Void)] = [
            ("Siri pause", { audio, player in
                let settings = SettingsManager()
                let timer = SleepTimerManager()
                let siri = SiriIntentHandler(audio: audio, player: player, settings: settings, sleepTimer: timer,
                                             podcastManager: nil, downloadManager: nil, navigationState: nil,
                                             chapterCoordinator: nil)
                _ = await siri.handle(.pause)
                withExtendedLifetime((settings, timer)) {}   // the handler holds them weakly
            }),
            ("lock-screen / AirPods / CarPlay pause command", { audio, _ in audio.handleRemotePause() }),
            ("an engine pause with nothing playing", { audio, _ in audio.pause() }),
            ("Watch pause or sleep-timer expiry", { _, player in _ = player.pauseIfMeantToPlay(source: "sleep timer") }),
        ]
        for row in rows {
            clearAudioPersistenceDefaults()
            try await resetQueueFixture()
            try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay)
            try await buildWorld(start: Self.relaunch)
            try await audioManager.restoreQueue()
            let client = CASMockSyncClient()
            await connect(client)
            let restored = try XCTUnwrap(audioManager.currentItem, "\(row.name): precondition: the item came back from disk")
            clock.advance(by: 30)

            await row.act(audioManager, playerManager)

            XCTAssertFalse(audioManager.playbackObservedThisLaunch, "\(row.name): nothing was playing, so nothing was observed")
            XCTAssertEqual(audioManager.playbackEventTime, Self.lastPlay, "\(row.name): the stamp stays at the last play")
            XCTAssertNil(playerManager.progressActionTimestamp(item: restored, position: 3295),
                         "\(row.name): no progress row is filed for a playhead nobody heard")
            await LifecycleSaves.pushPendingState(player: playerManager, podcast: podcastManager)
            let claims = await client.pushes.filter { $0.episodeUrl == self.epUrl && $0.nowPlaying == true }
            XCTAssertEqual(claims, [], "\(row.name): an idle pause claims nothing")
        }
    }

    // MARK: - A playhead nobody has heard is not sent as heard

    /// A play at a restored position nobody has heard is not an observation of that position.
    /// What moved the playhead decides: the engine producing audio, a seek, or an adopt that carries the instant it was
    /// observed makes it heard, and so does a stop, which leaves nothing loaded. A restore, an adopt with no instant, a clock
    /// tick with the engine stopped, and the cold start's reload of the same episode leave it unheard. The cold start stamps
    /// the play (the listener acted), so "observed this launch" and "heard" part company there.
    func test_positionAwaitsObservation_tracksWhatProducedThePlayhead_table() async throws {
        let resolvedAt = Self.relaunch.addingTimeInterval(-512)
        let rows: [(name: String, act: @MainActor (AudioManager, GatedURLResolver, String) async -> Void, awaits: Bool,
                    observed: Bool?)] = [
            ("restored from disk", { _, _, _ in }, true, false),
            ("the engine played it", { audio, _, _ in audio.testablePlayerTick(3300) }, false, nil),
            ("EDGE: a clock tick with the engine stopped", { audio, _, _ in
                audio.testablePlayerTick(3300, engineIsRunning: false)
            }, true, nil),
            ("the listener sought", { audio, _, _ in audio.seek(to: 100) }, false, true),
            ("an adopt that carries its observed instant", { audio, _, _ in
                audio.adoptRemotePosition(3309, eventTime: resolvedAt)
            }, false, true),
            ("EDGE: an adopt with no instant", { audio, _, _ in audio.adoptRemotePosition(3309, eventTime: nil) }, true, true),
            ("Play, the cold start still loading", { audio, resolver, url in
                audio.play()
                await resolver.waitUntilHolding(url)
            }, true, true),
            ("a stop", { audio, _, _ in audio.stop() }, false, true),
        ]
        for row in rows {
            clearAudioPersistenceDefaults()
            try await resetQueueFixture()
            let resolver = GatedURLResolver()
            await resolver.hold(epUrl)
            try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay)
            try await buildWorld(start: Self.relaunch, urlResolver: resolver)
            try await audioManager.restoreQueue()
            XCTAssertEqual(audioManager.currentItem?.audioUrl, epUrl, "\(row.name): precondition: the item came back from disk")
            clock.advance(by: 30)

            await row.act(audioManager, resolver, epUrl)

            XCTAssertEqual(audioManager.positionAwaitsObservation, row.awaits, "\(row.name)")
            if let observed = row.observed {
                XCTAssertEqual(audioManager.playbackObservedThisLaunch, observed, "\(row.name): observed this launch")
            }
            // The parked load bails at its ownership check once the stop has replaced it, before any seek.
            audioManager.stop()
            await resolver.release(epUrl)
        }
    }

    /// The claim a load or a pause makes for an episode whose playhead nobody has heard yet: the cold start (Play on the
    /// restored episode, from the app, the lock screen, AirPods, the car, the widget or Siri) and a queue row's load at its
    /// saved place (CarPlay's Up Next, the Mac menu bar). It still says which episode is playing, stamped at the act, but
    /// it names no position: the server keeps the one it holds until this device has heard audio. It used to send the
    /// restored snapshot stamped at the play, which outranked a newer position another device had written.
    func test_aClaimBeforeAnyAudioWasHeard_omitsThePosition_andCarriesTheActsStamp_table() async throws {
        let rows: [(name: String, restores: Bool,
                    start: @MainActor (NowPlayingObservationTests) -> Task<Void, Never>?, heard: Bool, position: Double?)] = [
            ("cold start: Play on the restored episode", true, { t in t.audioManager.play(); return nil }, false, nil),
            ("a queue row's load at its saved place (CarPlay Up Next, the Mac menu bar)", false, { t in
                let row = t.makeItem(position: 1800)
                guard let audio = t.audioManager else { return nil }
                return Task { await audio.playEpisode(row, initialPosition: TimeInterval(row.positionSeconds), preserveCurrent: true) }
            }, false, nil),
            ("control: the engine has played it", true, { t in t.audioManager.play(); return nil }, true, 3300),
        ]
        for row in rows {
            clearAudioPersistenceDefaults()
            try await resetQueueFixture()
            let resolver = GatedURLResolver()
            await resolver.hold(epUrl)
            if row.restores { try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay) }
            try await buildWorld(start: Self.relaunch, urlResolver: resolver)
            if row.restores { try await audioManager.restoreQueue() }
            let client = CASMockSyncClient()
            await connect(client)
            clock.advance(by: 30)

            let load = row.start(self)
            await resolver.waitUntilHolding(epUrl)
            if row.heard { audioManager.testablePlayerTick(3300) }
            await playerManager.syncNowPlayingToProServer(nowPlaying: true)?.value

            let claims = await client.pushes.filter { $0.episodeUrl == self.epUrl && $0.nowPlaying == true }
            XCTAssertEqual(claims.count, 1, "\(row.name): \(claims)")
            XCTAssertEqual(claims.first?.positionSec, row.position, "\(row.name): a position only once audio was heard")
            XCTAssertEqual(claims.first?.clientUpdatedAt, Self.relaunch.addingTimeInterval(30), "\(row.name): the act's stamp")

            audioManager.stop()
            await resolver.release(epUrl)
            _ = await load?.value
        }
    }

    /// A stop after a cold start whose load has finished but whose audio has not started (still buffering): the play stamped
    /// the clock, so the episode counts as observed this launch, but the playhead is still the restored snapshot. The stop
    /// names no position and carries the instant of its tap, and its progress flush files no row for the snapshot.
    /// It used to send 3295 stamped at the play, and file it, which put the snapshot back on the server as newly heard.
    func test_aStopAfterAColdStartNobodyHeard_omitsThePosition_andCarriesTheTapTime() async throws {
        let resolver = GatedURLResolver()
        await resolver.hold(epUrl)
        try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay)
        try await buildWorld(start: Self.relaunch, urlResolver: resolver)
        try await audioManager.restoreQueue()
        let restored = try XCTUnwrap(audioManager.currentItem, "precondition: the item came back from disk")
        let client = CASMockSyncClient()
        await connect(client)
        clock.advance(by: 30)
        audioManager.play()
        await resolver.waitUntilHolding(epUrl)
        audioManager.testableSetTransitionState(false)   // the load is done; the engine has produced nothing yet
        XCTAssertTrue(audioManager.playbackObservedThisLaunch, "precondition: the play is an act on the episode")
        XCTAssertFalse(audioManager.isLoadingNewEpisode, "precondition: no load in flight keeps the position out")
        XCTAssertNil(playerManager.progressActionTimestamp(item: restored, position: 3295),
                     "the stop's progress flush files no row for a playhead nobody heard")

        clock.advance(by: 12)
        let tap = clock.now
        playerManager.stopPlayback()

        let pushed = await waitForPush(client) { $0.episodeUrl == self.epUrl && $0.nowPlaying == false }
        let stop = try XCTUnwrap(pushed, "the stop clears the episode")
        XCTAssertNil(stop.positionSec, "nobody heard the restored playhead, so the stop does not name it")
        XCTAssertEqual(stop.clientUpdatedAt, tap, "the instant of the tap, not the play's stamp beside a snapshot")
        await resolver.release(epUrl)
    }

    /// A follow-up to the unheard-playhead fix: a switch away from an episode whose playhead nobody has heard yet clears it with no position,
    /// stamped at the act that left it, on both routes that clear the episode being left: the incoming load finishing
    /// (`syncNowPlayingToProServer(clearingPrevious:)`) and a stop during that load (`recordStop`'s load branch). The leave hook
    /// read "observed this launch" alone, and a play or a load stamps that before any audio, so the clear sent the restored or
    /// saved snapshot as heard: stamped at the load, or at the switch itself once Play had marked the engine playing. Either
    /// way a playhead was attributed to an episode its media never held, and the server's event-time arm takes it over an older
    /// reading another device actually heard. A load of another episode marks its playhead unheard before it first suspends,
    /// so leaving B while B still loads is the same case. The control heard audio first and keeps its position, observed live
    /// at the switch. The incoming load is held at its redirect and `onItemChanged` raised by hand, as the load raises it once
    /// it finishes, so nothing depends on a fake URL loading in the simulator.
    func test_aSwitchBeforeAnyAudioWasHeard_clearsTheEpisodeLeft_withNoPosition_stampedAtTheTap_table() async throws {
        enum Route { case incomingLoadFinishes, stopDuringTheIncomingLoad }
        let bUrl = "https://cdn.example.com/b.mp3"
        let cUrl = "https://cdn.example.com/c.mp3"
        func episode(_ id: String, url: String, position: Int) -> QueueItem {
            QueueItem(id: id, title: id, podcastTitle: "Test Pod", audioUrl: url, artworkUrl: nil, durationSeconds: 1800,
                      positionSeconds: position, podcastUrl: "https://example.com/feed.xml", pubDate: nil)
        }
        typealias Leave = @MainActor (NowPlayingObservationTests, GatedURLResolver) async -> Task<Void, Never>?
        let coldStart: Leave = { t, resolver in
            t.audioManager.play()
            await resolver.waitUntilHolding(t.epUrl)
            return nil
        }
        // `left`: the episode the switch leaves. `heard`: the position its clear names, nil for none. Every clear is stamped at
        // the act that left the episode: the switch, or the stop during the incoming load.
        let rows: [(name: String, restores: Bool, leave: Leave, left: String, route: Route, heard: Double?)] = [
            ("cold start: Play on the restored episode, its load still in flight", true, coldStart, epUrl,
             .incomingLoadFinishes, nil),
            ("cold start: Play on the restored episode, loaded, its audio not started", true, { t, resolver in
                _ = await coldStart(t, resolver)
                t.audioManager.testableSetTransitionState(false)
                return nil
            }, epUrl, .incomingLoadFinishes, nil),
            ("a queue row's load at its saved place (CarPlay Up Next, the Mac menu bar)", false, { t, resolver in
                let row = t.makeItem(position: 1800)
                guard let audio = t.audioManager else { return nil }
                let load = Task {
                    await audio.playEpisode(row, initialPosition: TimeInterval(row.positionSeconds), preserveCurrent: true)
                }
                await resolver.waitUntilHolding(t.epUrl)
                return load
            }, epUrl, .incomingLoadFinishes, nil),
            ("B still loading when C is tapped", true, { t, resolver in
                t.audioManager.seek(to: 3295)   // A heard: the listener's place in it
                t.clock.advance(by: 5)
                guard let audio = t.audioManager else { return nil }
                let load = Task { await audio.playEpisode(episode("guid-b", url: bUrl, position: 600)) }
                await resolver.waitUntilHolding(bUrl)
                return load
            }, bUrl, .incomingLoadFinishes, nil),
            ("a stop during the next episode's load, after a cold start nobody heard", true, coldStart, epUrl,
             .stopDuringTheIncomingLoad, nil),
            ("control: the engine played it, then the switch", true, { t, resolver in
                _ = await coldStart(t, resolver)
                t.audioManager.testablePlayerTick(3300)
                return nil
            }, epUrl, .incomingLoadFinishes, 3300),
        ]
        for row in rows {
            clearAudioPersistenceDefaults()
            try await resetQueueFixture()
            let resolver = GatedURLResolver()
            for url in [epUrl, bUrl, cUrl] { await resolver.hold(url) }
            if row.restores { try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay) }
            try await buildWorld(start: Self.relaunch, urlResolver: resolver)
            if row.restores { try await audioManager.restoreQueue() }
            let client = CASMockSyncClient()
            await connect(client)
            clock.advance(by: 30)
            let leftLoad = await row.leave(self, resolver)
            XCTAssertEqual(audioManager.currentItem?.audioUrl, row.left, "\(row.name): precondition: the episode to leave is current")

            clock.advance(by: 12)
            var tap = clock.now
            let next = episode("guid-c", url: cUrl, position: 0)
            let load = Task { await self.audioManager.playEpisode(next) }
            await resolver.waitUntilHolding(cUrl)
            XCTAssertEqual(playerManager.previousItemForSync?.audioUrl, row.left,
                           "\(row.name): precondition: the switch handed it over")
            clock.advance(by: 7)   // the load takes time; the clear goes out after it
            switch row.route {
            case .incomingLoadFinishes:
                audioManager.onItemChanged?(next)
            case .stopDuringTheIncomingLoad:
                tap = clock.now
                playerManager.stopPlayback()
            }
            let clear = await waitForPush(client) { $0.episodeUrl == row.left && $0.nowPlaying == false }

            XCTAssertNotNil(clear, "\(row.name): the episode left is cleared")
            XCTAssertEqual(clear?.positionSec, row.heard,
                           "\(row.name): a position only once audio was heard, never the snapshot its media did not hold yet")
            XCTAssertEqual(clear?.clientUpdatedAt, tap, "\(row.name): the act that left it, never the stamp of the play or the load")

            audioManager.stop()
            for url in [epUrl, bUrl, cUrl] { await resolver.release(url) }
            _ = await load.value
            _ = await leftLoad?.value
        }
    }

    // MARK: - A pause that sticks pushes the final position

    /// Pauses that start outside `PlayerManager.pause()`: a route that disappears (headphones, Bluetooth, AirPlay, a CarPlay
    /// disconnect), an interruption that ends with the player still paused, stream recovery giving up, and the sleep timer
    /// (and the Watch) running out on a playing episode. Each now runs the pause bookkeeping, so the final position goes to
    /// the server at once, stamped with the instant playback stopped (for an interruption, its start, not its end). It used
    /// to reach the server only through the next paused tick, the background flush or step 5d, all lost if the app
    /// suspended after the pause.
    func test_pausesThatStick_pushTheFinalPosition_stampedWhenPlaybackStopped_table() async throws {
        let rows: [(name: String, pause: @MainActor (NowPlayingObservationTests) -> Void)] = [
            ("the output route disappeared", { t in _ = t.audioManager.testableHandleRouteChange(reason: .oldDeviceUnavailable) }),
            ("an interruption ended with the player still paused", { t in
                t.audioManager.testableHandleInterruption(began: true)
                t.clock.advance(by: 600)
                t.audioManager.testableHandleInterruption(began: false, shouldResume: false)
            }),
            ("stream recovery gave up", { t in
                t.audioManager.testableRecoveryAttempts = AudioManager.testableMaxRecoveryAttempts
                t.audioManager.testableHandlePlaybackError(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))
            }),
            ("the sleep timer ran out (the Watch's pause takes the same route)", { t in
                _ = t.playerManager.pauseIfMeantToPlay(source: "sleep timer")
            }),
        ]
        for row in rows {
            clearAudioPersistenceDefaults()
            try await resetQueueFixture()
            try await buildWorld(start: Self.relaunch)
            audioManager.currentItem = makeItem(position: 1000)
            let client = CASMockSyncClient()
            await connect(client)
            audioManager.seek(to: 1000)   // observed this launch, at the relaunch
            clock.advance(by: 30)
            audioManager.setWantsPlaybackForTest(true)
            audioManager.isPlaying = true
            audioManager.currentPosition = 1030
            let before = await client.pushes.filter { $0.episodeUrl == self.epUrl }
            XCTAssertEqual(before, [], "\(row.name): precondition: nothing was pushed before the pause")

            row.pause(self)

            XCTAssertFalse(audioManager.isPlaying, "\(row.name): the engine paused")
            let push = await waitForPush(client) { $0.episodeUrl == self.epUrl && $0.nowPlaying == true }
            XCTAssertEqual(push?.positionSec, 1030, "\(row.name): the final position")
            XCTAssertEqual(push?.clientUpdatedAt, Self.relaunch.addingTimeInterval(30), "\(row.name): the instant playback stopped")
        }
    }

    /// The sleep timer keeps running after a manual pause, and a Watch pause can arrive for a paused phone. Over an episode
    /// that is not playing, `pauseIfMeantToPlay` does nothing: no stamp, no observation, and no fresh push of the claim the
    /// manual pause already made. Control: green against the stub, so the routing cannot become over-eager. The absence of a
    /// push relies on the main actor running an already-queued push within the yields below.
    func test_pauseIfMeantToPlay_overAPausedEpisode_stampsAndPushesNothing() async throws {
        try await buildWorld(start: Self.relaunch)
        audioManager.currentItem = makeItem(position: 1000)
        let client = CASMockSyncClient()
        await connect(client)
        audioManager.seek(to: 1000)   // observed this launch, at the relaunch; then paused, nothing intends to play
        clock.advance(by: 30)
        let before = audioManager.localPlaybackEvents

        let paused = playerManager.pauseIfMeantToPlay(source: "sleep timer")

        XCTAssertFalse(paused, "nothing was playing, so nothing was paused")
        XCTAssertEqual(audioManager.playbackEventTime, Self.relaunch, "the stamp stays at the last change")
        XCTAssertEqual(audioManager.localPlaybackEvents, before, "no local playback change was recorded")
        for _ in 0..<50 { await Task.yield() }
        let claims = await client.pushes.filter { $0.episodeUrl == self.epUrl && $0.nowPlaying == true }
        XCTAssertEqual(claims, [], "no fresh claim for a pause that paused nothing")
    }

    // MARK: - A restored episode older than 30 minutes claims now-playing only once it plays

    /// The iOS twin of the web's 30-minute cap (the 30 minutes are the web's): a restored episode
    /// whose saved stamp is more than 30 minutes old claims `nowPlaying: true` only once this launch has played it. A scrub or
    /// an adopt marks it observed this launch, but neither is a listen, and each let the flush (and step 5d, and a pause)
    /// claim an episode last played hours ago, over whatever another device has played since. The flags-only row is the
    /// claim `recordPause` made for a Siri or remote pause before the idle-pause gate required an observation, made here through the
    /// ungated overload, so the cap still covers that shape if that gate goes. Stops are never capped (the stop-outbox tables above).
    func test_Scenario_restoredItemOlderThanTheCap_touchedButNeverPlayed_claimsNothing() async throws {
        let rows: [(name: String, door: @MainActor (NowPlayingObservationTests) async -> Void)] = [
            ("a scrub", { t in t.audioManager.seek(to: 3000) }),
            ("an adopt with no event time", { t in t.audioManager.adoptRemotePosition(3309, eventTime: nil) }),
            ("a flags-only claim, as recordPause sent one for a Siri or remote pause before the idle-pause gate", { t in
                await t.playerManager.syncNowPlayingToProServer(nowPlaying: true)?.value
            }),
        ]
        for row in rows {
            clearAudioPersistenceDefaults()
            try await resetQueueFixture()
            try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay)
            try await buildWorld(start: Self.relaunch)
            try await audioManager.restoreQueue()
            let client = CASMockSyncClient()
            await connect(client)
            clock.advance(by: 30)

            await row.door(self)
            await LifecycleSaves.pushPendingState(player: playerManager, podcast: podcastManager)

            let claims = await client.pushes.filter { $0.episodeUrl == self.epUrl && $0.nowPlaying == true }
            XCTAssertEqual(claims, [], "\(row.name): saved 3 h 32 min before the relaunch and never played since")
        }
    }

    /// The cap sits in the one funnel every claim goes through (step 5d, the flush, a pause, a load's claim, a re-push), and
    /// it asks only about claims: a stop for the same restored episode still goes out, because a stop is never aged out.
    func test_pushPlaybackWithCAS_withholdsATrueClaimForARestoredItemOlderThanTheCap_butNeverAStop() async throws {
        try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay)
        try await buildWorld(start: Self.relaunch)
        try await audioManager.restoreQueue()
        let client = CASMockSyncClient()
        await connect(client)
        let current = try XCTUnwrap(audioManager.currentItem, "precondition: the item came back from disk")

        for nowPlaying in [true, false] {
            await playerManager.pushPlaybackWithCAS(item: current, positionSec: 3295, nowPlaying: nowPlaying, completed: false,
                                                    client: client, eventTime: Self.relaunch, attempt: 1)
        }

        let sent = await client.pushes.filter { $0.episodeUrl == self.epUrl }.map(\.nowPlaying)
        XCTAssertEqual(sent, [false], "the claim is withheld, the stop is not")
    }

    /// The cap's edges. The age is the saved stamp's at the moment of the claim (the flush after a scrub, 30 s after the
    /// relaunch), and only a stamp strictly more than 30 minutes old is capped. A saved episode with no saved stamp restores
    /// at `.distantPast`, so it is always capped. Within the cap the touched episode claims as before: stamped at the seek
    /// that observed it, not at the previous launch's play.
    func test_EDGE_restoredClaimCap_boundaryAndMissingStamp() async throws {
        let claimAt = Self.relaunch.addingTimeInterval(30)
        let cap: TimeInterval = 30 * 60   // the web's cap
        let rows: [(name: String, stamp: Date?, claims: Bool)] = [
            ("saved 10 minutes before the relaunch", Self.relaunch.addingTimeInterval(-600), true),
            ("EDGE: saved exactly 30 minutes before the claim", claimAt.addingTimeInterval(-cap), true),
            ("EDGE: saved 30 minutes and one second before the claim", claimAt.addingTimeInterval(-cap - 1), false),
            ("EDGE: no saved stamp", nil, false),
        ]
        for row in rows {
            clearAudioPersistenceDefaults()
            try await resetQueueFixture()
            try seedPreviousLaunch(position: 3295, stamp: row.stamp)
            try await buildWorld(start: Self.relaunch)
            try await audioManager.restoreQueue()
            let client = CASMockSyncClient()
            await connect(client)
            clock.advance(by: 30)
            audioManager.seek(to: 3295)   // the listener touched it, where it already was: an observation, not a listen

            await LifecycleSaves.pushPendingState(player: playerManager, podcast: podcastManager)

            let claims = await client.pushes.filter { $0.episodeUrl == self.epUrl && $0.nowPlaying == true }
            XCTAssertEqual(claims.count, row.claims ? 1 : 0, "\(row.name): \(claims)")
            if row.claims {
                XCTAssertEqual(claims.first?.positionSec, 3295, row.name)
                XCTAssertEqual(claims.first?.clientUpdatedAt, claimAt,
                               "\(row.name): stamped at the seek that observed it, not at the previous launch's play")
            }
        }
    }

    /// The engine reporting the restored episode playing (`handlePlayerRateChange`, which sets `isPlaying` and stamps
    /// nothing) is a listen, so the cap lifts and the pause after it claims the episode as any paused episode does. Control:
    /// green before the cap existed and after; red only if a genuine play stops lifting the cap. (A Play press during the cold start's
    /// load lifts it too: the cold-start row above pins that claim.)
    func test_restoredItemOlderThanTheCap_claimsOnceTheEngineReportsItPlaying() async throws {
        try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay)
        try await buildWorld(start: Self.relaunch)
        try await audioManager.restoreQueue()
        let client = CASMockSyncClient()
        await connect(client)

        audioManager.handlePlayerRateChange(1)
        clock.advance(by: 30)
        audioManager.pause()
        await LifecycleSaves.pushPendingState(player: playerManager, podcast: podcastManager)

        let claims = await client.pushes.filter { $0.episodeUrl == self.epUrl && $0.nowPlaying == true }
        XCTAssertEqual(claims.count, 1, "played this launch, so the restored episode claims now-playing again: \(claims)")
    }

    // MARK: - A stop that is not a finish names no completed, by any route

    /// The stops of an episode, in the order they were sent, once at least `count` have been recorded.
    private func waitForStops(_ client: CASMockSyncClient, count: Int) async -> [CASMockSyncClient.Push] {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let stops = await client.pushes.filter { $0.episodeUrl == self.epUrl && $0.nowPlaying == false }
            if stops.count >= count { return stops }
            await Task.yield()
        }
        XCTFail("timed out waiting for \(count) stop(s)")
        return await client.pushes.filter { $0.episodeUrl == self.epUrl && $0.nowPlaying == false }
    }

    /// "A stop that isn't a finish never carries `completed`": an explicit `false` on the versioned arm
    /// un-completes a newer-stamped completed row, and the stamped-stop fixture's stop has no `completed` key. `wireCompleted` used to
    /// return the unplayed claim (`false`) for every stop that named nothing and claimed no finish, so an ordinary stop of an
    /// unfinished episode, the replay of one that failed offline, and the re-push of one a still-playing row refused all
    /// put `completed:false` on the wire. This drives each through the real funnel from the stop sites that reach it, with
    /// the episode observed, so the stop names its position and the key under test is the only difference from the fixture.
    func test_Scenario_aStopOfAnUnfinishedEpisode_namesNoCompleted_byEveryRoute_table() async throws {
        enum Route { case clearEverything, siriStop, offlineThenReplayed, refusedThenReasserted }
        let rows: [(name: String, route: Route, stops: Int)] = [
            ("Clear Everything", .clearEverything, 1),
            ("Siri's stop", .siriStop, 1),
            ("a stop that failed offline, replayed from the outbox", .offlineThenReplayed, 2),
            ("a stop refused by a row still showing now-playing, re-pushed", .refusedThenReasserted, 2),
        ]
        for row in rows {
            clearAudioPersistenceDefaults()
            try await resetQueueFixture()
            try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay)
            try await buildWorld(start: Self.relaunch)
            try await audioManager.restoreQueue()
            let client = CASMockSyncClient()
            if row.route == .offlineThenReplayed { await client.setFailure(URLError(.notConnectedToInternet)) }
            await connect(client)
            if row.route == .refusedThenReasserted {
                await client.setResponses([
                    ProPlaybackSyncResponse(count: 0, accepted: [], conflicts: [
                        .init(episodeUrl: epUrl, server: .init(positionSec: 2167, completed: false, nowPlaying: true, version: 12))
                    ]),
                    ProPlaybackSyncResponse(count: 1, accepted: [.init(episodeUrl: epUrl, version: 13)], conflicts: []),
                ])
            }
            clock.advance(by: 30)
            audioManager.seek(to: 3295)   // the listener touched it at relaunch + 30, where it already was: an observation
            clock.advance(by: 5)

            switch row.route {
            case .clearEverything: playerManager.clearAllQueue()
            case .siriStop: playerManager.stopPlayback()
            case .offlineThenReplayed, .refusedThenReasserted: playerManager.removeCurrentEpisodeFromQueue()
            }
            var stops = await waitForStops(client, count: 1)
            if row.route == .offlineThenReplayed {
                await waitUntilNoStopInFlight(for: epUrl)
                await client.setFailure(nil)
                await client.setResponse(ProPlaybackSyncResponse(count: 1, accepted: [.init(episodeUrl: epUrl, version: 9)], conflicts: []))
                await playerManager.drainStopOutbox(using: client)
            }
            stops = await waitForStops(client, count: row.stops)

            XCTAssertEqual(stops.count, row.stops, "\(row.name): \(stops)")
            for (index, stop) in stops.enumerated() {
                XCTAssertNil(stop.completed, "\(row.name): stop \(index + 1) names no completed: \(stop)")
                XCTAssertEqual(stop.positionSec, index == 1 && row.route == .refusedThenReasserted ? 2167 : 3295,
                               "\(row.name): stop \(index + 1) is otherwise as before")
                XCTAssertNotNil(stop.clientUpdatedAt, "\(row.name): stop \(index + 1) keeps its stamp")
            }
        }
    }

    // MARK: - The funnel hands the client the shapes of the server's stamped-stop and positionless-claim fixtures

    /// The keys a recorded call puts on the wire, named as the server's fixtures name them: every argument that is not nil, and
    /// the three texts of the row's metadata when it has them. The encoder omits a nil and never writes `null`, which
    /// `PlaybackCASWireTests` pins.
    private static func wireKeys(of push: CASMockSyncClient.Push) -> Set<String> {
        let named: [(String, Bool)] = [
            ("positionSec", push.positionSec != nil), ("durationSec", push.durationSec != nil),
            ("nowPlaying", push.nowPlaying != nil), ("completed", push.completed != nil),
            ("deviceId", push.deviceId != nil), ("clientUpdatedAt", push.clientUpdatedAt != nil),
            ("baseVersion", push.baseVersion != nil), ("episodeGuid", push.episodeGuid != nil),
            ("title", push.metadata?.title != nil), ("podcastTitle", push.metadata?.podcastTitle != nil),
            ("artUrl", push.metadata?.artUrl != nil),
        ]
        return Set(named.filter { $0.1 }.map { $0.0 }).union(["podcastUrl", "episodeUrl"])
    }

    /// A real `PlayerManager` hands `syncPlayback` the arguments of the server's stamped-stop and positionless-claim
    /// request fixtures (`playback-sync-request-stamped-stop.json` and `playback-sync-request-positionless-claim.json`), each in the situation it was written for:
    ///
    /// - The stamped stop: a stop on a restored episode nothing this launch observed (`removeCurrentEpisodeFromQueue`, which reaches
    ///   `recordStop`): `nowPlaying: false` at the instant of the tap, with no position and no `completed`.
    /// - The positionless claim: the cold-start claim on that restored, never-heard position (Play, then the now-playing claim): `nowPlaying: true`
    ///   at the instant of the play, with no position.
    /// - The stamped stop again, for the return of a parked episode that was played but never heard: Play on the restored
    ///   episode makes its positionless claim, and a clip sets the episode aside before any audio. When
    ///   the run ends and the episode goes back on top of Up Next, it is cleared at the instant it was set aside (the session's
    ///   own pause), not at the return, with no position. Played again, it then claims once, as any play does.
    ///
    /// Both carry the baseline the device holds (the fixtures' `baseVersion`). The fixtures' keys must all be there and no key
    /// they lack may be, with these extras allowed: `durationSec` and `deviceId`; the row's title, show
    /// title and artwork (which every row carries and `playback-sync-request.json` names). Neither the claim nor the stop
    /// carries `completed` (a claim against no agreed-finished baseline omits it). The stamp is checked as the
    /// act's instant, not as the fixture's literal.
    ///
    /// This is half of the proof of the wire body. The other half is `PlaybackCASWireTests.test_flagsOnlyStop_matchesTheServersStampedStopFixture`
    /// and `test_positionlessClaim_matchesTheServersPositionlessClaimFixture`, which put the same arguments through the real
    /// `YourPodsProClient` and compare the bytes with the fixtures' `legacySnake`. The server's half is
    /// `TestPlaybackCAS_stampedStop_keepsOutAnEarlierReadingThatArrivesLate` and
    /// `TestPlaybackCAS_positionlessClaim_keepsPositionAndAdvancesEventTime` in the server's tests.
    func test_Scenario_theQ7StopAndTheQ4Claim_recordTheServersFixtureShape_table() async throws {
        enum Act { case q7Stop, q4Claim, parkedReturn }
        let rows: [(name: String, fixture: String, act: Act, extraKeys: Set<String>)] = [
            ("stamped stop: a stop on an episode nothing this launch observed", "playback-sync-request-stamped-stop", .q7Stop, []),
            ("positionless claim: the cold-start claim on a restored position nobody heard", "playback-sync-request-positionless-claim", .q4Claim, []),
            ("stamped stop: the return of an episode played, then set aside for a clip before any audio",
             "playback-sync-request-stamped-stop", .parkedReturn, []),
        ]
        for row in rows {
            clearAudioPersistenceDefaults()
            try await resetQueueFixture()
            let canonical = try XCTUnwrap(try ServerFixtures.object(row.fixture)["canonical"] as? [String: Any], row.name)
            let fixtureVersion = try XCTUnwrap((canonical["baseVersion"] as? NSNumber)?.int64Value, "\(row.name): the fixture's baseVersion")
            let fixtureNowPlaying = try XCTUnwrap(canonical["nowPlaying"] as? Bool, "\(row.name): the fixture's nowPlaying")
            let resolver = GatedURLResolver()
            await resolver.hold(epUrl)
            try seedPreviousLaunch(position: 3295, stamp: Self.lastPlay)
            let loadResolver: (any EpisodeURLResolving)? = row.act == .q7Stop ? nil : resolver
            try await buildWorld(start: Self.relaunch, urlResolver: loadResolver)
            try await audioManager.restoreQueue()
            playerManager.playbackBaselines.recordAgreement(episodeUrl: epUrl, version: fixtureVersion, completed: false)
            let client = CASMockSyncClient()
            await connect(client)
            // An acked stop leaves nothing owed in the outbox the next row's world shares.
            await client.setResponse(ProPlaybackSyncResponse(
                count: 1, accepted: [.init(episodeUrl: epUrl, version: fixtureVersion + 1)], conflicts: []))

            let instant: Date
            let found: CASMockSyncClient.Push?
            switch row.act {
            case .q7Stop:
                clock.advance(by: 12)
                instant = clock.now
                playerManager.removeCurrentEpisodeFromQueue()
                found = await waitForPush(client) { $0.episodeUrl == self.epUrl && $0.nowPlaying == false }
            case .q4Claim:
                clock.advance(by: 30)
                instant = clock.now
                audioManager.play()
                await resolver.waitUntilHolding(epUrl)
                await playerManager.syncNowPlayingToProServer(nowPlaying: true)?.value
                found = await client.pushes.first { $0.episodeUrl == self.epUrl && $0.nowPlaying == true }
            case .parkedReturn:
                // The Play's claim lands first, so the device holds one version less until it is acked.
                playerManager.playbackBaselines.recordAgreement(episodeUrl: epUrl, version: fixtureVersion - 1, completed: false)
                await client.setResponses([
                    ProPlaybackSyncResponse(count: 1, accepted: [.init(episodeUrl: epUrl, version: fixtureVersion)], conflicts: []),
                    ProPlaybackSyncResponse(count: 1, accepted: [.init(episodeUrl: epUrl, version: fixtureVersion + 1)], conflicts: []),
                ])
                clock.advance(by: 30)
                audioManager.play()   // Play on the restored episode: its load is held, so no audio comes out
                await resolver.waitUntilHolding(epUrl)
                await playerManager.syncNowPlayingToProServer(nowPlaying: true)?.value
                let claimed = await client.pushes.filter { $0.episodeUrl == self.epUrl && $0.nowPlaying == true }
                XCTAssertEqual(claimed.map(\.positionSec), [nil], "\(row.name): precondition: the Play's claim went out, positionless")
                clock.advance(by: 12)
                instant = clock.now
                audioManager.beginSegmentSession()   // a clip, before any audio: the session's own pause sets the episode aside
                let parked = try XCTUnwrap(playerManager.parkedEpisode, "\(row.name): precondition: the session set the episode aside")
                XCTAssertEqual(parked.playbackEventTime, instant, "\(row.name): precondition: the stash's instant is the session's pause")
                audioManager.endSegmentSession(restoringParked: false)   // the run is over: the head is an episode
                await resolver.release(epUrl, keepHolding: false)   // the cold start's load, superseded by the session, bows out
                clock.advance(by: 40)   // the run took time; the stop keeps the instant the episode was set aside
                playerManager.returnParkedEpisodeToTop(parked)
                found = await waitForPush(client) { $0.episodeUrl == self.epUrl && $0.nowPlaying == false }
            }
            let push = try XCTUnwrap(found, "\(row.name): the push never went out")

            XCTAssertNil(push.positionSec, "\(row.name): a position nobody heard is not named")
            XCTAssertEqual(push.nowPlaying, fixtureNowPlaying, row.name)
            XCTAssertEqual(push.baseVersion, fixtureVersion, "\(row.name): the baseline the device holds")
            XCTAssertEqual(push.clientUpdatedAt, instant, "\(row.name): the instant of the act")
            if row.act == .q7Stop {
                XCTAssertNil(push.completed, "\(row.name): a stop that is not a finish names no completed")
            } else {
                XCTAssertNotEqual(push.completed, true, "\(row.name): a claim that claims nothing is never a finish")
            }
            let sent = Self.wireKeys(of: push)
            let fixtureKeys = Set(canonical.keys)
            let allowedExtras = Set<String>(["durationSec", "deviceId", "title", "podcastTitle", "artUrl"]).union(row.extraKeys)
            XCTAssertEqual(fixtureKeys.subtracting(sent), [], "\(row.name): keys the fixture has and the call lacks")
            XCTAssertEqual(sent.subtracting(fixtureKeys).subtracting(allowedExtras), [],
                           "\(row.name): keys the call has and the fixture does not (extras allowed: \(allowedExtras.sorted()))")

            if row.act == .q4Claim {
                audioManager.stop()
                await resolver.release(epUrl)
            }
            if row.act == .parkedReturn {
                // Back on top of Up Next and played again: one claim, as any play makes, at the play's instant.
                let returned = try XCTUnwrap(audioManager.queue.first, "\(row.name): the episode is back on top of Up Next")
                XCTAssertEqual(returned.audioUrl, epUrl, row.name)
                let pushedBefore = await client.pushes.count
                await resolver.hold(epUrl)
                clock.advance(by: 20)
                let replay = clock.now
                let load = Task { await self.audioManager.playEpisode(returned, initialPosition: TimeInterval(returned.positionSeconds)) }
                await resolver.waitUntilHolding(epUrl)
                await playerManager.syncNowPlayingToProServer(nowPlaying: true)?.value
                let claims = await client.pushes.dropFirst(pushedBefore).filter { $0.episodeUrl == self.epUrl && $0.nowPlaying == true }
                XCTAssertEqual(claims.map(\.clientUpdatedAt), [replay], "\(row.name): played again, it claims once, at the play")
                XCTAssertEqual(claims.map(\.positionSec), [nil], "\(row.name): with no position until audio is heard")
                audioManager.stop()
                await resolver.release(epUrl)
                _ = await load.value
            }
        }
    }

    // MARK: - An episode only adopted from another device's row claims nothing

    /// A `/playback/current` row as the wire writes it (RFC 3339 with milliseconds), for this file's episode unless told
    /// otherwise.
    private func playbackRow(episodeUrl: String? = nil, guid: String = "guid-five-stocks", position: Double, nowPlaying: Bool,
                             clientUpdatedAt: Date?, updatedAt: Date?, version: Int64? = nil) -> ProPlaybackState {
        let wire = ISO8601DateFormatter()
        wire.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml", episodeUrl: episodeUrl ?? epUrl, episodeGuid: guid,
            positionSec: position, durationSec: 5400, title: nil, podcastTitle: nil, artUrl: nil,
            updatedAt: updatedAt.map { wire.string(from: $0) },
            nowPlaying: nowPlaying, completed: false, hidden: nil,
            clientUpdatedAt: clientUpdatedAt.map { wire.string(from: $0) },
            version: version
        )
    }

    /// Lets the fire-and-forget pushes a route started run, so an absence is read after they had every chance to appear.
    private func letFireAndForgetPushesRun() async {
        for _ in 0..<2_000 { await Task.yield() }
    }

    /// The engine names the episode whose latest state here came only from another device's
    /// row, until the listener acts on it. Both adopt primitives set it: `adoptRemotePosition` (fix B, Case 3's Server Wins and
    /// empty-position arms, the Server Wins catch-up, a CAS adopt, and the Watch's relay) and a load that applies the server's
    /// state (Case 0, Case 2, the login restore). An adopt sets it even after the listener acted earlier this launch,
    /// because the adopt is then the latest thing that happened to the episode; but not while the engine is playing it, when
    /// this device is the live source. Every local playback event releases it (a play, a seek, a load, a stop, a pause that
    /// changes playback), and so does the engine reporting it playing. An idle pause is not one. A segment session's parts
    /// stamp the clock, and the session's end puts the parked episode's marker back with the rest of its clock. The
    /// Watch's relay withholds claims like any adopt, but it is not a server row, so its position still goes out.
    func test_adoptOnlyMarker_holdsUntilTheListenerActs_table() async throws {
        let resolvedAt = Self.relaunch.addingTimeInterval(-512)
        let adopt: @MainActor (NowPlayingObservationTests) -> Void = { t in t.audioManager.adoptRemotePosition(3309, eventTime: resolvedAt) }
        let rows: [(name: String, act: @MainActor (NowPlayingObservationTests) async -> Void, awaits: Bool, serverRow: Bool)] = [
            ("restored, untouched", { _ in }, false, false),
            ("an adopt with its observed instant", { t in adopt(t) }, true, true),
            ("an adopt with no instant", { t in t.audioManager.adoptRemotePosition(3309, eventTime: nil) }, true, true),
            ("the Watch's relay of a listen there", { t in
                t.playerManager.updateProgress(episodeId: "guid-five-stocks", position: 3400,
                                               observedAt: Self.relaunch.addingTimeInterval(20))
            }, true, false),
            ("an adopt, then an idle pause (not an act)", { t in adopt(t); t.audioManager.pause() }, true, true),
            ("an adopt, then a segment session whose part stamps the clock", { t in
                adopt(t)
                t.audioManager.beginSegmentSession()
                t.audioManager.seek(to: 10)
                t.audioManager.endSegmentSession()
            }, true, true),
            ("an adopt, then the listener seeks", { t in adopt(t); t.audioManager.seek(to: 3309) }, false, false),
            ("an adopt, then the engine reports it playing", { t in adopt(t); t.audioManager.handlePlayerRateChange(1) }, false, false),
            ("an adopt, then a stop", { t in adopt(t); t.audioManager.stop() }, false, false),
            ("EDGE: the listener sought earlier this launch, then an adopt", { t in
                t.audioManager.seek(to: 3295)
                adopt(t)
            }, true, true),
            ("EDGE: the engine is playing it when the adopt lands", { t in
                t.audioManager.handlePlayerRateChange(1)
                adopt(t)
            }, false, false),
        ]
        for row in rows {
            clearAudioPersistenceDefaults()
            try await resetQueueFixture()
            try seedPreviousLaunch(position: 3295, stamp: Self.relaunch.addingTimeInterval(-600))
            try await buildWorld(start: Self.relaunch, urlResolver: GatedURLResolver())   // unheld URLs echo back: no real host
            try await audioManager.restoreQueue()
            XCTAssertEqual(audioManager.currentItem?.audioUrl, epUrl, "\(row.name): precondition: the item came back from disk")
            clock.advance(by: 30)

            await row.act(self)

            let item = makeItem(position: 3295)
            XCTAssertEqual(audioManager.claimAwaitsListener(for: item), row.awaits, "\(row.name): claims withheld")
            XCTAssertEqual(audioManager.serverAdoptAwaitsListener(for: item), row.serverRow,
                           "\(row.name): the marker came from a server row (which withholds its progress row)")
        }
    }

    /// An episode whose only observation here is an adopt makes no `nowPlaying: true` claim on
    /// any path that ends in `pushPlaybackWithCAS`: `recordPause`'s heartbeat (an idle pause), the `.background`/Quit flush,
    /// and step 5d. "Fix B carries the row's nowPlaying": fix B takes a newer row's position and stamp for the restored episode,
    /// and a claim at that equal stamp landed verbatim and turned a row the web had stopped back into a now-playing row, which
    /// every paused or empty player then adopted. The Watch's relay withholds claims too. So does an episode the listener
    /// played and paused earlier this launch, then adopted from a row another device stopped (a Server Wins catch-up, a CAS
    /// adopt), claims nothing at that row's stamp until the listener acts again. The control acts after the adopt.
    func test_Scenario_anEpisodeOnlyAdoptedFromTheServer_claimsNothing_onAnyPath_table() async throws {
        let rows: [(name: String, restores: Bool, adopt: @MainActor (NowPlayingObservationTests) async throws -> Void,
                    claimsAt: Date?)] = [
            ("fix B: a newer row for the restored episode, which the web had stopped", true, { t in
                await t.playerManager.reconcileNowPlayingWithServer(preFetchedState: t.playbackRow(
                    position: 3309, nowPlaying: false, clientUpdatedAt: Self.relaunch.addingTimeInterval(10),
                    updatedAt: Self.relaunch.addingTimeInterval(10)))
                XCTAssertEqual(t.audioManager.currentPosition, 3309, accuracy: 0.5, "precondition: fix B took the row")
            }, nil),
            ("an adopt with no instant (a catch-up at timestamp 0, a CAS adopt, an older Watch build)", true, { t in
                t.audioManager.adoptRemotePosition(3309, eventTime: nil)
            }, nil),
            ("the Watch's update_progress", true, { t in
                t.playerManager.updateProgress(episodeId: "guid-five-stocks", position: 3400,
                                               observedAt: Self.relaunch.addingTimeInterval(20))
                XCTAssertEqual(t.audioManager.currentPosition, 3400, "precondition: the Watch's position was adopted")
            }, nil),
            ("Case 0 into an empty player", false, { t in
                // Case 0's 24 h guard reads the row's arrival time against the real clock.
                await t.playerManager.reconcileNowPlayingWithServer(preFetchedState: t.playbackRow(
                    position: 0, nowPlaying: true, clientUpdatedAt: Self.relaunch.addingTimeInterval(10), updatedAt: Date()))
                XCTAssertEqual(t.audioManager.currentItem?.audioUrl, t.epUrl, "precondition: Case 0 loaded the row's episode")
            }, nil),
            ("played and paused here earlier, then adopted from a row another device stopped", true, { t in
                t.audioManager.handlePlayerRateChange(1)   // the engine played it this launch
                t.clock.advance(by: 5)
                t.audioManager.pause()                     // and the listener paused it
                t.audioManager.adoptRemotePosition(3400, eventTime: Self.relaunch.addingTimeInterval(20))
                XCTAssertEqual(t.audioManager.playbackEventTime, Self.relaunch.addingTimeInterval(20),
                               "precondition: the adopt took the other device's stamp")
            }, nil),
            ("control: the listener sought after the adopt", true, { t in
                t.audioManager.adoptRemotePosition(3309, eventTime: Self.relaunch.addingTimeInterval(10))
                t.clock.advance(by: 30)
                t.audioManager.seek(to: 3309)
            }, Self.relaunch.addingTimeInterval(30)),
        ]
        for row in rows {
            clearAudioPersistenceDefaults()
            try await resetQueueFixture()
            // Inside the 30-minute cap, so the cap is not what withholds.
            if row.restores { try seedPreviousLaunch(position: 3295, stamp: Self.relaunch.addingTimeInterval(-600)) }
            try await buildWorld(start: Self.relaunch, urlResolver: GatedURLResolver())   // unheld URLs echo back: no real host
            if row.restores { try await audioManager.restoreQueue() }
            let client = CASMockSyncClient()
            await connect(client)

            try await row.adopt(self)
            // Every claim path: `recordPause`'s heartbeat (an idle pause), the `.background`/Quit flush, then step 5d. The
            // client answers no `/playback/current`, so step 5e changes nothing.
            playerManager.pause()
            await playerManager.syncObservedNowPlayingToProServer()?.value
            await LifecycleSaves.pushPendingState(player: playerManager, podcast: podcastManager)
            await ProSyncOrchestrator(client: client).syncPlaybackChain(playerManager: playerManager, podcastManager: podcastManager)
            await letFireAndForgetPushesRun()

            let claims = await client.pushes.filter { $0.episodeUrl == self.epUrl && $0.nowPlaying == true }
            if let claimsAt = row.claimsAt {
                XCTAssertFalse(claims.isEmpty, "\(row.name): the listener acted, so the episode is claimed")
                XCTAssertTrue(claims.allSatisfy { $0.clientUpdatedAt == claimsAt }, "\(row.name): at the act's stamp: \(claims)")
            } else {
                XCTAssertEqual(claims, [], "\(row.name): an episode only adopted here is not this device's to claim")
            }
        }
    }

    /// A stop of an episode this device only adopted ends no claim, because it made none. It
    /// sends nothing and keeps nothing in the stop outbox, by every stop route: a stop (`recordStop`: Siri, Remove, Clear
    /// Everything, Next with nothing below), the stop during another episode's load that clears the episode being left, the
    /// switch-away clear, the Case 2 handoff's clear of the episode it replaces, and the parked episode's return after a clip
    /// run. Each used to clear the row at the adopted position and stamp, over the device that was playing it. The read is
    /// taken before the stop's own stamp releases the marker. The client is offline, so a stop that is sent stays owed: the
    /// control (the listener sought after the adopt) shows the outbox assertion means something.
    ///
    /// The Watch's relay is not another device's row : the Watch has no sync
    /// client, so its listen is this listener's, through this phone, and the row's `now_playing` is this phone's own claim. The
    /// relay withholds the claim but not the stop, by every route, or the row stays a now-playing row no device is behind
    /// and every empty player adopts it back.
    func test_Scenario_aStopOfAnEpisodeOnlyAdoptedHere_sendsNothing_andKeepsNoStop_byEveryRoute_table() async throws {
        enum Route { case stop, stopDuringALoad, switchAway, case2Handoff, parkedReturn }
        enum Adopt { case serverRow, serverRowThenSeek, watchRelay }
        let rows: [(name: String, route: Route, adopt: Adopt)] = [
            ("a stop (recordStop: Siri, Remove, Clear Everything, Next with nothing below)", .stop, .serverRow),
            ("a stop during another episode's load, which clears the episode being left", .stopDuringALoad, .serverRow),
            ("the switch-away clear", .switchAway, .serverRow),
            ("Case 2's clear of the episode another device's now-playing replaces", .case2Handoff, .serverRow),
            ("the parked episode's return after a clip run", .parkedReturn, .serverRow),
            ("control: the listener sought after the adopt, then stopped", .stop, .serverRowThenSeek),
            ("the Watch's relay, then a stop", .stop, .watchRelay),
            ("the Watch's relay, then a stop during another episode's load", .stopDuringALoad, .watchRelay),
            ("the Watch's relay, then the switch-away clear", .switchAway, .watchRelay),
            ("the Watch's relay, then Case 2's clear", .case2Handoff, .watchRelay),
            ("the Watch's relay, then the parked episode's return", .parkedReturn, .watchRelay),
        ]
        let bUrl = "https://cdn.example.com/b.mp3"
        let b = QueueItem(
            id: "guid-b", title: "B", podcastTitle: "Test Pod", audioUrl: bUrl, artworkUrl: nil,
            durationSeconds: 1800, positionSeconds: 0, podcastUrl: "https://example.com/feed.xml", pubDate: nil
        )
        for row in rows {
            clearAudioPersistenceDefaults()
            try await resetQueueFixture()
            try? FileManager.default.removeItem(at: tempDir)   // a row starts owing nothing: no stop left by the row before
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let resolver = GatedURLResolver()
            try seedPreviousLaunch(position: 3295, stamp: Self.relaunch.addingTimeInterval(-600))
            try await buildWorld(start: Self.relaunch, urlResolver: resolver)
            try await audioManager.restoreQueue()
            let client = CASMockSyncClient()
            await client.setFailure(URLError(.notConnectedToInternet))
            await connect(client)
            clock.advance(by: 10)
            if row.adopt == .watchRelay {
                playerManager.updateProgress(episodeId: "guid-five-stocks", position: 3400, observedAt: clock.now)
                XCTAssertTrue(audioManager.claimAwaitsListener(for: makeItem(position: 3400)),
                              "\(row.name): precondition: the relay withholds the claim")
                XCTAssertFalse(audioManager.serverAdoptAwaitsListener(for: makeItem(position: 3400)),
                               "\(row.name): precondition: and is not a server row")
            } else {
                audioManager.adoptRemotePosition(3309, eventTime: clock.now)   // a CAS adopt, a catch-up, fix B
            }
            if row.adopt == .serverRowThenSeek {
                clock.advance(by: 10)
                audioManager.seek(to: 3309)
            }
            clock.advance(by: 10)
            let owner = playerManager.stopOutboxOwner ?? ""

            switch row.route {
            case .stop:
                playerManager.stopPlayback()
            case .stopDuringALoad:
                await resolver.hold(bUrl)
                let load = Task { await self.audioManager.playEpisode(b) }
                await resolver.waitUntilHolding(bUrl)
                XCTAssertEqual(playerManager.previousItemForSync?.audioUrl, epUrl, "\(row.name): precondition: the switch handed A over")
                playerManager.stopPlayback()
                await resolver.release(bUrl)
                _ = await load.value
                XCTAssertNil(playerManager.previousItemForSync, "\(row.name): consumed by the stop, so no later load clears A")
            case .switchAway:
                await resolver.hold(bUrl)
                let load = Task { await self.audioManager.playEpisode(b) }
                await resolver.waitUntilHolding(bUrl)
                audioManager.onItemChanged?(b)   // what the load raises once it has finished
                await resolver.release(bUrl)
                _ = await load.value
            case .case2Handoff:
                await playerManager.reconcileNowPlayingWithServer(preFetchedState: playbackRow(
                    episodeUrl: bUrl, guid: "guid-b", position: 0, nowPlaying: true, clientUpdatedAt: clock.now, updatedAt: clock.now))
                XCTAssertEqual(audioManager.currentItem?.audioUrl, bUrl, "\(row.name): precondition: Case 2 took the player")
            case .parkedReturn:
                playerManager.beginSegmentSession()
                let parked = try XCTUnwrap(playerManager.parkedEpisode, "\(row.name): precondition: the session parked A")
                playerManager.endSession(restoringParked: false)
                playerManager.returnParkedEpisodeToTop(parked)
            }

            if row.adopt != .serverRow {
                let sent = await waitForPush(client) { $0.episodeUrl == self.epUrl && $0.nowPlaying == false }
                XCTAssertNotNil(sent, "\(row.name): the stop goes out")
                if row.route == .stop || row.route == .stopDuringALoad {   // the outboxed routes (`recordStop`)
                    await waitUntilNoStopInFlight(for: epUrl)
                    XCTAssertNotNil(playerManager.playbackBaselines.pendingStop(for: epUrl, owner: owner),
                                    "\(row.name): offline, so the stop stays owed")
                }
            } else {
                await letFireAndForgetPushesRun()
                let stops = await client.pushes.filter { $0.episodeUrl == self.epUrl && $0.nowPlaying == false }
                XCTAssertEqual(stops, [], "\(row.name): no claim was made here, so there is none to end")
                XCTAssertNil(playerManager.playbackBaselines.pendingStop(for: epUrl, owner: owner),
                             "\(row.name): and no stop is kept to replay later")
            }
        }
    }

    // MARK: - A row the listener declined is not adopted again

    /// The row a dead device left: it died while playing the episode, so the row keeps `nowPlaying: true`. `stamp` is seconds
    /// after the relaunch. The arrival time is fresh, because Case 0's 24 h guard reads it against the real clock.
    private func deadDeviceRow(version: Int64?, stamp: TimeInterval) -> ProPlaybackState {
        playbackRow(position: 0, nowPlaying: true, clientUpdatedAt: Self.relaunch.addingTimeInterval(stamp), updatedAt: Date(),
                    version: version)
    }

    /// The scenario's first half. Case 0 adopts the dead device's row into the empty player, and the listener stops it. Under
    /// the adopt-only rule that stop sends nothing and keeps no stop in the outbox, so nothing the outbox holds names the row. The client is
    /// offline, so a stop that was sent would stay owed and show here.
    private func adoptADeadDeviceRowThenStopIt(version: Int64?, stamp: TimeInterval) async throws -> (client: CASMockSyncClient, row: ProPlaybackState) {
        clearAudioPersistenceDefaults()
        try await resetQueueFixture()
        try? FileManager.default.removeItem(at: tempDir)   // a row starts owing and remembering nothing
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try await buildWorld(start: Self.relaunch, urlResolver: GatedURLResolver())   // unheld URLs echo back: no real host
        let client = CASMockSyncClient()
        await client.setFailure(URLError(.notConnectedToInternet))
        await connect(client)
        let row = deadDeviceRow(version: version, stamp: stamp)
        await playerManager.reconcileNowPlayingWithServer(preFetchedState: row)
        XCTAssertEqual(audioManager.currentItem?.audioUrl, epUrl, "precondition: Case 0 adopted the dead device's row")
        XCTAssertTrue(audioManager.claimAwaitsListener(for: makeItem(position: 0)), "precondition: what Case 0 adopted is adopt-only")
        // The load's own claim (`handleItemChanged`) runs, and is withheld (adopt-only), long before a listener can tap stop. Let it run
        // here too: queued behind the stop, it would read the marker the stop released.
        await letFireAndForgetPushesRun()

        clock.advance(by: 20)
        playerManager.stopPlayback()

        XCTAssertNil(audioManager.currentItem, "precondition: the stop emptied the player")
        let owner = playerManager.stopOutboxOwner ?? ""
        XCTAssertNil(playerManager.playbackBaselines.pendingStop(for: epUrl, owner: owner), "precondition: an adopt-only stop keeps no stop")
        await letFireAndForgetPushesRun()
        let stops = await client.pushes.filter { $0.episodeUrl == self.epUrl && $0.nowPlaying == false }
        XCTAssertEqual(stops, [], "precondition: an adopt-only stop sends nothing")
        return (client, row)
    }

    /// An adopt-only stop sends nothing, so Case 0's only guard against adopting back an episode the
    /// listener stopped, `pendingStopOutranks`, reads an empty outbox. The next warm open, sync or launch found the dead
    /// device's row still `nowPlaying: true` and adopted it again, for up to 24 hours. The stop now remembers the exact row it
    /// declined (its `version`; its stamp when it carries none), and Case 0 skips that row. Every caller of Case 0 (the warm
    /// open, step 5e, the Mac refocus, the launch restore) ends in `adoptServerNowPlayingIntoEmptyPlayer`, which this drives
    /// through the pre-fetched overload. A row that has changed is not the one the listener declined, so it is adopted as
    /// before; that says nothing about why it changed (every write to the row moves its `version`), only that what the
    /// listener declined is no longer what the server holds. The next adopt-only stop remembers the new row. The first two
    /// rows fail before the fix; the rest are controls.
    func test_Scenario_anAdoptOnlyStop_keepsCaseZeroFromAdoptingTheSameRowBack_table() async throws {
        let rows: [(name: String, firstVersion: Int64?, firstStamp: TimeInterval, againVersion: Int64?, againStamp: TimeInterval,
                    adopted: Bool)] = [
            ("the same row", 7, 10, 7, 10, false),
            ("EDGE: the same row, no version on either read: the stamp is the identity", nil, 10, nil, 10, false),
            ("control: the row's version changed", 7, 10, 8, 10, true),
            ("control: the row's version and stamp changed", 7, 10, 8, 40, true),
            ("control: no version on either read, the stamp changed", nil, 10, nil, 40, true),
        ]
        for row in rows {
            _ = try await adoptADeadDeviceRowThenStopIt(version: row.firstVersion, stamp: row.firstStamp)

            await playerManager.reconcileNowPlayingWithServer(
                preFetchedState: deadDeviceRow(version: row.againVersion, stamp: row.againStamp))

            XCTAssertEqual(audioManager.currentItem?.audioUrl, row.adopted ? epUrl : nil, row.name)
        }
    }

    /// Cold launch reaches Case 0 too (`restoreNowPlayingFromProServer`), so remembering the row in memory alone would loop
    /// again after a relaunch. The managers and the store are rebuilt from the same files; the row is still skipped, and a
    /// changed row is still adopted.
    func test_Scenario_aRowTheListenerDeclined_isStillSkippedAfterARelaunch() async throws {
        let (_, row) = try await adoptADeadDeviceRowThenStopIt(version: 7, stamp: 10)
        let owner = playerManager.stopOutboxOwner ?? ""
        XCTAssertTrue(playerManager.playbackBaselines.isDismissed(row, owner: owner), "precondition: the stop remembered the row it declined")

        _ = try await audioManager.flushQueuePersistence()
        try await buildWorld(start: Self.relaunch.addingTimeInterval(3_600), urlResolver: GatedURLResolver())   // the relaunch: same files
        await connect(CASMockSyncClient())
        XCTAssertNil(audioManager.currentItem, "precondition: the stopped player comes back empty")
        await playerManager.reconcileNowPlayingWithServer(preFetchedState: row)
        XCTAssertNil(audioManager.currentItem, "the row the listener declined stays declined after the relaunch")

        await playerManager.reconcileNowPlayingWithServer(preFetchedState: deadDeviceRow(version: 8, stamp: 10))
        XCTAssertEqual(audioManager.currentItem?.audioUrl, epUrl, "control: a changed row is adopted after the relaunch too")
    }

    /// Control: playing the episode here is the listener acting on it, and the claim it makes (every claim ends in
    /// `pushPlaybackWithCAS`) ends what the stop remembered. The claim is released before the request, so the offline client
    /// is fine. The precondition fails before the fix: nothing was remembered.
    func test_aListenerPlayOfTheEpisode_releasesWhatTheStopRemembered() async throws {
        let (client, row) = try await adoptADeadDeviceRowThenStopIt(version: 7, stamp: 10)
        let owner = playerManager.stopOutboxOwner ?? ""
        XCTAssertTrue(playerManager.playbackBaselines.isDismissed(row, owner: owner), "precondition: the stop remembered the row it declined")

        clock.advance(by: 30)
        await audioManager.playEpisode(makeItem(position: 0))   // the listener plays it here
        await playerManager.syncNowPlayingToProServer()?.value
        _ = await waitForPush(client) { $0.episodeUrl == self.epUrl && $0.nowPlaying == true }

        XCTAssertFalse(playerManager.playbackBaselines.isDismissed(row, owner: owner), "a claim from this device ends it")
    }

    // MARK: - The tick's Now Playing writes (audit 02.7)

    func test_playerTick_doesNotRewriteNowPlaying_whileItAdvancesAtThePublishedRate() {
        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        let manager = AudioManager(now: { clock })
        let item = QueueItem(id: "np", title: "NP", podcastTitle: "Pod", audioUrl: "https://example.com/np.mp3",
                             artworkUrl: nil, durationSeconds: 3600, positionSeconds: 0,
                             podcastUrl: "https://example.com/feed", pubDate: nil)
        manager.currentItem = item
        manager.isPlaying = true
        manager.testableUpdateNowPlayingInfo(for: item)
        manager.testableUpdateNowPlayingPlaybackState()   // publishes elapsed + rate
        XCTAssertNotNil(MPNowPlayingInfoCenter.default().nowPlayingInfo, "precondition: Now Playing is seeded")
        let before = manager.testableNowPlayingInfoWriteCount
        for step in 1...10 {
            clock = clock.addingTimeInterval(0.5)
            manager.testablePlayerTick(Double(step) * 0.5)
        }
        XCTAssertLessThanOrEqual(manager.testableNowPlayingInfoWriteCount - before, 1,
                                 "the system extrapolates elapsed time; ten ticks at rate need no rewrite")
        let beforeJump = manager.testableNowPlayingInfoWriteCount
        manager.testablePlayerTick(300)   // a jump the system cannot extrapolate
        XCTAssertEqual(manager.testableNowPlayingInfoWriteCount - beforeJump, 1, "drift beyond a second is republished")
        manager.stop()
    }

    /// Ticks no longer refresh the dictionary's elapsed time, so a writer that merges into the live dictionary must
    /// not republish the stale one: the system restarts its clock from every write, and the scrubber would snap back.
    func test_artworkApplied_betweenProgressWrites_publishesTheCurrentPosition() throws {
        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        let manager = AudioManager(now: { clock })
        let item = QueueItem(id: "art", title: "Art", podcastTitle: "Pod", audioUrl: "https://example.com/art.mp3",
                             artworkUrl: nil, durationSeconds: 3600, positionSeconds: 0,
                             podcastUrl: "https://example.com/feed", pubDate: nil)
        manager.currentItem = item
        manager.isPlaying = true
        manager.testableUpdateNowPlayingInfo(for: item)
        manager.testableUpdateNowPlayingPlaybackState()
        for step in 1...60 {   // thirty seconds at rate: no drift
            clock = clock.addingTimeInterval(0.5)
            manager.testablePlayerTick(Double(step) * 0.5)
        }
        let stale = try XCTUnwrap(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? NSNumber)
        XCTAssertLessThan(stale.doubleValue, 29, "precondition: the ticks did not republish the elapsed time")

        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }
        manager.testableApplyNowPlayingArtwork(image, forItemId: item.id, token: manager.testableNowPlayingLoadToken, kind: .chapter)

        let info = try XCTUnwrap(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        XCTAssertNotNil(info[MPMediaItemPropertyArtwork], "precondition: the artwork was published")
        let elapsed = try XCTUnwrap(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? NSNumber)
        XCTAssertEqual(elapsed.doubleValue, 30, accuracy: 0.001, "an artwork write carries the position now, not the last one published")
        let rate = try XCTUnwrap(info[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber)
        XCTAssertEqual(rate.doubleValue, 1, accuracy: 0.001)
        manager.stop()
    }
}

/// A clock that moves only when a test advances it. Read and advanced on the main actor only.
private final class StepClock {
    private(set) var now: Date
    init(_ start: Date) { now = start }
    func advance(by seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}
