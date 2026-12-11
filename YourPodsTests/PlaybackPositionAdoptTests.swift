/// Apply-side playback-position tests — the sync contract.
///
/// Server bug report 2026-07-29: web pushed 2167.4s, the server
/// stored it and served it to iOS four times, and iOS kept displaying 828s and
/// re-pushing 828 seven times in 70 seconds. The reconcile *decision* was already
/// correct — `performReconciliation` Case 3 logged "adopting server position" —
/// but the adopt wrote only `currentItem.positionSeconds` and issued an
/// `AVPlayer.seek`. With no `AVPlayerItem` loaded (an episode restored into the
/// mini player but never played this launch — exactly the reported state) that
/// seek is a no-op and the periodic time observer never fires, so
/// `AudioManager.currentPosition` — which both the UI and the outbound push read —
/// kept the stale local value forever.
///
/// The sync contract (apply side) now makes this normative: a pulled row whose
/// event time is newer than the client's own last local change MUST be adopted,
/// **including backward**, and MUST NOT be re-pushed afterwards.
import SwiftData
import XCTest
@testable import YourPods

@MainActor
final class PlaybackPositionAdoptTests: XCTestCase {

    // Numbers are the ones from the field report so the regression stays recognisable.
    private static let localPositionSec = 828.0      // 13:48 — what iOS displayed
    private static let serverPositionSec = 2167.4    // 36:07 — what web pushed
    private static let durationSec = 4115.0

    private static let episodeUrl = "https://example.com/ep-1.mp3"
    private static let podcastUrl = "https://example.com/feed.xml"

    /// The device's frozen last-local-change time (paused → this is what it reports).
    private static let localEventTime = Date(timeIntervalSince1970: 1_785_373_200)  // 01:00:00
    /// Web's write, ~27 minutes later — strictly newer, so iOS must adopt.
    private static let newerServerTime = Date(timeIntervalSince1970: 1_785_374_808) // 01:26:48
    /// A server row older than the local change — iOS must NOT adopt.
    private static let olderServerTime = Date(timeIntervalSince1970: 1_785_372_000) // 00:40:00

    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcastManager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var tempDir: URL!
    private let testProfileId = "test-profile-adopt"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext

        // Injected clock: `init` stamps playbackEventTime from it, so the device's
        // frozen event time is deterministic rather than "whenever setUp ran".
        audioManager = AudioManager(now: { Self.localEventTime })
        playerManager = PlayerManager(audioManager: audioManager)
        podcastManager = PodcastManager(modelContext: context)
        settingsManager = SettingsManager()

        playerManager.podcastManager = podcastManager
        playerManager.settingsManager = settingsManager
        podcastManager.settingsManager = settingsManager
        settingsManager.syncConflictStrategy = .serverWins

        // The baseline tests read/write `playbackBaselines`. The default is scoped to a real
        // Application Support file keyed by `activeProfileId`, which would persist across
        // runs of this class and pollute the "precondition: no baseline yet" assertions
        // below. A fresh UUID temp file per test avoids that — same pattern as
        // `PlaybackCASWiringTests`.
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("position-adopt-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: tempDir.appendingPathComponent("baselines.json"))

        let proProfile = ServerProfile(
            id: testProfileId,
            name: "Pro Test",
            baseUrl: "https://api.yourpods.app",
            username: "test",
            deviceId: "test-device",
            profileType: .yourpodsPro,
            proProfileName: "testpro"
        )
        let profiles = try! JSONEncoder().encode([proProfile])
        UserDefaults.standard.set(profiles, forKey: "serverProfiles")
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
    }

