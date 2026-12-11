import XCTest
import AVFoundation
import SwiftData
@testable import YourPods

/// A topic plays as a run of parts on the REAL `AudioManager` / `PlayerManager` pair, and the run is wired into the
/// engine's entry points: segment events reach the run inline, every Play and the
/// play/pause toggle go through it, and a seek lands inside the part it is in.
///
/// The doubles are the cue (it plays no sound; `holds` makes a jump wait on the chime so a test can stand inside it)
/// and the announcer (it speaks to nobody). Everything else is production: the segment session, the clip bound that
/// ends a part, `testablePlayerTick` (the observer's own body) and `AVQueuePlayer` over a long silent WAV on disk, so a
/// part that starts after zero seeks for real instead of hanging on an asset that never loads
/// (`PlaylistSegmentBoundaryTests` starts every segment at 0 for that reason). The WAV is handed in through
/// `assetFactory`, which also records the address each load asked for.
///
/// The writes a run must never make are the contract of `PlaylistPlaybackIsolationTests`, restated for a run: nothing
/// reaches `/playback/sync`, no episode action is queued, no stats are recorded and Up Next is untouched. The
/// listener's episode is set aside by the segment session and comes back at the end.
@MainActor
final class UltraRunIsolationTests: XCTestCase {

    // MARK: - Doubles

    /// Records every write that reaches the Pro server's playback and queue endpoints.
    private actor WriteSpy: SyncClient {
        private(set) var writes: [String] = []

        var supportsQueueSync: Bool { false }
        var supportsSettingsSync: Bool { false }
        var supportsPlaybackReconciliation: Bool { true }

        func syncPlayback(podcastUrl: String, episodeUrl: String, episodeGuid: String?, positionSec: Double?,
                          durationSec: Double?, nowPlaying: Bool?, completed: Bool?, deviceId: String?,
                          clientUpdatedAt: Date?, baseVersion: Int64?, metadata: PlaybackRowMetadata?) async throws -> ProPlaybackSyncResponse? {
            writes.append("now-playing \(episodeUrl)")
            return nil
        }

        func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
            writes.append(contentsOf: actions.map { "action \($0.action) \($0.episode)" })
            return []
        }