    override func tearDown() async throws {
        clearTestDefaults()
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        settingsManager = nil
        playerManager = nil
        audioManager = nil
        podcastManager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        // `syncConflictStrategy` belongs here because setUp writes `.serverWins` into the
        // *standard* suite. Omitting it left every later test in the same process running
        // under serverWins instead of the default `.ask` — which shows up as
        // `StrategyBypassTests.test_defaultConflictStrategy_isAsk` failing whenever the
        // two classes share a worker clone, but silently changes conflict behaviour for
        // every conflict-related test that follows, which is the worse half.
        for key in ["activeProfileId", "serverProfiles", "episodeActionMap",
                    "savedQueue", "savedCurrentItem", "savedCurrentPosition",
                    "savedPlaybackEventTime", "syncConflictStrategy"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Helpers

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private func serverState(
        positionSec: Double = serverPositionSec,
        updatedAt: Date? = newerServerTime,
        clientUpdatedAt: Date? = nil,
        version: Int64? = nil,
        nowPlaying: Bool? = true
    ) -> ProPlaybackState {
        ProPlaybackState(
            podcastUrl: Self.podcastUrl,
            episodeUrl: Self.episodeUrl,
            episodeGuid: "ep-1",
            positionSec: positionSec,
            durationSec: Self.durationSec,
            title: "Episode 1",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: updatedAt.map { Self.iso.string(from: $0) },
            nowPlaying: nowPlaying,
            completed: false,
            hidden: nil,
            clientUpdatedAt: clientUpdatedAt.map { Self.iso.string(from: $0) },
            version: version
        )
    }

    /// Loads the episode the way a relaunch does: `currentItem` present, position
    /// restored, and **no `AVPlayerItem` loaded** — the state the report describes.
    private func loadRestoredButUnplayedEpisode() {
        audioManager.currentItem = QueueItem(
            id: "ep-1",
            title: "Episode 1",
            podcastTitle: "Podcast",
            audioUrl: Self.episodeUrl,
            artworkUrl: nil,
            durationSeconds: Int(Self.durationSec),
            positionSeconds: Int(Self.localPositionSec),
            podcastUrl: Self.podcastUrl,
            pubDate: nil
        )
        audioManager.currentPosition = Self.localPositionSec
        audioManager.isPlaying = false
    }

    // MARK: - The adopt must reach `currentPosition`

    /// THE REGRESSION. Server holds 2167.4 with a newer event time; iOS is paused at
    /// 828 with no player item loaded. `currentPosition` is what the UI renders and
    /// what the outbound push reads, so an adopt that never reaches it is invisible.
    func test_reconcile_adoptsServerPosition_intoCurrentPosition_whenNoPlayerItemIsLoaded() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(serverState())
        playerManager.setSyncClient(spy, deviceId: "test-device")
        loadRestoredButUnplayedEpisode()

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentPosition, Self.serverPositionSec, accuracy: 1.0,
                       "AVPlayer.seek is a no-op with no loaded item, so the adopt must write currentPosition explicitly — it is what the UI and the outbound push read")
        XCTAssertEqual(audioManager.currentItem?.positionSeconds, Int(Self.serverPositionSec),
                       "The queue item's frozen position must be adopted too, so persistence and cold-start play() use the server value")
    }

    // MARK: - The superseded local position must never be re-pushed

    /// iOS re-asserted 828 five more times *after* receiving 2167.4. The sync contract: a client
    /// "MUST NOT re-push its superseded local position afterwards" — and because a
    /// re-push carries a fresh event time, doing so silently destroys the newer state.
    ///
    /// Nor does the adopt license a claim of its own. The adopt carries the row's nowPlaying: the
    /// device then holds the row's position, stamp and version, and holds its flag too, by sending nothing that changes it. A
    /// claim at the row's own stamp (ms-exact, so the server lands it verbatim) turned a row the web had stopped back into a
    /// now-playing one. Neither the observed-gated flush nor a direct claim goes out until the listener acts; the listener's
    /// first claim then carries the adopted position, never the superseded 828. That seek stamps the fixed clock
    /// (`localEventTime`, older than the adopted row), so this pins the position, not the order of the stamps.
    func test_reconcile_adoptCarriesTheRowsNowPlaying_claimsNothing_andTheListenersFirstClaimCarriesTheAdoptedPosition() async throws {
        let rows: [(name: String, strategy: SyncStrategy, clientUpdatedAt: Date?, nowPlaying: Bool)] = [
            ("fix B, the web stopped it (a fallback row)", .ask, Self.newerServerTime, false),
            ("fix B, the web still holds it", .ask, Self.newerServerTime, true),
            ("Server Wins, a legacy row with no clientUpdatedAt", .serverWins, nil, true),
        ]
        for row in rows {
            let spy = await restoredPlayer(answering: serverState(updatedAt: Self.newerServerTime, clientUpdatedAt: row.clientUpdatedAt,
                                                                   version: 7, nowPlaying: row.nowPlaying))
            settingsManager.syncConflictStrategy = row.strategy

            await playerManager.reconcileNowPlayingWithServer()

            XCTAssertEqual(audioManager.currentPosition, Self.serverPositionSec, accuracy: 1.0, "[\(row.name)] precondition: adopted")
            XCTAssertEqual(audioManager.playbackEventTime, Self.newerServerTime, "[\(row.name)] precondition: at the row's stamp")
            let item = try XCTUnwrap(audioManager.currentItem, "[\(row.name)] precondition")
            await playerManager.syncObservedNowPlayingToProServer()?.value
            await playerManager.pushPlaybackWithCAS(item: item, positionSec: audioManager.currentPosition, nowPlaying: true,
                                                    completed: false, client: spy, eventTime: audioManager.playbackEventTimeForSync,
                                                    attempt: 1)
            let withheld = await spy.playbackSyncCalls.filter { $0.episodeUrl == Self.episodeUrl && $0.nowPlaying == true }
            XCTAssertTrue(withheld.isEmpty, "[\(row.name)] an adopt is not this device's claim to make: \(withheld)")

            audioManager.seek(to: Self.serverPositionSec)   // the listener acts, where the adopt left it
            await playerManager.syncObservedNowPlayingToProServer()?.value

            let claims = await spy.playbackSyncCalls.filter { $0.episodeUrl == Self.episodeUrl && $0.nowPlaying == true }
            XCTAssertEqual(claims.count, 1, "[\(row.name)] the listener's act licenses the claim: \(claims)")
            XCTAssertEqual(claims.first?.positionSec ?? -1, Self.serverPositionSec, accuracy: 1.0,
                           "[\(row.name)] it carries the adopted position, not the superseded local one")
        }
    }

    /// Adopting must not make this device look like the live source. A fresh
    /// event time on a position we did not originate outranks the device that did.
    func test_reconcile_doesNotStampFreshLocalEventTime_whenAdoptingRemotePosition() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(serverState())
        playerManager.setSyncClient(spy, deviceId: "test-device")
        loadRestoredButUnplayedEpisode()

        await playerManager.reconcileNowPlayingWithServer()

        // Equality, not `<=`: with an injected fixed clock a fresh local stamp and no
        // stamp at all look identical, so only "carries the server's time" is a real
        // assertion. Today `seek(to:)` stamps the local clock, so this is red.
        XCTAssertEqual(audioManager.playbackEventTime, Self.newerServerTime,
                       "A remote adopt is not a local playback event — it must carry the server's event time, never a fresh local stamp")
    }

    // MARK: - Backward adoption is required, not corruption

    /// A web pause moves iOS's position backward. The sync contract:
    /// "A backward move under a newer event time is not corruption."
    func test_reconcile_adoptsBackwardPosition_whenServerEventTimeIsNewer() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(serverState(positionSec: 100))
        playerManager.setSyncClient(spy, deviceId: "test-device")
        loadRestoredButUnplayedEpisode()

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentPosition, 100, accuracy: 1.0,
                       "A newer server event time must move the playhead backward as readily as forward")
    }

    // MARK: - Freshness gate

    /// The gate that keeps the now-working adopt from clobbering a fresh local seek:
    /// `syncPlaybackChain` pre-fetches server state *before* pushing local, then
    /// reconciles against that pre-push snapshot. Without this guard a user who seeks
    /// and immediately syncs pushes their new position, has it accepted, and then has
    /// it overwritten by the stale pre-fetch.
    func test_reconcile_doesNotAdopt_whenLocalEventTimeIsNewerThanServerUpdatedAt() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(serverState(updatedAt: Self.olderServerTime))
        playerManager.setSyncClient(spy, deviceId: "test-device")
        loadRestoredButUnplayedEpisode()

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentPosition, Self.localPositionSec, accuracy: 1.0,
                       "A server row older than this device's last local change must not overwrite it — our own push is the newer truth")
    }

    /// EDGE: the skew allowance must not swallow a *recent* local change. A backward
    /// seek is the dangerous case and it does not self-heal: our push lands verbatim
    /// (fresh event time + nowPlaying), but if we then adopt the pre-push snapshot we
    /// re-push the older position carrying the server's *older* event time, so the merge
    /// falls to `GREATEST` and the higher — wrong — position wins permanently.
    func test_reconcile_doesNotAdopt_whenLocalChangeIsOnlySecondsNewerThanServerRow() async {
        let spy = ReconcileSpy()
        // Row written 30s before this device's last local change — our own echo from a
        // previous cycle, not another device reporting something newer.
        await spy.setCurrentPlaybackResponse(
            serverState(positionSec: 2000, updatedAt: Self.localEventTime.addingTimeInterval(-30))
        )
        playerManager.setSyncClient(spy, deviceId: "test-device")
        loadRestoredButUnplayedEpisode()

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentPosition, Self.localPositionSec, accuracy: 1.0,
                       "A row older than this device's own last change must not be adopted — the clock-skew allowance must stay far below a plausible local-edit interval")
    }

    /// EDGE: no `updatedAt` on the row → fail open and adopt. Declining is not a safe
    /// default: it strands two devices at different playheads with no path to
    /// converge, which is the bug being fixed here.
    func test_reconcile_adopts_whenServerUpdatedAtIsMissing() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(serverState(updatedAt: nil))
        playerManager.setSyncClient(spy, deviceId: "test-device")
        loadRestoredButUnplayedEpisode()

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentPosition, Self.serverPositionSec, accuracy: 1.0,
                       "An unparseable/absent event time must fail open to adopting — declining strands the devices")
    }

    // MARK: - The freshness gate and the adopted stamp must read clientUpdatedAt

    /// `ProPlaybackState.clientUpdatedAt` decodes to a `Date` the same way `updatedAt`
    /// does, and stays nil when the server (or a gPodder-bridge row) never set one.
    func test_ProPlaybackState_clientUpdatedAtDate_parsesTheEventTime() {
        let event = Date(timeIntervalSince1970: 1_785_374_808)
        let state = serverState(updatedAt: Self.olderServerTime, clientUpdatedAt: event)
        XCTAssertEqual(state.clientUpdatedAtDate, event)
    }

    func test_ProPlaybackState_clientUpdatedAtDate_isNil_whenAbsent() {
        let state = serverState(clientUpdatedAt: nil)
        XCTAssertNil(state.clientUpdatedAtDate,
                     "a legacy/gPodder-bridge row that never set clientUpdatedAt must decode to nil, not crash or silently borrow updatedAt")
    }

    /// The arrival time (`updatedAt`) is OLDER than this device's last local change — by
    /// itself that fails the freshness gate (see
    /// `test_reconcile_doesNotAdopt_whenLocalEventTimeIsNewerThanServerUpdatedAt`). But the
    /// row's real event time (`clientUpdatedAt`) is NEWER: the state genuinely changed
    /// after this device's last change and merely arrived late (retry, offline queue). The
    /// gate must adopt.
    func test_reconcile_freshnessGate_usesClientUpdatedAt_notArrivalUpdatedAt() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(serverState(
            updatedAt: Self.olderServerTime,
            clientUpdatedAt: Self.newerServerTime
        ))
        playerManager.setSyncClient(spy, deviceId: "test-device")
        loadRestoredButUnplayedEpisode()

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentPosition, Self.serverPositionSec, accuracy: 1.0,
                       "The freshness gate must read clientUpdatedAt (the real event time), not updatedAt (mere arrival) — gating on arrival wrongly declines a genuinely newer event that just arrived late")
    }

    /// The mirror image, and the sharper case: arrival is FRESH (an
    /// unrelated write — e.g. web's `visibilitychange` re-push of the identical position —
    /// just bumped `updated_at`) but the row's real event time PREDATES this device's own
    /// last local change. Gating on arrival would wrongly adopt and destroy a legitimate
    /// local rewind; gating on the event time correctly declines.
    func test_reconcile_freshnessGate_declinesWhenClientUpdatedAtIsStale_evenIfArrivalIsFresh() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(serverState(
            updatedAt: Self.newerServerTime,
            clientUpdatedAt: Self.olderServerTime
        ))
        playerManager.setSyncClient(spy, deviceId: "test-device")
        loadRestoredButUnplayedEpisode()

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentPosition, Self.localPositionSec, accuracy: 1.0,
                       "A row whose real event time predates this device's last local change must not be adopted just because an unrelated write bumped its arrival time")
    }

    /// Once an adopt DOES happen, the stamp it carries into `playbackEventTime` (and the
    /// next outbound push) must be the event time, not arrival: an adopting client
    /// must not claim a fresher time than what actually happened.
    func test_reconcile_adoptedEventTime_isClientUpdatedAt_notArrivalUpdatedAt() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(serverState(
            // Arrival is later still — a further unrelated bump after the real event.
            updatedAt: Self.newerServerTime.addingTimeInterval(500),
            clientUpdatedAt: Self.newerServerTime
        ))
        playerManager.setSyncClient(spy, deviceId: "test-device")
        loadRestoredButUnplayedEpisode()

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.playbackEventTime, Self.newerServerTime,
                       "An adopted position must stamp the row's real event time (clientUpdatedAt), never the server's mere arrival time (updatedAt)")
    }

    // MARK: - Adopting a READ must establish a CAS baseline

    /// Case 3 (`.serverWins`): taking the server's position wholesale IS an agreement.
    /// Without recording it, `baseVersionForPush` keeps sending the `0` sentinel on this
    /// episode's next CAS push and the server refuses it as a conflict forever.
    func test_reconcile_case3Adopt_recordsCASBaseline() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(serverState(version: 42))
        playerManager.setSyncClient(spy, deviceId: "test-device")
        loadRestoredButUnplayedEpisode()

        XCTAssertNil(playerManager.playbackBaselines.baseline(for: Self.episodeUrl),
                    "precondition: no baseline yet")

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentPosition, Self.serverPositionSec, accuracy: 1.0,
                       "precondition: the adopt actually happened")
        XCTAssertEqual(
            playerManager.playbackBaselines.baseline(for: Self.episodeUrl)?.syncedVersion, 42,
            "adopting the server's state wholesale IS an agreement — the next CAS push must carry this version, not the 0 sentinel"
        )
    }

    /// Case 2: switching to the server's (different) episode while paused locally.
    func test_reconcile_case2Switch_recordsCASBaseline() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(serverState(version: 7))
        playerManager.setSyncClient(spy, deviceId: "test-device")
        audioManager.currentItem = QueueItem(
            id: "local-other", title: "Local Other", podcastTitle: "Podcast",
            audioUrl: "https://example.com/local-other.mp3", artworkUrl: nil,
            durationSeconds: 1800, positionSeconds: 120,
            podcastUrl: Self.podcastUrl, pubDate: nil
        )
        audioManager.isPlaying = false

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentItem?.audioUrl, Self.episodeUrl,
                       "precondition: the switch actually happened")
        XCTAssertEqual(
            playerManager.playbackBaselines.baseline(for: Self.episodeUrl)?.syncedVersion, 7,
            "switching to the server's episode wholesale IS an agreement"
        )
    }

    /// Case 0: adopting the server's now-playing episode into an empty player.
    func test_reconcile_case0EmptyPlayerAdopt_recordsCASBaseline() async {
        // Case 0 is the one path here that goes through a real `playEpisode`. Online, that
        // resolves the URL for real, and the async 404 against example.com clears
        // `currentItem` out from under the assertions — the adopt happens and is then
        // undone, so the test reads as "the adopt never occurred". Offline, `playEpisode`
        // skips URL resolution entirely. Same pattern as `AdoptEmptyPlayerAudioSessionTests`.
        audioManager.networkMonitor = MockNetworkMonitor(isConnected: false)
        let spy = ReconcileSpy()
        // `updatedAt` must be fresh against the REAL wall clock, not the class's frozen
        // `localEventTime`: `adoptServerNowPlayingIntoEmptyPlayer` has a 24-hour staleness
        // guard computed as `Date().timeIntervalSince(updatedAt)`, and that `Date()` is not
        // the injected clock. A fixed epoch fixture therefore ages out of the guard as real
        // time passes — this test would have been green when written and silently rots.
        await spy.setCurrentPlaybackResponse(serverState(updatedAt: Date(), version: 9))
        playerManager.setSyncClient(spy, deviceId: "test-device")
        // `setSyncClient` spawns its own restore task, which also adopts into an empty
        // player — the exact scenario this test drives. Left racing, it and the explicit
        // call below can both try to adopt at once. Cancel and drain it first (same pattern
        // `AdoptEmptyPlayerAudioSessionTests` uses) so the adopt under test is the only one.
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value
        XCTAssertNil(audioManager.currentItem, "precondition: player is empty")

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentItem?.audioUrl, Self.episodeUrl,
                       "precondition: the empty-player adopt actually happened")
        XCTAssertEqual(
            playerManager.playbackBaselines.baseline(for: Self.episodeUrl)?.syncedVersion, 9,
            "adopting the server's now-playing episode into an empty player IS an agreement"
        )
    }

    // MARK: - A restored item this launch never touched makes no claim

    /// A field report on 26.10.0: the web moved the episode to 3138 s at 03:43:49Z,
    /// and the iPhone, paused on the same episode at 561 s since 00:11:15Z, kept 561 through a
    /// force sync. Under `.ask` with both positions non-zero Case 3 adopted nothing and asked
    /// nothing, and the restored item pushed nothing, so no conflict could reach the sheet.
    /// A restored, untouched item is not an observation, so the newer row wins under every strategy.
    func test_reconcile_adoptsNewerServerRow_underEveryStrategy_whenThisLaunchNeverObservedTheItem() async {
        for strategy in [SyncStrategy.ask, .deviceWins, .serverWins] {
            let position = await reconcileRestoredEpisode(strategy: strategy, observeFirst: false)
            XCTAssertEqual(position, Self.serverPositionSec, accuracy: 1.0,
                           "\(strategy): a restored item this launch never touched must take the strictly newer server row")
        }
    }

    /// The rule above is about an unobserved item only. Once this launch has touched the episode,
    /// `.ask` and `.deviceWins` keep deciding as before; `.serverWins` is the control.
    func test_reconcile_keepsStrategyDecision_whenThisLaunchObservedTheItem() async {
        let cases: [(SyncStrategy, Double)] = [
            (.ask, Self.localPositionSec),
            (.deviceWins, Self.localPositionSec),
            (.serverWins, Self.serverPositionSec),
        ]
        for (strategy, expected) in cases {
            let position = await reconcileRestoredEpisode(strategy: strategy, observeFirst: true)
            XCTAssertEqual(position, expected, accuracy: 1.0,
                           "\(strategy): an episode this launch observed is decided by the strategy")
        }
    }

    /// EDGE: an unobserved item still keeps its position when the server row is not strictly
    /// newer than the restored stamp. Equal is not newer.
    func test_EDGE_reconcile_unobservedItem_doesNotAdopt_whenServerRowIsNotNewer() async {
        let position = await reconcileRestoredEpisode(strategy: .ask, observeFirst: false,
                                                      serverEventTime: Self.localEventTime)
        XCTAssertEqual(position, Self.localPositionSec, accuracy: 1.0,
                       "a row stamped at the same instant as the restored item's last change is not newer")
    }

    /// EDGE: a row with no `clientUpdatedAt` carries no position time. The server bumps
    /// `updatedAt` on hide and favorite writes without touching the position, so an
    /// arrival-time fallback would jump a restored item to an old (or 0) position.
    /// Such a row is left to the strategy.
    func test_EDGE_reconcile_unobservedItem_doesNotAdopt_whenOnlyUpdatedAtIsNewer() async {
        for strategy in [SyncStrategy.ask, .deviceWins] {
            let position = await reconcileRestoredEpisode(strategy: strategy, observeFirst: false,
                                                          rowHasClientUpdatedAt: false)
            XCTAssertEqual(position, Self.localPositionSec, accuracy: 1.0,
                           "\(strategy): a newer updatedAt alone is not a newer position")
        }
    }

    // MARK: - An episode this launch touched asks under `.ask`

    /// The open-app half of the 2026-10-28 report: the phone played the episode this launch and
    /// paused, then the web moved it on. Under `.ask` with both positions non-zero Case 3 adopted
    /// nothing and asked nothing; a stopped web that left `now_playing` set also keeps the push
    /// silent (ladder (c)), so no conflict reached the sheet from either side. It asks now.
    func test_reconcile_asksUnderAsk_whenThisLaunchObservedTheItemAndTheRowDiffers() async {
        let position = await reconcileRestoredEpisode(strategy: .ask, observeFirst: true)

        XCTAssertEqual(position, Self.localPositionSec, accuracy: 1.0, "asking moves nothing")
        XCTAssertEqual(playerManager.pendingConflicts.count, 1, "the disagreement must reach the sheet")
        let conflict = playerManager.pendingConflicts.first
        XCTAssertEqual(conflict?.episodeGuid, "ep-1")
        XCTAssertEqual(conflict?.localPosition, Int(Self.localPositionSec))
        XCTAssertEqual(conflict?.serverPosition, Int(Self.serverPositionSec))
        XCTAssertEqual(conflict?.isServerOriginated, false, "a conflict this device found has no server row")
    }

    /// Only `.ask` asks. An unobserved item under `.ask` takes the newer row instead (above).
    func test_reconcile_doesNotAsk_unlessTheStrategyIsAskAndTheItemWasObserved() async {
        let cases: [(SyncStrategy, Bool)] = [(.deviceWins, true), (.serverWins, true), (.ask, false)]
        for (strategy, observeFirst) in cases {
            _ = await reconcileRestoredEpisode(strategy: strategy, observeFirst: observeFirst)
            XCTAssertTrue(playerManager.pendingConflicts.isEmpty,
                          "\(strategy), observed \(observeFirst): no sheet")
        }
    }

    /// Scenario: the sheet asks once. Keeping this device's position seeks in place, which stamps
    /// a fresh local event time, so the next sync's copy of the same (now older) row is declined
    /// by the freshness gate instead of asking again.
    func test_Scenario_reconcile_asksOnce_thenKeepingThisDeviceSettlesTheNextSync() async {
        let clock = AdvancingClock(Self.localEventTime)
        _ = await reconcileRestoredEpisode(strategy: .ask, observeFirst: true, clock: clock)
        guard let conflict = playerManager.pendingConflicts.first else {
            return XCTFail("precondition: the first sync asks")
        }

        // What the sheet does for "Keep This Device", minus the network resolve.
        clock.now = Self.newerServerTime.addingTimeInterval(60)
        playerManager.resolveConflictIfPlaying(conflict, chosenPosition: conflict.localPosition)
        playerManager.pendingConflicts.removeAll { $0.id == conflict.id }

        await playerManager.reconcileNowPlayingWithServer()
        XCTAssertTrue(playerManager.pendingConflicts.isEmpty, "a resolved conflict must not ask again")
        XCTAssertEqual(audioManager.currentPosition, Self.localPositionSec, accuracy: 1.0)
    }

    /// Dismissing the sheet answers nothing, but the next refresh brings the same row again
    /// (the phone pulled `/playback/current` four times in three minutes on 2026-10-28). The
    /// same row must not ask twice in one launch; a different row may.
    func test_reconcile_doesNotAskAgainForTheSameRow_afterTheSheetIsDismissed() async {
        _ = await reconcileRestoredEpisode(strategy: .ask, observeFirst: true)
        XCTAssertEqual(playerManager.pendingConflicts.count, 1, "precondition: the first sync asks")

        playerManager.pendingConflicts.removeAll()  // what dismissing the sheet does
        await playerManager.reconcileNowPlayingWithServer()
        XCTAssertTrue(playerManager.pendingConflicts.isEmpty, "the same row, dismissed, must not ask again")
    }

    // MARK: - Keeping this device's position under .ask is not an adopt

    /// A fresh player (one reconcile per instance) on `.ask`, holding the restored episode at 828 s, whose client answers
    /// `/playback/current` with `row`. Replaces `audioManager` and `playerManager`, and returns the client so a test can read
    /// what the player pushed.
    private func restoredPlayer(answering row: ProPlaybackState) async -> ReconcileSpy {
        audioManager = AudioManager(now: { Self.localEventTime })
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = podcastManager
        playerManager.settingsManager = settingsManager
        playerManager.playbackBaselines = PlaybackBaselineStore(
            fileURL: tempDir.appendingPathComponent("baselines-\(UUID().uuidString).json"))
        settingsManager.syncConflictStrategy = .ask

        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(row)
        playerManager.setSyncClient(spy, deviceId: "test-device")
        // `setSyncClient` spawns its own restore task. Drain it before the item is loaded, so the reconcile under test is the
        // only thing that reads the row.
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value
        loadRestoredButUnplayedEpisode()
        return spy
    }

    /// A row at position 0 reaches Case 3 for an item the listener never touched (no `clientUpdatedAt`,
    /// or one inside the skew band at or below the restored stamp). `.ask` kept the local 828 by calling
    /// `adoptRemotePosition(828, eventTime: nil)`, which moves nothing but marks the item observed. The next `.background`
    /// flush then sent the restored pair (828 s, the PREVIOUS launch's stamp) as a now-playing claim, and the CAS arm
    /// applies a stamped push verbatim. Keeping local is not an adopt, so the item stays unobserved and pushes nothing.
    func test_EDGE_reconcile_askKeepsLocal_whenServerRowIsAtZero_doesNotMarkTheRestoredItemObserved() async throws {
        let rows: [(name: String, updatedAt: Date?, clientUpdatedAt: Date?)] = [
            ("legacy row, no stamps", nil, nil),
            ("legacy row, arrival newer, no clientUpdatedAt", Self.newerServerTime, nil),
            ("stamped at the restored instant", Self.localEventTime, Self.localEventTime),
        ]
        for row in rows {
            let spy = await restoredPlayer(answering: serverState(positionSec: 0, updatedAt: row.updatedAt,
                                                                   clientUpdatedAt: row.clientUpdatedAt))
            XCTAssertFalse(audioManager.playbackObservedThisLaunch, "\(row.name): precondition")

            await playerManager.reconcileNowPlayingWithServer()

            XCTAssertEqual(audioManager.currentPosition, Self.localPositionSec, accuracy: 1.0,
                           "\(row.name): the row holds no progress, so this device keeps its own")
            XCTAssertFalse(audioManager.playbackObservedThisLaunch,
                           "\(row.name): keeping this device's own position is not an observation")

            // The two paths that push without a listener: the observed-gated flush, and the whole lifecycle flush.
            let flush = playerManager.syncObservedNowPlayingToProServer()
            XCTAssertNil(flush, "\(row.name): nothing this launch touched, so the .background flush sends no claim")
            await flush?.value
            await LifecycleSaves.pushPendingState(player: playerManager, podcast: podcastManager)
            let claims = await spy.playbackSyncCalls.filter { $0.nowPlaying == true }
            XCTAssertTrue(claims.isEmpty, "\(row.name): no now-playing claim may carry the restored pair: \(claims)")
        }
    }

    /// An item the listener DID touch is not a no-op either: the adopt wrote `Int(positionSeconds)`, which trails the live
    /// playhead by up to the 5 s `updateLocalProgress` throttle (and never refreshes after a Watch or sleep-timer pause), so
    /// keeping local snapped the player back and seeked the loaded item there.
    func test_EDGE_reconcile_askKeepsLocal_whenServerRowIsAtZero_doesNotMoveThePlayhead() async throws {
        _ = await restoredPlayer(answering: serverState(positionSec: 0, updatedAt: Self.newerServerTime,
                                                         clientUpdatedAt: Self.newerServerTime))
        audioManager.seek(to: Self.localPositionSec)   // a local seek in place: stamps the fixed clock, marks the item observed
        XCTAssertTrue(audioManager.playbackObservedThisLaunch, "precondition")
        audioManager.currentPosition = 833.6           // the engine moved on after the last whole-second write

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentPosition, 833.6, accuracy: 0.01, "keeping this device's position must not move the playhead")
        XCTAssertEqual(audioManager.playbackEventTime, Self.localEventTime, "and must not touch this device's ordering")
        XCTAssertTrue(playerManager.pendingConflicts.isEmpty, "a row with no progress is not a disagreement worth a sheet")
    }

    /// Green by design: the other half of the same branch. This device holds no position and the server does, so `.ask`
    /// takes the server's, carrying its event time, and that IS an agreement with the row.
    func test_EDGE_reconcile_askAdoptsServerPosition_whenThisDeviceHoldsNone() async throws {
        // No `clientUpdatedAt`, so the restored-item rule above the strategy switch does not take the row first.
        _ = await restoredPlayer(answering: serverState(updatedAt: Self.newerServerTime, clientUpdatedAt: nil, version: 7))
        audioManager.currentItem?.positionSeconds = 0
        audioManager.currentPosition = 0

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentPosition, Self.serverPositionSec, accuracy: 1.0, "this device never played it, so the server's position is taken")
        XCTAssertEqual(audioManager.playbackEventTime, Self.newerServerTime, "carrying the server's event time")
        XCTAssertEqual(playerManager.playbackBaselines.baseline(for: Self.episodeUrl)?.syncedVersion, 7, "and taking it is an agreement")
        XCTAssertTrue(playerManager.pendingConflicts.isEmpty)
    }

    private final class AdvancingClock {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    /// Reconciles the restored episode against the newer server row on a fresh player (one
    /// reconcile per player instance), and returns the player's position afterwards.
    private func reconcileRestoredEpisode(
        strategy: SyncStrategy,
        observeFirst: Bool,
        serverEventTime: Date = newerServerTime,
        rowHasClientUpdatedAt: Bool = true,
        clock: AdvancingClock? = nil
    ) async -> Double {
        audioManager = AudioManager(now: { clock?.now ?? Self.localEventTime })
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = podcastManager
        playerManager.settingsManager = settingsManager
        playerManager.playbackBaselines = PlaybackBaselineStore(
            fileURL: tempDir.appendingPathComponent("baselines-\(UUID().uuidString).json"))
        settingsManager.syncConflictStrategy = strategy

        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(serverState(updatedAt: serverEventTime,
                                                           clientUpdatedAt: rowHasClientUpdatedAt ? serverEventTime : nil))
        playerManager.setSyncClient(spy, deviceId: "test-device")
        loadRestoredButUnplayedEpisode()
        if observeFirst {
            // A local seek in place: stamps the (fixed) clock and marks the item observed.
            audioManager.seek(to: Self.localPositionSec)
        }
        XCTAssertEqual(audioManager.playbackObservedThisLaunch, observeFirst, "precondition")

        await playerManager.reconcileNowPlayingWithServer()
        return audioManager.currentPosition
    }

    /// A server predating versioned rows (or a row with no version) must not fabricate a baseline —
    /// there is nothing honest to record, and inventing `0` would just be a slower way to
    /// write the same sentinel the store already returns for "no baseline".
    func test_reconcile_case3Adopt_withNoServerVersion_recordsNoBaseline() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(serverState(version: nil))
        playerManager.setSyncClient(spy, deviceId: "test-device")
        loadRestoredButUnplayedEpisode()

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentPosition, Self.serverPositionSec, accuracy: 1.0,
                       "precondition: the adopt still happens on a legacy server")
        XCTAssertNil(playerManager.playbackBaselines.baseline(for: Self.episodeUrl),
                    "no version on the wire means nothing honest to record")
    }
}