        func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
            writes.append("queue")
            return QueueSyncResult(items: items, droppedItems: [], version: 1)
        }

        /// Actor messages are processed in order; awaiting this after the calls under test lets anything they
        /// already enqueued land first.
        func barrier() {}

        func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
        func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
            SubscriptionDelta(add: [], remove: [], timestamp: 0)
        }
        func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
        func getQueue() async throws -> [QueueSyncItem] { [] }
    }

    /// The chime: ends at once by default; with `holds` it plays until `release()` or `stopCue()`, like the real one.
    @MainActor
    private final class TestCue: UltraCuePlaying {
        var holds = false
        private(set) var playCount = 0
        private(set) var stopCount = 0
        private var continuation: CheckedContinuation<Void, Never>?
        var isHolding: Bool { continuation != nil }

        func playCue() async {
            playCount += 1
            guard holds else { return }
            await withCheckedContinuation { continuation = $0 }
        }

        func stopCue() {
            stopCount += 1
            release()
        }

        func release() {
            let waiting = continuation
            continuation = nil
            waiting?.resume()
        }
    }

    /// Speaks to nobody and returns at once.
    @MainActor
    private final class TestAnnouncer: UltraJumpAnnouncing {
        func announce(_ text: String, limit: Duration) async {}
    }

    /// Parks a load right after its seek (`testableSeekWindowHook`): the clip is inserted and at its start, nothing has
    /// played yet, and the run is waiting on the load. `open()` lets the load go on.
    @MainActor
    private final class SeekWindow {
        private(set) var isParked = false
        private var continuation: CheckedContinuation<Void, Never>?

        func park() async {
            isParked = true
            await withCheckedContinuation { continuation = $0 }
        }

        func open() {
            let waiting = continuation
            continuation = nil
            waiting?.resume()
        }
    }

    // MARK: - Fixtures

    private static let partOne = UltraPart(startSec: 10, endSec: 40)
    private static let partTwo = UltraPart(startSec: 70, endSec: 100)
    private static let listenerId = "listener-ep"
    private static let listenerUrl = "https://cdn.example.com/listener.mp3"
    /// Where the listener's paused episode stands, and so what a run sets aside and hands back.
    private static let listenerPlace: TimeInterval = 1234
    /// Carries a tracker prefix and a tracking parameter: P3 would rewrite it, and a part must not.
    private static let enclosure = "https://dts.podtrac.com/redirect.mp3/cdn.example.com/ep.mp3?utm_source=feed&awEpisodeId=7"

    private let source = UltraRunSource(
        episodeGuid: "source-ep", podcastUrl: "https://feed.example.com/rss", audioUrl: UltraRunIsolationTests.enclosure,
        episodeTitle: "The Episode", podcastTitle: "The Show", artworkUrl: nil, durationSeconds: 3600)

    private var container: ModelContainer!
    private var podcastManager: PodcastManager!
    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!
    private var ultraRun: UltraRunPlayer!
    private var spy: WriteSpy!
    private var resolver: GatedURLResolver!
    private var seekWindow: SeekWindow?
    private var cue: TestCue!
    private var audioFile: PlayableAudioFixture!
    private var tempDir: URL!
    private var queueFixture: AudioPersistenceFixture?
    private var queueFixtures: [AudioPersistenceFixture] = []

    /// Every address `playEpisode` asked an asset for, in order.
    private var loadedUrls: [String] = []
    private var finished: [UltraRun] = []
    private var completed: [String] = []
    private var resumeListenerCount = 0

    private let profileId = "test-ultra-run-isolation"

    override func setUp() async throws {
        try await super.setUp()
        clearDefaults()
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        podcastManager = PodcastManager(modelContext: container.mainContext)
        resolver = GatedURLResolver()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ultra-run-isolation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        spy = WriteSpy()
        audioFile = try PlayableAudioFixture(seconds: 120, sampleRate: 8_000)
        let fixture = try AudioPersistenceFixture()
        queueFixture = fixture
        queueFixtures.append(fixture)
        try await buildPlayerAndRun(using: fixture)
    }

    /// Build the whole player/run graph only after the fixture's legacy values are seeded.
    private func buildPlayerAndRun(using fixture: AudioPersistenceFixture) async throws {
        let store = QueueSnapshotStore(fileURL: fixture.fileURL, legacy: QueueLegacyState(capturing: fixture.defaults))
        audioManager = AudioManager(urlResolver: resolver, queueDefaults: fixture.defaults, queueSnapshotStore: store)
        try await audioManager.awaitQueueRestoration()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = podcastManager
        playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: tempDir.appendingPathComponent("baselines.json"))

        audioManager.assetFactory = { [weak self] url, _ in
            self?.loadedUrls.append(url.absoluteString)
            return AVURLAsset(url: self?.audioFile.url ?? url)
        }
        let original = audioManager.onEpisodeCompleted
        audioManager.onEpisodeCompleted = { [weak self] item in
            self?.completed.append(item.id)
            original?(item)
        }

        cue = TestCue()
        ultraRun = UltraRunPlayer(
            engine: playerManager, cue: cue, announcer: TestAnnouncer(),
            settings: { UltraRunSettings(jumpNote: true, jumpSound: true, nextLeavesTopic: false) },
            resumeListener: { [weak self] in
                self?.resumeListenerCount += 1
                self?.playerManager.play()
            },
            currentItemId: { [weak self] in self?.audioManager.currentItem?.id },
            localFile: { _ in nil },
            account: { "listener@example.com" },
            onFinished: { [weak self] run, _ in self?.finished.append(run) },
            sleep: { _ in })
        playerManager.ultraRun = ultraRun
    }

    override func tearDown() async throws {
        cue?.release()
        audioManager?.testableSeekWindowHook = nil
        seekWindow?.open()
        if let ultraRun, ultraRun.status != .idle { ultraRun.stop(resume: false) }
        audioManager?.stop()
        if let audioManager { _ = try await audioManager.flushQueuePersistence() }
        for fixture in queueFixtures { try fixture.cleanUp() }
        queueFixtures = []
        queueFixture = nil
        clearDefaults()
        audioFile?.cleanUp()
        try? FileManager.default.removeItem(at: tempDir)
        ultraRun = nil
        cue = nil
        playerManager = nil
        audioManager = nil
        podcastManager = nil
        container = nil
        spy = nil
        resolver = nil
        seekWindow = nil
        audioFile = nil
        try await super.tearDown()
    }

    private func clearDefaults() {
        clearAudioPersistenceDefaults()
        UserDefaults.standard.removeObject(forKey: "activeProfileId")
        UserDefaults.standard.removeObject(forKey: "pendingPlaylistPositions")
    }

    // MARK: - Helpers

    private func topic() throws -> UltraRun {
        try XCTUnwrap(UltraRun(topic: UltraTopic(id: "ultra-topic:t1", title: "The whole topic", summary: nil,
                                                 parts: [Self.partOne, Self.partTwo], totalSec: nil, played: false)))
    }

    private var partOneId: String { "ultra-topic:t1#1" }
    private var partTwoId: String { "ultra-topic:t1#2" }

    /// Polls the main actor until `condition` holds, with a wall-clock limit for the real engine. Never sleeps.
    private func waitUntil(_ what: String, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { await Task.yield() }
        if !condition() { XCTFail("timed out waiting for \(what)", file: file, line: line) }
    }

    /// Lets every ready task run, for an assertion that nothing more happens.
    private func settle() async {
        for _ in 0..<60 { await Task.yield() }
    }

    /// Lets anything the calls under test already sent reach the spy.
    private func drain() async {
        for _ in 0..<20 { await Task.yield() }
        await spy.barrier()
        for _ in 0..<20 { await Task.yield() }
        await spy.barrier()
    }

    /// The listener's own episode, loaded paused at 1234 s: what the segment session sets aside. The spy joins AFTER it loads, so
    /// nothing the load itself sends (or sends later) is counted against the run.
    private func startListenerEpisode() async {
        let listener = QueueItem(id: Self.listenerId, title: "Listener", podcastTitle: "Show", audioUrl: Self.listenerUrl,
                                 artworkUrl: nil, durationSeconds: 3600, positionSeconds: 0,
                                 podcastUrl: "https://feed.example.com/rss", pubDate: nil, privacyMode: true)
        await audioManager.playEpisode(listener, autoPlay: false)
        audioManager.testableSetPlaybackState(position: Self.listenerPlace, duration: 3600)
        await drain()
        playerManager.setSyncClient(spy, deviceId: "test-device")
        // The login sync `setSyncClient` starts is not under test (and would reconcile); cancelled before its body runs.
        playerManager.cancelInFlightPlaybackSync()
        await drain()
    }

    /// Starts `run` over the listener's episode with its place pinned again at the instant the session reads it. The real player's
    /// clock callbacks can land after `startListenerEpisode()` staged that place (they report the loaded item's own 0, and the engine
    /// writes a tick into `currentPosition` unconditionally), so the staged place is set again here, with no suspension between the
    /// pin and `beginSegmentSession` reading it: the same rule as `UltraUpNextScenarioTests.pinListenerPlace`.
    private func startRun(_ run: UltraRun) {
        audioManager.testableSetPlaybackState(position: Self.listenerPlace, duration: 3600)
        ultraRun.play(run, source: source)
    }

    /// Part 1 of the topic is playing.
    private func playTheRun() async throws {
        await startListenerEpisode()
        startRun(try topic())
        await waitUntil("part 1 to play") { ultraRun.status == .playing && audioManager.currentItem?.id == partOneId }
    }

    /// The playhead of the part reaches its end, the way the observer reports it.
    private func tickToTheEnd(of part: UltraPart) {
        audioManager.testableSetPlaybackState(position: Double(part.endSec) - 0.4, duration: 3600)
        audioManager.testablePlayerTick(Double(part.endSec))
    }

    /// Part 2 is playing: the jump has been made, and the load behind it has settled too, so a tick a test puts on the
    /// playhead is not mistaken for where that load landed.
    private func jumpToPartTwo() async throws {
        try await playTheRun()
        tickToTheEnd(of: Self.partOne)
        await waitUntil("part 2 to play") { ultraRun.partIndex == 1 && ultraRun.status == .playing }
        await waitUntilSettled()
    }

    /// The engine has finished loading the current part and the run has checked where it landed. The jump sets `.playing`
    /// BEFORE it awaits the load and checks the landing (`fail()` follows a bad one), so a test that reads the status right
    /// after `.playing` has not yet seen the verdict.
    private func waitUntilSettled() async {
        await waitUntil("the load to finish") { !audioManager.testableIsLoadingNewEpisode }
        await settle()
    }

    /// The run's own resume reached the engine: it was asked to start since `before` (`testableEngineStartCount`) and the
    /// intent to play stands. A regression that swallows the resume (the engine's question answered `true` when it should
    /// not be) leaves both unchanged.
    private func assertTheEngineStarted(since before: Int, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThan(audioManager.testableEngineStartCount, before, "\(what): the engine was never asked to start",
                             file: file, line: line)
        XCTAssertTrue(audioManager.intendsPlayback, "\(what): nothing intends playback, so the run reads playing over silence",
                      file: file, line: line)
    }

    /// The jump is waiting on the chime, and part 2's paused load has reached the engine.
    private func standInTheChime() async throws {
        try await playTheRun()
        cue.holds = true
        tickToTheEnd(of: Self.partOne)
        await waitUntil("the chime") { ultraRun.isJumping && cue.isHolding }
        await waitUntil("part 2's load to reach the engine") { loadedUrls.count == 3 }
    }

    /// Where the real player stands in the loaded file, or nil before it can say.
    private var filePosition: TimeInterval? {
        guard let seconds = audioManager.testableActivePlayerItem?.currentTime().seconds, seconds.isFinite else { return nil }
        return seconds
    }

    private func isNear(_ target: TimeInterval) -> Bool {
        guard let position = filePosition else { return false }
        return abs(position - target) < 1.5
    }

    // MARK: - The contract

    func test_Scenario_aTwoPartTopic_playedToTheEnd_writesNothingAboutTheEpisode_andHandsTheEpisodeBack() async throws {
        await startListenerEpisode()
        let writesBefore = await spy.writes
        let actionsBefore = podcastManager.episodeActionSync.outbox.count + podcastManager.actionMap.count
        let statsBefore = await playerManager.statsBuffer.pending.count
        loadedUrls = []

        startRun(try topic())
        await waitUntil("part 1 to play") { ultraRun.status == .playing }
        XCTAssertTrue(audioManager.isInSegmentSession, "precondition: the run holds the engine")
        XCTAssertEqual(audioManager.currentItem?.id, partOneId)

        let startsBeforeTheJump = audioManager.testableEngineStartCount
        tickToTheEnd(of: Self.partOne)                       // part 1 ends: .reachedEnd, then the jump
        await waitUntil("part 2 to play") { ultraRun.partIndex == 1 && ultraRun.status == .playing }
        await waitUntilSettled()
        XCTAssertEqual(audioManager.currentItem?.id, partTwoId)
        XCTAssertEqual(cue.playCount, 1, "the chime played once, at the jump")
        assertTheEngineStarted(since: startsBeforeTheJump, "after the jump")

        tickToTheEnd(of: Self.partTwo)                       // part 2 ends: the run is over
        await waitUntil("the run to finish") { ultraRun.status == .idle }
        await drain()

        let writes = await spy.writes
        XCTAssertEqual(writes, writesBefore, "a run reached /playback/sync or the queue endpoint")
        XCTAssertEqual(podcastManager.episodeActionSync.outbox.count + podcastManager.actionMap.count, actionsBefore,
                       "a run queued an episode action")
        let stats = await playerManager.statsBuffer.pending.count
        XCTAssertEqual(stats, statsBefore, "a run was recorded as listening or skipping")
        XCTAssertEqual(audioManager.queue.count, 0, "a part leaked into Up Next (and so into queue sync)")
        XCTAssertEqual(completed, [], "reaching a part's end completed an episode")
        XCTAssertEqual(loadedUrls, [Self.enclosure, Self.enclosure],
                       "each part loads the enclosure byte for byte, even with the tracker prefix and privacyMode on for the episode")

        XCTAssertFalse(audioManager.isInSegmentSession)
        XCTAssertEqual(audioManager.currentItem?.id, Self.listenerId, "the listener's episode came back")
        XCTAssertEqual(audioManager.currentPosition, Self.listenerPlace, "at the place it was set aside")
        XCTAssertEqual(finished.map(\.clipId), ["ultra-topic:t1"], "the done mark was asked for once")
    }

    /// Clip rows and runs have only ever existed under a YourPods profile. With
    /// a gPodder profile syncing (the spy is its client) and a saved YourPods account used for Ultra only, a topic played to its end
    /// sends its done mark to our server through the Ultra-only client, and nothing about it to the gPodder server.
    func test_aClipPlayedUnderAGPodderProfile_uploadsNothingAboutItToTheGPodderServer() async throws {
        let accounts = UltraOnlyWireWorld.ultraOnly(active: UltraOnlyWireWorld.gPodder).resolver()
        let rig = try StoreRig(api: { accounts.ultraAPI() })
        defer { rig.removeSuite() }
        rig.store.accountDidChange(to: accounts.accountKey)
        rig.store.advisoryDidChange(isUltra: true, account: accounts.accountKey)
        XCTAssertTrue(rig.store.isEnabled, "precondition: Ultra is on for the Ultra-only account")
        let outbox = UltraPlayedOutbox(defaults: rig.defaults, account: { rig.store.account }, isEnabled: { rig.store.isEnabled })
        var marks: [Task<Void, Never>] = []
        // The app's finished-clip hook, over the resolver.
        ultraRun = UltraRunPlayer(
            engine: playerManager, cue: cue, announcer: TestAnnouncer(),
            settings: { UltraRunSettings(jumpNote: true, jumpSound: true, nextLeavesTopic: false) },
            resumeListener: { [weak self] in self?.playerManager.play() },
            currentItemId: { [weak self] in self?.audioManager.currentItem?.id },
            localFile: { _ in nil },
            account: { rig.store.account },
            onFinished: { [weak self] run, account in
                self?.finished.append(run)
                if let mark = rig.store.clipFinished(run.clipId, account: account, outbox: outbox, using: accounts.ultraAPI()) {
                    marks.append(mark)
                }
            },
            sleep: { _ in })
        playerManager.ultraRun = ultraRun

        await startListenerEpisode()
        RecordingURLProtocol.reset()
        let actionsBefore = podcastManager.episodeActionSync.outbox.count + podcastManager.actionMap.count
        let writesBefore = await spy.writes
        XCTAssertEqual(writesBefore, [], "precondition: nothing was sent to the gPodder server before the run")

        startRun(try topic())
        await waitUntil("part 1 to play") { ultraRun.status == .playing }
        tickToTheEnd(of: Self.partOne)
        await waitUntil("part 2 to play") { ultraRun.partIndex == 1 && ultraRun.status == .playing }
        await waitUntilSettled()
        tickToTheEnd(of: Self.partTwo)
        await waitUntil("the run to finish") { ultraRun.status == .idle }
        for mark in marks { await mark.value }
        await drain()

        XCTAssertEqual(finished.map(\.clipId), ["ultra-topic:t1"], "the run finished")
        let writes = await spy.writes
        XCTAssertEqual(writes, [], "nothing about the clip or its episode reached the gPodder server")
        XCTAssertEqual(podcastManager.episodeActionSync.outbox.count + podcastManager.actionMap.count, actionsBefore,
                       "no episode action was queued for the run's episode")
        // Writes only: a read another test started may land on the process-wide recorder at any time.
        XCTAssertEqual(RecordingURLProtocol.requests.filter { $0.method != "GET" }.map { "\($0.method) \($0.path)" },
                       ["POST /api/yourpods/ultra/clips/played"],
                       "the control: the done mark went to our server, through the Ultra-only client")
        XCTAssertEqual(outbox.pending.count, 0)
    }

    /// The real player's clock callbacks can land between the test staging the listener's place and the run starting (they report the
    /// loaded item's own 0, and nothing guards a paused item's tick). The run must set aside the place the test staged. A stray tick is
    /// delivered by hand here, so the order that was a rare race is the order of every run.
    func test_aStrayClockTickBeforeTheRun_doesNotMoveTheStashedPlace() async throws {
        await startListenerEpisode()
        let item = try XCTUnwrap(audioManager.testableActivePlayerItem, "precondition: the listener's episode is the loaded item")
        audioManager.testableDeliverPlayerClock(0, from: item, engineIsRunning: false)
        XCTAssertEqual(audioManager.currentPosition, 0, "precondition: the stray tick reached the place the run reads")

        startRun(try topic())

        let session = try XCTUnwrap(audioManager.segmentSession, "the run opened a segment session")
        XCTAssertEqual(session.item?.id, Self.listenerId)
        XCTAssertEqual(session.position, Self.listenerPlace, "the run set aside the stray tick's 0, not the place the listener was at")
    }

    /// The playback clock is not the run's to move. Every part's load and play stamps `playbackEventTime` and
    /// marks the launch as having observed playback; the Pro sync and the background flush push an observed episode as now-playing.
    /// An episode restored into the mini player and never touched must be exactly that after a whole run: unobserved, same stamp.
    /// (Staged through the restore path, not `startListenerEpisode()`, whose own load is an observation. The resume rule plays the
    /// listener's episode again only when it was playing, which this one was not.)
    func test_Scenario_aRunOverARestoredEpisodeNobodyTouched_leavesItUnobserved_withTheStampItWasRestoredWith() async throws {
        let restoredStamp = Date(timeIntervalSince1970: 1_000)
        let listener = QueueItem(id: Self.listenerId, title: "Listener", podcastTitle: "Show", audioUrl: Self.listenerUrl,
                                 artworkUrl: nil, durationSeconds: 3600, positionSeconds: 1234,
                                 podcastUrl: "https://feed.example.com/rss", pubDate: nil, privacyMode: true)
        let fixture = try AudioPersistenceFixture()
        fixture.defaults.set(try JSONEncoder().encode(listener), forKey: "savedCurrentItem")
        fixture.defaults.set(1234.0, forKey: "savedCurrentPosition")
        fixture.defaults.set(restoredStamp, forKey: "savedPlaybackEventTime")
        // The setUp graph already bootstrapped an empty store. Settle it and compose a new
        // graph around the seeded fixture so restoration reads the real legacy state.
        _ = try await audioManager.flushQueuePersistence()
        queueFixture = fixture
        queueFixtures.append(fixture)
        try await buildPlayerAndRun(using: fixture)
        try await audioManager.restoreQueue()
        XCTAssertEqual(audioManager.currentItem?.id, Self.listenerId, "precondition: the episode was restored")
        XCTAssertFalse(audioManager.playbackObservedThisLaunch, "precondition: a restore is not an observation")
        XCTAssertEqual(audioManager.playbackEventTime, restoredStamp, "precondition: the stamp came from disk")

        ultraRun.play(try topic(), source: source)
        await waitUntil("part 1 to play") { ultraRun.status == .playing && audioManager.currentItem?.id == partOneId }
        XCTAssertTrue(audioManager.playbackObservedThisLaunch, "precondition: the run's own load is an observation while it plays")
        tickToTheEnd(of: Self.partOne)
        await waitUntil("part 2 to play") { ultraRun.partIndex == 1 && ultraRun.status == .playing }
        await waitUntilSettled()
        tickToTheEnd(of: Self.partTwo)
        await waitUntil("the run to finish") { ultraRun.status == .idle }

        XCTAssertEqual(audioManager.currentItem?.id, Self.listenerId, "the episode came back")
        XCTAssertEqual(resumeListenerCount, 0, "and stays paused: it was not playing")
        XCTAssertFalse(audioManager.playbackObservedThisLaunch,
                       "a run left the untouched episode looking observed: the next sync would push it as now-playing")
        XCTAssertEqual(audioManager.playbackEventTime, restoredStamp, "and with a newer stamp than the one it was restored with")
    }

    // MARK: - Pause during the jump, then Play

    func test_pauseDuringTheJump_thenPlay_loadsPartTwoAtItsStart_andNeverReadsOutsideIt() async throws {
        try await standInTheChime()
        playerManager.pause()
        XCTAssertEqual(ultraRun.status, .paused)
        XCTAssertTrue(ultraRun.heldAtJump, "Pause held the run at the next part's start")
        let loadsBefore = loadedUrls.count

        var positions: [TimeInterval] = []
        let startsBefore = audioManager.testableEngineStartCount
        playerManager.play()
        await waitUntil("part 2 to play again") {
            if audioManager.currentItem?.id == partTwoId { positions.append(audioManager.currentPosition) }
            return ultraRun.status == .playing && loadedUrls.count == loadsBefore + 1
        }
        await waitUntilSettled()
        assertTheEngineStarted(since: startsBefore, "after Pause then Play")

        XCTAssertEqual(loadedUrls.count, loadsBefore + 1, "Play reloaded the part once")
        XCTAssertEqual(audioManager.currentItem?.id, partTwoId)
        XCTAssertEqual(audioManager.currentItem?.positionSeconds, Self.partTwo.startSec, "the load starts at part 2's start")
        XCTAssertFalse(ultraRun.heldAtJump)
        XCTAssertFalse(positions.isEmpty)
        XCTAssertTrue(positions.allSatisfy { $0 >= Double(Self.partTwo.startSec) && $0 <= Double(Self.partTwo.endSec) },
                      "the playhead read a second outside part 2: \(positions)")
    }

    // MARK: - A speed picked during a topic

    /// The listener picks 1.75 in part 1. The jump to part 2 and a scrub back into part 1 are each a fresh part load, and
    /// each used to resolve the show's speed over it (1.0 here: this harness has no settings manager). Only a run's first
    /// load resolves the speed.
    func test_aSpeedPickedDuringPartOne_isKeptAcrossTheJump_andAScrubBack() async throws {
        try await playTheRun()
        playerManager.setPlaybackRate(1.75)
        tickToTheEnd(of: Self.partOne)
        await waitUntil("part 2 to play") {
            ultraRun.partIndex == 1 && ultraRun.status == .playing && audioManager.currentItem?.id == partTwoId
        }
        await waitUntilSettled()
        XCTAssertEqual(audioManager.playbackRate, 1.75, accuracy: 0.0001, "the jump kept the listener's speed")

        ultraRun.seek(toJoined: 5)
        await waitUntil("part 1 to play again") {
            audioManager.currentItem?.id == partOneId && ultraRun.status == .playing
        }
        await waitUntilSettled()
        XCTAssertEqual(audioManager.playbackRate, 1.75, accuracy: 0.0001, "a scrub back into part 1 kept it")
    }

    /// `reloadHeldPart`'s path on the real engine: a Pause held the run at the jump, so Play loads part 2 again.
    /// These are the steps of `standInTheChime()` with the speed change between them (that helper starts the run itself).
    func test_aSpeedPickedDuringPartOne_isKeptWhenPlayReloadsThePartAPauseHeldAtTheJump() async throws {
        try await playTheRun()
        playerManager.setPlaybackRate(1.75)
        cue.holds = true
        tickToTheEnd(of: Self.partOne)
        await waitUntil("the chime") { ultraRun.isJumping && cue.isHolding }
        await waitUntil("part 2's load to reach the engine") { loadedUrls.count == 3 }
        playerManager.pause()
        XCTAssertTrue(ultraRun.heldAtJump, "Pause held the run at the next part's start")

        playerManager.play()
        await waitUntil("part 2 to play again") {
            ultraRun.status == .playing && audioManager.currentItem?.id == partTwoId
        }
        await waitUntilSettled()
        XCTAssertEqual(audioManager.playbackRate, 1.75, accuracy: 0.0001,
                       "Play on a run held at the jump reloaded part 2 at the listener's speed")
    }

    /// A control that passes before and after: a run still STARTS at its show's resolved speed, whatever rate the listener
    /// was hearing on their own episode.
    func test_aRunStartsAtItsShowsResolvedSpeed_notTheRateTheListenerWasHearing() async throws {
        await startListenerEpisode()
        playerManager.setPlaybackRate(2.0)
        startRun(try topic())
        await waitUntil("part 1 to play") { ultraRun.status == .playing && audioManager.currentItem?.id == partOneId }
        await waitUntilSettled()
        XCTAssertEqual(audioManager.playbackRate, 1.0, accuracy: 0.0001,
                       "the run's first load resolves its own show's speed (1.0 in this harness)")
    }

    /// Every Play reaches the run, not only the one through `PlayerManager`. During the jump a press changes nothing; on
    /// a run held at the jump it reloads the part at its start. The routes are the ones that bypass `PlayerManager.play()`:
    /// the CarPlay row, the watch, the Live Activity, the widget and Siri.
    private func assertAPress_isTheRuns(_ routeName: String, file: StaticString = #filePath, line: UInt = #line,
                                        _ press: @MainActor () async -> Void) async throws {
        try await standInTheChime()
        let loadsBefore = loadedUrls.count

        await press()
        await settle()
        XCTAssertEqual(ultraRun.status, .jumping, "\(routeName): Play during the jump does nothing extra", file: file, line: line)
        XCTAssertFalse(audioManager.isPlaying, "\(routeName): part 2 started under the chime", file: file, line: line)
        XCTAssertFalse(audioManager.intendsPlayback, "\(routeName): the press set an intent to play", file: file, line: line)
        XCTAssertEqual(loadedUrls.count, loadsBefore, "\(routeName): the press loaded something", file: file, line: line)
        XCTAssertTrue(cue.isHolding, "\(routeName): the chime was cut", file: file, line: line)

        playerManager.pause()
        XCTAssertEqual(ultraRun.status, .paused, file: file, line: line)
        let startsBefore = audioManager.testableEngineStartCount
        await press()
        await waitUntil("\(routeName): part 2 to play", file: file, line: line) {
            ultraRun.status == .playing && loadedUrls.count == loadsBefore + 1
        }
        await waitUntilSettled()
        assertTheEngineStarted(since: startsBefore, routeName, file: file, line: line)
        XCTAssertEqual(audioManager.currentItem?.id, partTwoId, routeName, file: file, line: line)
        XCTAssertEqual(audioManager.currentItem?.positionSeconds, Self.partTwo.startSec,
                       "\(routeName): the held run reloads at part 2's start", file: file, line: line)
    }

    func test_play_throughPlayerManager_isTheRuns() async throws {
        try await assertAPress_isTheRuns("PlayerManager.play (the in-app button, lock screen, AirPods, Mac menu)") {
            self.playerManager.play()
        }
    }

    func test_play_straightToTheEngine_isTheRuns() async throws {
        try await assertAPress_isTheRuns("AudioManager.play (CarPlay row, watch, media-intent fallback)") {
            self.audioManager.play()
        }
    }

    func test_togglePlayPause_onTheEngine_isTheRuns() async throws {
        try await assertAPress_isTheRuns("AudioManager.togglePlayPause (Live Activity)") {
            self.audioManager.togglePlayPause()
        }
    }

    func test_resumePlayback_isTheRuns() async throws {
        try await assertAPress_isTheRuns("AudioManager.resumePlayback (widget, Siri)") {
            await self.audioManager.resumePlayback()
        }
    }

    // MARK: - An interruption or a route change during the jump

    /// During the chime the engine is paused on purpose and `wantsPlayback` is false; the run's intent to play lives only in the
    /// run (`status == .jumping`). The handlers must still treat that as playing: record it, and pause, so the run holds at the
    /// next part's start instead of the jump's last step starting the part under a call or on the speaker.
    func test_anInterruptionDuringTheChime_holdsTheRun_andItsEndReloadsThePartAtItsStart() async throws {
        try await standInTheChime()
        XCTAssertFalse(audioManager.intendsPlayback, "precondition: the engine's own intent is off during the chime")
        XCTAssertTrue(ultraRun.isJumping)
        let startsBefore = audioManager.testableEngineStartCount

        audioManager.testableHandleInterruption(began: true)

        XCTAssertTrue(audioManager.wasPlayingBeforeInterruption, "the jump counts as playing")
        XCTAssertEqual(ultraRun.status, .paused, "the interruption's pause held the run")
        XCTAssertTrue(ultraRun.heldAtJump)
        XCTAssertFalse(cue.isHolding, "holding the run cut the chime")
        await settle()
        XCTAssertEqual(ultraRun.status, .paused, "and the jump task that was waiting on the chime bowed out")
        XCTAssertFalse(audioManager.isPlaying)
        XCTAssertFalse(audioManager.intendsPlayback)
        XCTAssertEqual(audioManager.testableEngineStartCount, startsBefore, "the engine was never started under the interruption")

        let loadsBefore = loadedUrls.count
        let resumes = audioManager.testableHandleInterruption(began: false, shouldResume: true)
        XCTAssertTrue(resumes, "the system said to resume and the jump was playing")
        await waitUntil("part 2 to play again") { ultraRun.status == .playing && loadedUrls.count == loadsBefore + 1 }
        await waitUntilSettled()
        assertTheEngineStarted(since: startsBefore, "after the interruption ended")
        XCTAssertEqual(audioManager.currentItem?.id, partTwoId)
        XCTAssertEqual(audioManager.currentItem?.positionSeconds, Self.partTwo.startSec, "the part reloads at its start")
        XCTAssertFalse(ultraRun.heldAtJump)
    }

    /// An interruption that ends without `shouldResume` leaves the run held: nothing plays by itself.
    func test_anInterruptionDuringTheChime_thatEndsWithoutShouldResume_leavesTheRunHeld() async throws {
        try await standInTheChime()
        let startsBefore = audioManager.testableEngineStartCount
        let loadsBefore = loadedUrls.count

        audioManager.testableHandleInterruption(began: true)
        let resumes = audioManager.testableHandleInterruption(began: false, shouldResume: false)
        await settle()

        XCTAssertFalse(resumes)
        XCTAssertEqual(ultraRun.status, .paused)
        XCTAssertTrue(ultraRun.heldAtJump)
        XCTAssertEqual(audioManager.testableEngineStartCount, startsBefore)
        XCTAssertEqual(loadedUrls.count, loadsBefore, "nothing reloaded")
    }

    /// Headphones unplugged during the chime: the run holds, the part does not start on the speaker, and nothing resumes by
    /// itself (a route change never auto-resumes).
    func test_aRouteChangeDuringTheChime_holdsTheRun_andStartsNothingOnTheSpeaker() async throws {
        try await standInTheChime()
        XCTAssertFalse(audioManager.intendsPlayback, "precondition: the engine's own intent is off during the chime")
        let startsBefore = audioManager.testableEngineStartCount
        let loadsBefore = loadedUrls.count

        let didPause = audioManager.testableHandleRouteChange(reason: .oldDeviceUnavailable)
        await settle()

        XCTAssertTrue(didPause, "the route handler paused: the jump counts as playing")
        XCTAssertEqual(ultraRun.status, .paused)
        XCTAssertTrue(ultraRun.heldAtJump)
        XCTAssertFalse(cue.isHolding, "holding the run cut the chime")
        XCTAssertFalse(audioManager.isPlaying)
        XCTAssertFalse(audioManager.intendsPlayback)
        XCTAssertEqual(audioManager.testableEngineStartCount, startsBefore, "part 2 never started on the speaker")
        XCTAssertEqual(loadedUrls.count, loadsBefore)
    }

    // MARK: - The play button and the toggle during the jump

    func test_togglePlayPause_whileJumping_pausesTheRun_andPlayChangesNothing() async throws {
        try await standInTheChime()
        await waitUntil("the engine to be paused for the jump") { !playerManager.isPlaying }
        XCTAssertTrue(playerManager.displaysPlaying, "the in-app play button reads Pause during the jump")
        XCTAssertFalse(playerManager.isPlaying, "while the engine is paused: the system surfaces show paused")

        playerManager.play()
        await settle()
        XCTAssertEqual(ultraRun.status, .jumping, "Play during the jump: the jump goes on")
        XCTAssertFalse(audioManager.isPlaying, "the engine stays paused until the run resumes")

        playerManager.togglePlayPause()
        XCTAssertEqual(ultraRun.status, .paused, "the toggle read Pause and held the run")
        XCTAssertTrue(ultraRun.heldAtJump)
        XCTAssertFalse(playerManager.displaysPlaying)
        XCTAssertFalse(cue.isHolding, "holding the run cut the chime")
    }

    func test_displaysPlaying_followsTheEngine_whenNoRunIsJumping() async throws {
        await startListenerEpisode()
        XCTAssertFalse(playerManager.displaysPlaying, "nothing plays")
        ultraRun.play(try topic(), source: source)
        await waitUntil("part 1 to play") { ultraRun.status == .playing }
        XCTAssertFalse(ultraRun.isJumping)
        XCTAssertEqual(playerManager.displaysPlaying, playerManager.isPlaying, "outside a jump the button follows the engine")
    }

    // MARK: - Seeks at a part's edge

    /// A skip moves on the joined time line: part 2's start + 3 s is joined 33 s, and 15 s back is joined 18 s, which is part 1
    /// at 28. It crosses back into the part before, as the seek bar does, and clamps only at the clip's own start.
    func test_seekRelativeBack_atPartTwosStartPlus3_crossesBackIntoPartOne() async throws {
        try await jumpToPartTwo()
        let chimes = cue.playCount

        audioManager.testableSetPlaybackState(position: 73, duration: 3600)   // part 2's start + 3
        playerManager.seekRelative(seconds: -15)

        await waitUntil("part 1 to play at 28") { audioManager.currentItem?.id == partOneId && ultraRun.status == .playing && isNear(28) }
        XCTAssertEqual(audioManager.currentItem?.id, partOneId)
        XCTAssertTrue(isNear(28), "joined 33 - 15 = 18 is 18 s into part 1, which starts at 10 (\(filePosition ?? -1))")
        XCTAssertEqual(ultraRun.partIndex, 0)
        XCTAssertEqual(ultraRun.status, .playing)
        XCTAssertEqual(cue.playCount, chimes, "a skip is not a jump")
        await waitUntilSettled()
        XCTAssertEqual(ultraRun.status, .playing, "the landing check did not fail the run")
    }

    func test_seekRelativeForward_within15sOfPartOnesEnd_landsInPartTwo_withNoChime() async throws {
        try await playTheRun()
        cue.holds = true
        audioManager.testableSetPlaybackState(position: 30, duration: 3600)    // 10 s before part 1's end (joined 20)

        playerManager.seekRelative(seconds: 15)                                 // joined 35: 5 s into part 2

        XCTAssertFalse(ultraRun.isJumping, "a skip across the boundary is a part load, not the jump")
        await waitUntil("part 2 to play at 75") { audioManager.currentItem?.id == partTwoId && ultraRun.status == .playing && isNear(75) }
        XCTAssertEqual(ultraRun.partIndex, 1)
        XCTAssertTrue(isNear(75), "(\(filePosition ?? -1))")
        XCTAssertEqual(cue.playCount, 0, "no chime")
        XCTAssertFalse(cue.isHolding)
        XCTAssertFalse(ultraRun.isJumping)
        await waitUntilSettled()
        XCTAssertEqual(ultraRun.status, .playing, "the landing check did not fail the run")
    }

    func test_seekRelativeForward_insideThePart_isAnOrdinarySeek() async throws {
        try await playTheRun()
        audioManager.testableSetPlaybackState(position: 15, duration: 3600)
        playerManager.seekRelative(seconds: 15)                                 // 30 s: inside [10, 40)

        await waitUntil("the playhead to reach 30") { isNear(30) }
        XCTAssertEqual(ultraRun.status, .playing)
        XCTAssertEqual(cue.playCount, 0, "no jump")
        XCTAssertEqual(audioManager.currentItem?.id, partOneId)
    }

    func test_seekPastTheLastPartsEnd_callsOnFinished() async throws {
        try await jumpToPartTwo()

        playerManager.seek(to: 150)

        await waitUntil("the run to finish") { ultraRun.status == .idle }
        XCTAssertEqual(finished.map(\.clipId), ["ultra-topic:t1"], "a seek past the end of the last part is the end of the run")
        XCTAssertEqual(audioManager.currentItem?.id, Self.listenerId)
        XCTAssertEqual(completed, [])
    }

    func test_aSeekToAnyPlaceBeforeThePart_landsOnItsStart() async throws {
        try await jumpToPartTwo()
        playerManager.seek(to: 85)
        await waitUntil("the playhead to reach 85") { isNear(85) }

        playerManager.seek(to: 20)                                              // part 1's audio: not part 2's

        await waitUntil("the playhead to land") { isNear(70) || isNear(20) }
        XCTAssertTrue(isNear(70), "a run never plays audio that is not in it (\(filePosition ?? -1))")
    }

    // MARK: - A skip during the chime, and right after a part begins

    /// The chime plays and part 2's paused load is done: the engine holds part 2's clip, paused at its start. A skip is the seek
    /// bar's move: it cuts the chime and lands from the boundary, so +15 s is part 2 at 85, played at once. It never seeks the
    /// engine under the chime: it is always a fresh part load, so the hazard the old expectation pinned (a seek on part 1's clip,
    /// or on a clip nobody means to hear) cannot occur.
    func test_aSkipForwardDuringTheChime_cutsTheChime_andPartTwoPlaysFromTheSkip() async throws {
        try await standInTheChime()
        await waitUntil("part 2's paused load to finish") { !audioManager.testableIsLoadingNewEpisode }
        await waitUntil("part 2's clip to stand at its start") { isNear(Double(Self.partTwo.startSec)) }
        let startsBefore = audioManager.testableEngineStartCount

        playerManager.seekRelative(seconds: 15)

        XCTAssertFalse(cue.isHolding, "the skip cut the chime")
        XCTAssertNotEqual(ultraRun.status, .jumping, "a skip ends the jump: the part loads from the skip")
        await waitUntil("part 2 to play at 85") { ultraRun.status == .playing && isNear(85) }
        await waitUntilSettled()
        XCTAssertEqual(ultraRun.status, .playing, "the landing check failed the run")
        XCTAssertEqual(audioManager.currentItem?.id, partTwoId)
        assertTheEngineStarted(since: startsBefore, "after the skip")
        XCTAssertTrue(isNear(85), "the clip plays from where the skip put it (\(filePosition ?? -1))")
    }

    /// During `.jumping`, `currentItem` already names part 2 while `AVQueuePlayer` still holds part 1's clip: the load is
    /// parked in the URL resolver, before it inserts its own. The skip is a fresh load of part 2 at 85, and nothing sounds
    /// until that load lands: not part 1's paused clip, not the chime.
    func test_aSkipForwardWhilePartTwoResolves_soundsNothingUntilPartTwoLandsAtTheSkip() async throws {
        try await playTheRun()
        await resolver.hold(Self.enclosure)             // part 1 is loaded; part 2's resolve will park
        cue.holds = true
        tickToTheEnd(of: Self.partOne)
        await waitUntil("the chime") { ultraRun.isJumping && cue.isHolding }
        await resolver.waitUntilHolding(Self.enclosure)
        XCTAssertEqual(audioManager.currentItem?.id, partTwoId, "precondition: the engine already names part 2")
        XCTAssertTrue(audioManager.testableIsLoadingNewEpisode, "precondition: its load has not inserted its clip yet")
        let startsBefore = audioManager.testableEngineStartCount

        playerManager.seekRelative(seconds: 15)

        XCTAssertFalse(audioManager.isPlaying, "the skip left part 1's clip playing, as uncurated audio")
        XCTAssertEqual(audioManager.testableEngineStartCount, startsBefore, "the skip started the engine before part 2 landed")
        XCTAssertFalse(cue.isHolding, "the skip cut the chime")
        // The resolver keeps ONE continuation per URL: the hold is released before the skip's own load can reach it, or that load
        // would overwrite the parked one.
        await resolver.release(Self.enclosure, keepHolding: false)

        await waitUntil("part 2 to play at 85") { ultraRun.status == .playing && isNear(85) }
        await waitUntilSettled()
        XCTAssertEqual(ultraRun.status, .playing, "the skip did not fail the run")
        XCTAssertEqual(audioManager.currentItem?.id, partTwoId)
        assertTheEngineStarted(since: startsBefore, "after the skip")
        XCTAssertTrue(isNear(85), "part 2 plays from the skip (\(filePosition ?? -1))")
    }

    /// `AudioManager.playEpisode` names the incoming item as current BEFORE its URL resolve (a HEAD of up to 5 s) and inserts its clip
    /// only after it, so a second press inside that window cannot seek anything: the engine's player still holds the outgoing part.
    /// The second press must instead build on where the first one is going: joined 35 is part 2 at 75, and 15 s more is joined
    /// 50, part 2 at 90. The run asks for that place as a fresh load, and the load it replaces does not decide where part 2 lands.
    func test_aSecondSkip_whileThePartsURLResolves_buildsOnTheFirstsTarget() async throws {
        try await playTheRun()
        await resolver.hold(Self.enclosure)             // part 1 is loaded; part 2's resolve will park
        audioManager.testableSetPlaybackState(position: 30, duration: 3600)    // 10 s before part 1's end (joined 20)

        playerManager.seekRelative(seconds: 15)                                 // joined 35: 5 s into part 2, file 75
        await resolver.waitUntilHolding(Self.enclosure)
        XCTAssertEqual(audioManager.currentItem?.id, partTwoId, "precondition: the engine already names part 2")
        XCTAssertTrue(audioManager.testableIsLoadingNewEpisode, "precondition: its load has not inserted its clip yet")
        XCTAssertEqual(loadedUrls.count, 2, "precondition: only the listener's episode and part 1 have an asset yet; part 2's waits on the resolve")

        playerManager.seekRelative(seconds: 15)                                 // joined 50: 20 s into part 2, file 90

        // The resolver keeps ONE continuation per URL, and the run's loads are chained, so the second press's load cannot reach
        // the resolver before the first one's resolve is let go. Releasing with `keepHolding: false` lets the first through and
        // leaves nothing held for the second, so no continuation is left parked.
        await resolver.release(Self.enclosure, keepHolding: false)

        await waitUntil("the run to settle on part 2") {
            ultraRun.status == .playing && audioManager.currentItem?.id == partTwoId && !audioManager.testableIsLoadingNewEpisode
        }
        await waitUntilSettled()
        XCTAssertEqual(ultraRun.status, .playing, "the second press did not fail the run")
        XCTAssertEqual(ultraRun.partIndex, 1)
        XCTAssertEqual(audioManager.currentItem?.id, partTwoId)
        XCTAssertTrue(isNear(90), "the second press is joined 35 + 15 = 50, which is 20 s into part 2; the load landed where the first press aimed (\(filePosition ?? -1))")
        XCTAssertEqual(loadedUrls.count, 4, "the second press is a fresh load of part 2, not a seek of the clip being replaced")
    }

    /// A skip that lands while the jump's own load is still in flight: part 2's clip is inserted and seeked, the jump has
    /// asked for Play and waits on the load. The skip is an accepted seek, so the engine standing at 85.5 when the load
    /// settles is where it may land; without that the landing check reads 85.5 against 70 and fails the run.
    func test_aSkipRightAfterAPartBegins_isWhereTheLoadMayLand_notABadLanding() async throws {
        try await playTheRun()
        let window = SeekWindow()
        seekWindow = window
        audioManager.testableSeekWindowHook = { await window.park() }   // part 2's load parks right after its seek
        let startsBefore = audioManager.testableEngineStartCount
        tickToTheEnd(of: Self.partOne)
        await waitUntil("the jump to ask for Play") { ultraRun.partIndex == 1 && ultraRun.status == .playing }
        await waitUntil("part 2's load to park in its seek window") { window.isParked }
        audioManager.testableSeekWindowHook = nil
        audioManager.testableSetPlaybackState(position: 70.5, duration: 3600)       // the engine's first tick

        playerManager.seekRelative(seconds: 15)                                       // 85.5: inside part 2
        await waitUntil("the skip to land on the real clip") { isNear(85.5) }
        audioManager.testableSetPlaybackState(position: 85.5, duration: 3600)       // the observer reports where it landed
        window.open()

        await waitUntil("the load to finish") { !audioManager.testableIsLoadingNewEpisode }
        await waitUntilSettled()
        XCTAssertEqual(ultraRun.status, .playing, "a skip right after the part began failed the run")
        XCTAssertEqual(audioManager.currentItem?.id, partTwoId)
        XCTAssertTrue(audioManager.isInSegmentSession)
        assertTheEngineStarted(since: startsBefore, "after the skip")
        XCTAssertTrue(isNear(85.5), "the clip plays from where the skip put it (\(filePosition ?? -1))")
    }

    // MARK: - What the rest of the app sees of a part

    /// A relaunch mid-run restores the listener's episode, never a part with no run around it.
    func test_persistableCurrentItem_midRun_isTheStash_notThePart() async throws {
        try await playTheRun()
        audioManager.testableSetPlaybackState(position: 25, duration: 3600)

        audioManager.persistQueueToDisk()

        _ = try await audioManager.flushQueuePersistence()
        let fixture = try XCTUnwrap(queueFixture)
        let store = QueueSnapshotStore(fileURL: fixture.fileURL, legacy: QueueLegacyState(capturing: fixture.defaults))
        let loaded = try await store.load()
        let snapshot = try XCTUnwrap(loaded)
        let saved = try XCTUnwrap(snapshot.currentItem)
        XCTAssertEqual(saved.id, Self.listenerId)
        XCTAssertEqual(saved.positionSeconds, Int(Self.listenerPlace))
        XCTAssertEqual(snapshot.position, Self.listenerPlace)
    }

    func test_theWatchQueuePayload_omitsAPart_whateverTheRun() async throws {
        try await playTheRun()
        // The run's own clip row sits in Up Next while its part plays: the watch gets neither the part nor the row.
        let clip = try XCTUnwrap(QueueClip(id: "ultra-topic:run-row", title: "The Topic", startSec: 10, endSec: 100,
                                           parts: nil, episodeGuid: Self.listenerId))
        audioManager.appendToQueue([QueueItem.clipRow(clip, source: source),
                                    QueueItem(id: "up-next", title: "Next", podcastTitle: "Pod",
                                              audioUrl: "https://example.com/up-next.mp3", artworkUrl: nil,
                                              durationSeconds: 1800, positionSeconds: 0,
                                              podcastUrl: "https://example.com/feed", pubDate: nil)])
        let service = WatchService.shared
        let previous = service.audioManager
        service.audioManager = audioManager
        defer { service.audioManager = previous }

        let ids = service.buildQueuePayload().compactMap { $0["id"] as? String }

        XCTAssertEqual(ids, ["up-next"], "a part must not be sent to the watch as the current episode, nor a clip row")
    }
}
