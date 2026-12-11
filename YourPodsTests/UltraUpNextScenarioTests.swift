import XCTest
import AVFoundation
import SwiftData
import os
@testable import YourPods

/// Clip rows in Up Next play through the driver on the REAL engine.
///
/// Everything is production except the doubles: a real `AudioManager` and `PlayerManager` over `AVQueuePlayer` and a silent WAV
/// on disk, the real run player and driver wired as `YourPodsApp` wires them (the driver held by the player manager, the router
/// holding it weakly), and a spy for the Pro server. The chime plays no sound and the announcer speaks to nobody.
///
/// The listener's episode A is loaded paused at 1234 s. Up Next is `[clip row, B]` unless a test says otherwise. A tapped clip row
/// parks A (the run player opens the session), a clip that plays to its end hands the done mark to the run player's finished-clip
/// hook (`doneMarks`, the same counter Mark Done records into), and what follows is the driver's: A goes back on top of Up Next
/// when an episode follows, and nothing is written about A or the part otherwise.
@MainActor
final class UltraUpNextScenarioTests: XCTestCase {

    // MARK: - Doubles

    /// Everything the spy was asked to write, in one value a test can compare before and after.
    private struct Writes: Equatable {
        var playbacks: [UpNextWriteSpy.Playback] = []
        var adds: [UpNextWriteSpy.Add] = []
        var clipDeletes: [UpNextWriteSpy.ClipDelete] = []
        var itemDeletes: [String] = []
        var queueSyncs = 0
        var actions: [String] = []
    }

    /// Records every write that reaches the Pro server's playback and queue endpoints.
    private actor UpNextWriteSpy: SyncClient {
        struct Playback: Equatable {
            let episodeUrl: String
            let positionSec: Double?
            let nowPlaying: Bool?
            let completed: Bool?
        }
        struct Add: Equatable {
            let episodeUrl: String
            let addToTop: Bool
        }
        struct ClipDelete: Equatable {
            let episodeUrl: String
            let clipId: String
        }

        private var writes = Writes()

        var supportsQueueSync: Bool { true }
        var supportsSettingsSync: Bool { false }
        var supportsPlaybackReconciliation: Bool { true }

        func snapshot() -> Writes { writes }

        /// The per-episode read a return to the top of Up Next makes before its `/queue/add`: the server holds no row for
        /// the episode, so the re-add goes out. Byte-identical to the `SyncClient` requirement, or the protocol's `nil` default
        /// binds instead and this answer stops being the spy's own.
        func getPlaybackState(episodeUrl: String) async throws -> ProPlaybackState? { nil }

        /// Actor messages are processed in order; awaiting this after the calls under test lets anything they already enqueued land
        /// first.
        func barrier() {}

        func syncPlayback(podcastUrl: String, episodeUrl: String, episodeGuid: String?, positionSec: Double?,
                          durationSec: Double?, nowPlaying: Bool?, completed: Bool?, deviceId: String?,
                          clientUpdatedAt: Date?, baseVersion: Int64?, metadata: PlaybackRowMetadata?) async throws -> ProPlaybackSyncResponse? {
            writes.playbacks.append(Playback(episodeUrl: episodeUrl, positionSec: positionSec, nowPlaying: nowPlaying, completed: completed))
            return nil
        }

        @discardableResult
        func addToQueue(item: QueueSyncItem, addToTop: Bool) async throws -> Int? {
            writes.adds.append(Add(episodeUrl: item.episodeUrl, addToTop: addToTop))
            return nil
        }

        func deleteQueueClip(episodeUrl: String, clipId: String) async throws {
            writes.clipDeletes.append(ClipDelete(episodeUrl: episodeUrl, clipId: clipId))
        }

        func deleteQueueItem(episodeUrl: String) async throws {
            writes.itemDeletes.append(episodeUrl)
        }

        func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
            writes.actions.append(contentsOf: actions.map { "action \($0.action) \($0.episode)" })
            return []
        }

        func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
            writes.queueSyncs += 1
            return QueueSyncResult(items: items, droppedItems: [], version: 1)
        }

        func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
        func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
            SubscriptionDelta(add: [], remove: [], timestamp: 0)
        }
        func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
        func getQueue() async throws -> [QueueSyncItem] { [] }
    }

    /// The chime plays no sound and ends at once.
    @MainActor
    private final class TestCue: UltraCuePlaying {
        func playCue() async {}
        func stopCue() {}
    }

    /// Speaks to nobody and returns at once.
    @MainActor
    private final class TestAnnouncer: UltraJumpAnnouncing {
        func announce(_ text: String, limit: Duration) async {}
    }

    /// Counts the background-task leases the engine's advance seam (`queueTransitionProtection`) hands out and gets back.
    private final class Lease: @unchecked Sendable {
        // Concurrency-safety: `counts` is only touched under `lock`.
        private let lock = OSAllocatedUnfairLock(initialState: (begun: 0, ended: 0))
        func acquire(_ name: String) -> (@Sendable () -> Void)? {
            lock.withLock { $0.begun += 1 }
            return { [self] in lock.withLock { $0.ended += 1 } }
        }
        /// Leases begun and not yet ended.
        var open: Int { lock.withLock { $0.begun - $0.ended } }
        var begun: Int { lock.withLock { $0.begun } }
    }

    /// The app's auto-advance gate while DriftOff is armed (`YourPodsApp`): the first ask vetoes and cancels DriftOff, so every
    /// later ask lets playback go on. Counts the asks.
    private final class DriftOffGate {
        private(set) var armed = true
        private(set) var asks = 0

        /// The `shouldAutoAdvanceToNextEpisode` answer: false vetoes.
        func ask() -> Bool {
            asks += 1
            guard armed else { return true }
            armed = false
            return false
        }
    }

    /// No real audio session: activating the shared one would outlive the test and leak into every later class.
    private struct NoopSession: AudioSessionActivating { func activate() async {} }

    /// What the app's closures would record, in reference type so the closures built before the rig exists can reach it.
    @MainActor
    private final class Log {
        var ultraEnabled = true
        /// Every address `playEpisode` asked an asset for, in order.
        var loadedUrls: [String] = []
        /// The run player's finished-clip hook and Mark Done (`PlayerManager.markClipDone`) both record here.
        var doneMarks: [String] = []
        var completed: [String] = []
        var announcements: [String] = []
        /// The episodes handed over through the leave hook (`onItemWillChange`), the one a switch to another episode runs.
        var leaves: [String] = []
    }

    // MARK: - Fixtures

    private static let listenerId = "listener-ep"
    private static let listenerUrl = "https://cdn.example.com/listener.mp3"
    private static let bId = "ep-b"
    private static let bUrl = "https://cdn.example.com/b.mp3"
    private static let cId = "ep-c"
    private static let cUrl = "https://cdn.example.com/c.mp3"
    private static let feed = "https://feed.example.com/rss"
    /// Carries a tracker prefix and a tracking parameter: P3 would rewrite it, and a part must not.
    private static let clipSourceUrl = "https://dts.podtrac.com/redirect.mp3/cdn.example.com/ep.mp3?utm_source=feed&awEpisodeId=7"
    private static let momentId = "ultra-moment:m1"
    private static let topicId = "ultra-topic:t1"
    private static let cannotPlay = "This clip can't play here"
    private let profileId = "test-ultra-up-next-scenario"

    private func clipSource() -> UltraRunSource {
        UltraRunSource(episodeGuid: "clip-source", podcastUrl: Self.feed, audioUrl: Self.clipSourceUrl,
                       episodeTitle: "The Episode", podcastTitle: "The Show", artworkUrl: nil, durationSeconds: 3600)
    }

    /// A moment at 10-40 s of the source episode.
    private func momentRow(_ id: String = UltraUpNextScenarioTests.momentId) throws -> QueueItem {
        let clip = try XCTUnwrap(QueueClip(id: id, title: "A moment", startSec: 10, endSec: 40, parts: nil, episodeGuid: "clip-source"))
        return QueueItem.clipRow(clip, source: clipSource())
    }

    private static let topicParts = [UltraPart(startSec: 10, endSec: 40), UltraPart(startSec: 70, endSec: 100)]

    /// A two-part topic (10-40 s, 70-100 s).
    private func topicRow() throws -> QueueItem {
        let parts = Self.topicParts.map { QueueClipPart(startSec: $0.startSec, endSec: $0.endSec) }
        let clip = try XCTUnwrap(QueueClip(id: Self.topicId, title: "A topic", startSec: 10, endSec: 100, parts: parts, episodeGuid: "clip-source"))
        return QueueItem.clipRow(clip, source: clipSource())
    }

    /// A clip row that cannot become a run (its range reads 0...0, as a pulled clip with a missing range does).
    private func unplayableRow(_ id: String = "ultra-moment:broken") throws -> QueueItem {
        let clip = try XCTUnwrap(QueueClip(id: id, title: "Broken", startSec: 0, endSec: 0, parts: nil, episodeGuid: "clip-source"))
        return QueueItem.clipRow(clip, source: clipSource())
    }

    private func episode(_ id: String, url: String, position: Int = 0, duration: Int = 3600) -> QueueItem {
        QueueItem(id: id, title: "Episode \(id)", podcastTitle: "Pod", audioUrl: url, artworkUrl: nil, durationSeconds: duration,
                  positionSeconds: position, podcastUrl: Self.feed, pubDate: nil, privacyMode: true)
    }

    private var listener: QueueItem {
        episode(Self.listenerId, url: Self.listenerUrl, position: 0)
    }

    private func partId(_ clipId: String, _ number: Int = 1) -> String { "\(clipId)#\(number)" }

    // MARK: - The rig

    /// A real engine pair, the run player and the driver, built the way `YourPodsApp` builds them.
    @MainActor
    private final class Rig {
        let log: Log
        let spy = UpNextWriteSpy()
        let audio: AudioManager
        let player: PlayerManager
        let ultraRun: UltraRunPlayer
        let driver: UltraUpNextDriver
        let defaults: UserDefaults
        let suite: String
        var queueFile: URL { tempDir.appendingPathComponent("queue-v1.json") }
        /// Holds a URL's resolution open, so a test can stand inside an episode's load.
        let resolver = GatedURLResolver()
        /// The background-task leases of every advance, through the engine's own seam.
        let lease = Lease()
        private var isShutDown = false
        private let container: ModelContainer
        private let podcastManager: PodcastManager
        private let mainFile: PlayableAudioFixture
        private let listenerFile: PlayableAudioFixture
        private let tempDir: URL

        /// - Parameters:
        ///   - restoredListener: A, restored from disk as a relaunch does (nothing loaded, nothing observed this launch).
        ///   - listenerSeconds: how long A's audio runs, for a test that lets A play out.
        ///   - blockQueueWrites: the account may not write the server queue (a Sync-tier account).
        init(restoredListener: QueueItem? = nil, listenerSeconds: Int = 120, blockQueueWrites: Bool = false) throws {
            let log = Log()
            self.log = log
            suite = "UltraUpNextScenarioTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            self.defaults = defaults
            if let restoredListener {
                defaults.set(try JSONEncoder().encode(restoredListener), forKey: "savedCurrentItem")
                defaults.set(Double(restoredListener.positionSeconds), forKey: "savedCurrentPosition")
                defaults.set(Date(timeIntervalSince1970: 1_000), forKey: "savedPlaybackEventTime")
            }
            tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ultra-up-next-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            mainFile = try PlayableAudioFixture(seconds: 120, sampleRate: 8_000)
            listenerFile = try PlayableAudioFixture(seconds: listenerSeconds, sampleRate: 8_000)
            container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            podcastManager = PodcastManager(modelContext: container.mainContext)

            let lease = lease
            audio = AudioManager(urlResolver: resolver, sessionActivator: NoopSession(), queueDefaults: defaults,
                                 queueSnapshotStore: QueueSnapshotStore(fileURL: tempDir.appendingPathComponent("queue-v1.json"),
                                                                        legacy: QueueLegacyState(capturing: defaults)),
                                 queueTransitionProtection: { lease.acquire($0) })
            player = PlayerManager(audioManager: audio)
            player.podcastManager = podcastManager
            player.playbackBaselines = PlaybackBaselineStore(fileURL: tempDir.appendingPathComponent("baselines.json"))
            if blockQueueWrites {
                let settings = SettingsManager()
                settings.proSettingsReadGated = true
                player.settingsManager = settings
            }
            let mainUrl = mainFile.url, listenerUrl = listenerFile.url
            audio.assetFactory = { url, _ in
                log.loadedUrls.append(url.absoluteString)
                return AVURLAsset(url: url.absoluteString == UltraUpNextScenarioTests.listenerUrl ? listenerUrl : mainUrl)
            }
            let original = audio.onEpisodeCompleted
            audio.onEpisodeCompleted = { item in
                log.completed.append(item.id)
                original?(item)
            }
            let originalLeave = audio.onItemWillChange
            audio.onItemWillChange = { item in
                log.leaves.append(item.id)
                originalLeave?(item)
            }

            ultraRun = UltraRunPlayer(
                engine: player, cue: TestCue(), announcer: TestAnnouncer(),
                settings: { UltraRunSettings(jumpNote: true, jumpSound: true, nextLeavesTopic: false) },
                resumeListener: { [weak player] in player?.play() },
                currentItemId: { [weak audio] in audio?.currentItem?.id },
                localFile: { _ in nil },
                account: { "listener@example.com" },
                onFinished: { run, _ in log.doneMarks.append(run.clipId) },
                sleep: { _ in },
                protectLoad: { [weak audio] in audio?.advanceProtection(name: $0) })
            player.ultraRun = ultraRun
            player.ultraIsEnabled = { [weak log] in log?.ultraEnabled ?? false }
            player.markClipDone = { [weak log] clipId in log?.doneMarks.append(clipId) }
            player.accessibilityAnnouncer = { [weak log] text in log?.announcements.append(text) }

            // Exactly what YourPodsApp does after the run player is built.
            driver = UltraUpNextDriver(host: player, runner: ultraRun)
            player.upNextDriver = driver
            audio.clipRowRouter = { [weak driver] row, entry in driver?.enter(row, entry) }
        }

        /// A, loaded through the production path. The spy joins AFTER it loads, so nothing the load sends is counted.
        func loadListener(autoPlay: Bool = false, durationSeconds: Int = 3600) async {
            let item = QueueItem(id: UltraUpNextScenarioTests.listenerId, title: "Listener", podcastTitle: "Show",
                                 audioUrl: UltraUpNextScenarioTests.listenerUrl, artworkUrl: nil, durationSeconds: durationSeconds,
                                 positionSeconds: 0, podcastUrl: UltraUpNextScenarioTests.feed, pubDate: nil, privacyMode: true)
            await audio.playEpisode(item, autoPlay: autoPlay)
            await drain()
            await attachSpy()
            if !autoPlay { pinListenerPlace() }
        }

        /// A paused at 1234 s, a place the listener heard. The engine's own clock callbacks can still land after a test sets the
        /// place (they report the real player's 0), so the place is pinned again at the instant of a tap, with no suspension
        /// between the pin and the engine reading it. Heard, because the load left a playhead nobody had heard, and a place nobody
        /// heard is never pushed; not a seek, which would move the stamp the rows read.
        private var pinsListener = false

        /// Where A is pinned. A test that needs A past its completion point sets it before `loadListener()`.
        var listenerPlace: TimeInterval = 1234

        func pinListenerPlace() {
            pinsListener = true
            audio.testableSetPlaybackState(position: listenerPlace, duration: 3600)
            audio.setPositionAwaitsObservationForTest(false)
        }

        /// The login sync `setSyncClient` starts is not under test (and would reconcile): cancelled before its body runs.
        func attachSpy() async {
            player.setSyncClient(spy, deviceId: "test-device")
            player.cancelInFlightPlaybackSync()
            await drain()
        }

        /// The listener taps a row, the way every list does.
        func tap(_ row: QueueItem) async {
            if pinsListener, audio.currentItem?.id == UltraUpNextScenarioTests.listenerId { pinListenerPlace() }
            await audio.playEpisode(row, initialPosition: TimeInterval(row.positionSeconds), preserveCurrent: true)
        }

        /// The playhead of the part reaches its end, the way the observer reports it.
        func tickToTheEnd(of part: UltraPart) {
            audio.testableSetPlaybackState(position: Double(part.endSec) - 0.4, duration: 3600)
            audio.testablePlayerTick(Double(part.endSec))
        }

        func settle() async {
            for _ in 0..<60 { await Task.yield() }
        }

        /// Lets anything the calls under test already sent reach the spy.
        func drain() async {
            for _ in 0..<20 { await Task.yield() }
            await spy.barrier()
            for _ in 0..<20 { await Task.yield() }
            await spy.barrier()
        }

        /// Idempotent: a test may shut a rig down early, and the teardown block (`makeRig`) runs it again.
        func shutdown() async {
            guard !isShutDown else { return }
            isShutDown = true
            ultraRun.stop(resume: false)
            audio.stop()
            player.cancelInFlightPlaybackSync()
            defaults.removePersistentDomain(forName: suite)
            mainFile.cleanUp()
            listenerFile.cleanUp()
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    override func setUp() async throws {
        try await super.setUp()
        clearDefaults()
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
    }

    override func tearDown() async throws {
        clearDefaults()
        try await super.tearDown()
    }

    private func clearDefaults() {
        clearAudioPersistenceDefaults()
        for key in ["activeProfileId", "pendingPlaylistPositions", "proSettingsReadGated", "proQueueSyncCompleted"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Helpers

    /// A rig that is shut down when the test ends, however it ends: a thrown `XCTUnwrap` must not leak the engine, the defaults
    /// suite or the temp directory into later classes.
    private func makeRig(restoredListener: QueueItem? = nil, listenerSeconds: Int = 120, blockQueueWrites: Bool = false) async throws -> Rig {
        let rig = try Rig(restoredListener: restoredListener, listenerSeconds: listenerSeconds, blockQueueWrites: blockQueueWrites)
        addTeardownBlock { @MainActor in await rig.shutdown() }
        try await rig.audio.awaitQueueRestoration()
        return rig
    }

    /// Polls the main actor until `condition` holds, with a wall-clock limit for the real engine. Never sleeps.
    private func waitUntil(_ what: String, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) && Date() < deadline { await Task.yield() }
        if !(await condition()) { XCTFail("timed out waiting for \(what)", file: file, line: line) }
    }

    /// The row is playing: the run is on its first part and the engine holds it.
    private func waitUntilClipPlays(_ rig: Rig, _ clipId: String, file: StaticString = #filePath, line: UInt = #line) async {
        await waitUntil("the clip to play", file: file, line: line) {
            rig.ultraRun.status == .playing && rig.audio.currentItem?.id == partId(clipId)
        }
    }

    /// B is the episode that plays: loaded, intending to play, the load over.
    private func waitUntilEpisodePlays(_ rig: Rig, _ id: String, file: StaticString = #filePath, line: UInt = #line) async {
        await waitUntil("\(id) to play", file: file, line: line) {
            rig.audio.currentItem?.id == id && rig.audio.intendsPlayback && !rig.audio.testableIsLoadingNewEpisode
        }
    }

    /// Nothing is left of the session: the engine, the run and the driver are idle.
    private func assertNoSessionLeft(_ rig: Rig, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(rig.audio.isInSegmentSession, "\(what): the engine's session is still open", file: file, line: line)
        XCTAssertEqual(rig.ultraRun.status, .idle, "\(what): the run player is not idle", file: file, line: line)
        XCTAssertNil(rig.driver.playingRowId, "\(what): the driver still names a playing row", file: file, line: line)
        XCTAssertNil(rig.driver.parked, "\(what): the driver still holds A", file: file, line: line)
        XCTAssertTrue(rig.driver.failedRowIds.isEmpty, "\(what): the failed set outlived the session", file: file, line: line)
        XCTAssertFalse(rig.audio.testableIsAdvancingQueue, "\(what): the queue transition latch is stuck", file: file, line: line)
        XCTAssertNotEqual(rig.audio.currentItem?.isClipRow, true, "\(what): a clip row became the current item", file: file, line: line)
    }

    /// A's pushes, from the spy.
    private func playbacks(_ rig: Rig, of url: String) async -> [UpNextWriteSpy.Playback] {
        await rig.spy.snapshot().playbacks.filter { $0.episodeUrl == url }
    }

    // MARK: - The scenarios

    /// A tapped clip over a half-played A, followed by an episode: A goes back on top of Up Next with one `/queue/add` (to the top)
    /// and one not-now-playing push at A's own place, and the clip's done mark is recorded exactly once (the run player hands it
    /// over; the driver's drop must not mark it a second time).
    func test_Scenario_tappedOverAHalfPlayedEpisode_runsIntoAnEpisode_returnsAOnTop() async throws {
        let rig = try await makeRig()
        let clip = try momentRow()
        await rig.loadListener()
        rig.audio.replaceQueue([clip, episode(Self.bId, url: Self.bUrl)])

        await rig.tap(clip)
        await waitUntilClipPlays(rig, Self.momentId)
        XCTAssertEqual(rig.audio.segmentSession?.item?.id, Self.listenerId, "precondition: A is set aside")
        XCTAssertTrue(rig.audio.playbackObservedThisLaunch, "precondition: A's place was observed in this launch")

        rig.tickToTheEnd(of: UltraPart(startSec: 10, endSec: 40))
        await waitUntilEpisodePlays(rig, Self.bId)
        await waitUntil("A's not-now-playing push") { await !playbacks(rig, of: Self.listenerUrl).isEmpty }
        await rig.drain()

        XCTAssertEqual(rig.audio.queue.map(\.id), [Self.listenerId], "A is back on top, the clip row is gone, B is playing")
        XCTAssertEqual(rig.audio.queue.first?.positionSeconds, 1234, "A comes back at the place it was set aside")
        let writes = await rig.spy.snapshot()
        XCTAssertEqual(writes.adds, [.init(episodeUrl: Self.listenerUrl, addToTop: true)], "one /queue/add, to the top")
        XCTAssertEqual(writes.playbacks.filter { $0.episodeUrl == Self.listenerUrl },
                       [.init(episodeUrl: Self.listenerUrl, positionSec: 1234, nowPlaying: false, completed: nil)],
                       "A is pushed once, not playing, at its own place, naming no completed (a stop that is not a finish)")
        XCTAssertTrue(writes.playbacks.contains { $0.episodeUrl == Self.bUrl && $0.nowPlaying == true },
                      "B's own now-playing push still goes out")
        XCTAssertEqual(writes.clipDeletes, [], "a finished clip is removed by the done mark, not a DELETE")
        XCTAssertEqual(writes.itemDeletes, [])
        XCTAssertEqual(writes.queueSyncs, 0)
        XCTAssertEqual(rig.log.doneMarks, [Self.momentId], "the done mark is recorded exactly once")
        XCTAssertEqual(rig.log.leaves, [], "a tapped clip sets A aside; A is not handed over like an episode that was left")
        assertNoSessionLeft(rig, "after B started")
        await rig.shutdown()
    }

    /// The same tap over an A that was past its completion point (3500 of 3600 s, past the 3420 s the
    /// default 60 s remaining leaves): when the clip hands over to B, A is finished instead of returned. It is never put back on
    /// top of Up Next, nothing is re-added (`/queue/add` would un-complete it), no position goes out for it, and `DELETE /queue`
    /// takes its row. The engine's own leave hook completes nothing a second time.
    func test_Scenario_tappedOverAFinishedEpisode_runsIntoAnEpisode_finishesA_andNeverReturnsIt() async throws {
        let rig = try await makeRig()
        let clip = try momentRow()
        rig.listenerPlace = 3500
        await rig.loadListener()
        rig.audio.replaceQueue([clip, episode(Self.bId, url: Self.bUrl)])

        await rig.tap(clip)
        await waitUntilClipPlays(rig, Self.momentId)
        XCTAssertEqual(rig.audio.segmentSession?.item?.id, Self.listenerId, "precondition: A is set aside")
        XCTAssertEqual(rig.audio.segmentSession?.parkedCompletion, .due, "precondition: A was past its completion point")

        rig.tickToTheEnd(of: UltraPart(startSec: 10, endSec: 40))
        await waitUntilEpisodePlays(rig, Self.bId)
        await rig.drain()

        XCTAssertEqual(rig.audio.queue.map(\.id), [], "A is not back on top: the clip row is gone and B is playing")
        let writes = await rig.spy.snapshot()
        XCTAssertEqual(writes.itemDeletes, [Self.listenerUrl], "DELETE /queue takes A's row")
        XCTAssertEqual(writes.adds, [], "no /queue/add: it would un-complete A on every device")
        let aPushes = await playbacks(rig, of: Self.listenerUrl)
        XCTAssertEqual(aPushes, [], "no playback push for A: its completion goes through the outbox")
        XCTAssertEqual(rig.log.doneMarks, [Self.momentId], "the done mark is recorded exactly once")
        XCTAssertEqual(rig.log.completed, [], "the engine completes nothing at the hand-over: the host route did")
        assertNoSessionLeft(rig, "after B started")
        await rig.shutdown()
    }

    /// The clip is the last row: when it ends, A is restored paused where it was set aside, and nothing is written about A.
    func test_Scenario_tappedThenNothing_restoresAPaused_andPushesNothing() async throws {
        let rig = try await makeRig()
        let clip = try momentRow()
        await rig.loadListener()
        rig.audio.replaceQueue([clip])
        let before = await rig.spy.snapshot()

        await rig.tap(clip)
        await waitUntilClipPlays(rig, Self.momentId)
        rig.tickToTheEnd(of: UltraPart(startSec: 10, endSec: 40))
        await waitUntil("the session to end") { !rig.audio.isInSegmentSession && rig.audio.currentItem?.id == Self.listenerId }
        await rig.drain()

        XCTAssertEqual(rig.audio.currentItem?.id, Self.listenerId)
        XCTAssertEqual(rig.audio.currentPosition, 1234, "A is back at the place it was set aside")
        XCTAssertFalse(rig.audio.isPlaying)
        XCTAssertFalse(rig.audio.intendsPlayback, "and paused")
        XCTAssertEqual(rig.audio.queue.map(\.id), [], "the finished clip's row is gone and A is not in Up Next")
        let after = await rig.spy.snapshot()
        XCTAssertEqual(after, before, "nothing was written about A or the clip")
        XCTAssertEqual(rig.log.doneMarks, [Self.momentId], "the done mark is recorded exactly once")
        assertNoSessionLeft(rig, "after the clip")
        await rig.shutdown()
    }

    /// When the episode set aside by a tapped clip was playing, ending the last clip restores and resumes it through the
    /// ordinary episode playback path. A that was paused before the clip remains paused (covered above).
    func test_Scenario_tappedThenNothing_resumesAThatWasPlaying() async throws {
        let rig = try await makeRig()
        let clip = try momentRow()
        await rig.loadListener(autoPlay: true)
        rig.audio.testableSetPlaybackState(position: 1234, duration: 3600)
        rig.audio.replaceQueue([clip])
        rig.log.loadedUrls = []

        await rig.tap(clip)
        await waitUntilClipPlays(rig, Self.momentId)
        rig.tickToTheEnd(of: UltraPart(startSec: 10, endSec: 40))
        await waitUntilEpisodePlays(rig, Self.listenerId)
        await rig.drain()

        XCTAssertEqual(rig.audio.currentItem?.id, Self.listenerId)
        XCTAssertEqual(rig.audio.currentPosition, 1234)
        XCTAssertTrue(rig.audio.intendsPlayback, "A resumes at the place where it was set aside")
        XCTAssertEqual(rig.audio.queue.map(\.id), [], "the completed clip row is gone")
        XCTAssertEqual(rig.log.doneMarks, [Self.momentId], "the clip is marked done exactly once")
        XCTAssertEqual(rig.log.loadedUrls, [Self.clipSourceUrl, Self.listenerUrl], "A cold-loads once through ordinary episode playback")
        XCTAssertEqual(rig.log.completed, [], "resuming A does not complete an episode")
        assertNoSessionLeft(rig, "after the final clip resumed A")
        await rig.shutdown()
    }

    /// DriftOff is armed while A plays, then the listener taps a clip. The clip is what DriftOff stops after: at its
    /// natural end the app's auto-advance gate vetoes (and cancels DriftOff, so it is consumed once), A comes back paused at the
    /// place it was set aside, and nothing else plays: not B, and not A, which was playing and would otherwise be resumed.
    func test_Scenario_driftOffArmedBeforeATappedClip_stopsAtTheClipsEnd_restoresAPaused_andPlaysNothingElse() async throws {
        let rig = try await makeRig()
        let clip = try momentRow()
        let gate = DriftOffGate()
        rig.audio.shouldAutoAdvanceToNextEpisode = { gate.ask() }
        await rig.loadListener(autoPlay: true)
        rig.audio.testableSetPlaybackState(position: 1234, duration: 3600)
        rig.audio.replaceQueue([clip, episode(Self.bId, url: Self.bUrl)])
        rig.log.loadedUrls = []

        await rig.tap(clip)
        await waitUntilClipPlays(rig, Self.momentId)
        XCTAssertEqual(rig.audio.segmentSession?.item?.id, Self.listenerId, "precondition: A is set aside")
        XCTAssertEqual(gate.asks, 0, "precondition: nothing has asked the gate yet")

        rig.tickToTheEnd(of: UltraPart(startSec: 10, endSec: 40))
        await waitUntil("the session to end with A restored") {
            !rig.audio.isInSegmentSession && rig.audio.currentItem?.id == Self.listenerId
        }
        await rig.settle()

        XCTAssertEqual(rig.audio.currentItem?.id, Self.listenerId, "A is back in the player")
        XCTAssertEqual(rig.audio.currentPosition, 1234, "at the place it was set aside")
        XCTAssertFalse(rig.audio.isPlaying, "nothing plays")
        XCTAssertFalse(rig.audio.intendsPlayback, "and nothing is meant to: A is not resumed over DriftOff")
        XCTAssertEqual(rig.audio.queue.map(\.id), [Self.bId], "the finished clip's row is gone, B is still queued")
        XCTAssertFalse(rig.log.loadedUrls.contains(Self.bUrl), "B was never loaded: \(rig.log.loadedUrls)")
        XCTAssertEqual(rig.log.doneMarks, [Self.momentId], "the clip is still marked done, once")
        XCTAssertEqual(gate.asks, 1, "the gate was asked once, at the clip's end")
        XCTAssertFalse(gate.armed, "and asking consumed DriftOff")
        assertNoSessionLeft(rig, "after DriftOff stopped the clip run")
        await rig.shutdown()
    }

    /// Playback intent survives a successful clip-to-clip transition and resumes A only after the last clip ends.
    func test_Scenario_twoClipsThenNothing_resumesAOnce() async throws {
        let rig = try await makeRig()
        let first = try momentRow()
        let second = try momentRow("ultra-moment:second")
        await rig.loadListener(autoPlay: true)
        rig.audio.testableSetPlaybackState(position: 1234, duration: 3600)
        rig.audio.replaceQueue([first, second])
        rig.log.loadedUrls = []

        await rig.tap(first)
        await waitUntilClipPlays(rig, Self.momentId)
        rig.tickToTheEnd(of: UltraPart(startSec: 10, endSec: 40))
        await waitUntilClipPlays(rig, "ultra-moment:second")
        rig.tickToTheEnd(of: UltraPart(startSec: 10, endSec: 40))
        await waitUntilEpisodePlays(rig, Self.listenerId)
        await rig.drain()

        XCTAssertEqual(rig.audio.currentPosition, 1234)
        XCTAssertEqual(rig.audio.queue.map(\.id), [])
        XCTAssertEqual(rig.log.loadedUrls, [Self.clipSourceUrl, Self.clipSourceUrl, Self.listenerUrl], "both clips play before A resumes")
        XCTAssertEqual(rig.log.doneMarks, [Self.momentId, second.id], "each completed clip is marked once")
        XCTAssertEqual(rig.log.completed, [], "resuming A does not complete an episode")
        assertNoSessionLeft(rig, "after two clips resumed A")
        await rig.shutdown()
    }

    /// Next leaves a clip without a done mark: its row is removed by clip id with exactly one DELETE, never the episode's.
    func test_Scenario_next_removesTheRowWithOneClipDelete_andNoDoneMark() async throws {
        let rig = try await makeRig()
        let clip = try momentRow()
        await rig.loadListener()
        rig.audio.replaceQueue([clip, episode(Self.bId, url: Self.bUrl)])

        await rig.tap(clip)
        await waitUntilClipPlays(rig, Self.momentId)
        rig.audio.skipToNext(intent: .byPosition)
        await waitUntilEpisodePlays(rig, Self.bId)
        await waitUntil("the clip's DELETE") { await !rig.spy.snapshot().clipDeletes.isEmpty }
        await rig.drain()

        let writes = await rig.spy.snapshot()
        XCTAssertEqual(writes.clipDeletes, [.init(episodeUrl: Self.clipSourceUrl, clipId: Self.momentId)], "one DELETE, by clip id")
        XCTAssertEqual(writes.itemDeletes, [], "never the episode's own row")
        XCTAssertEqual(rig.log.doneMarks, [], "Next is not a finish")
        XCTAssertEqual(rig.audio.queue.map(\.id), [Self.listenerId], "the row is gone and A is back on top")
        assertNoSessionLeft(rig, "after Next")
        await rig.shutdown()
    }

    /// Next on the only clip exhausts Up Next and restores A using the same resume rule as Stop and a finished last clip.
    func test_Scenario_nextOnLastClip_resumesPreviouslyPlayingA() async throws {
        let rig = try await makeRig()
        let clip = try momentRow()
        await rig.loadListener(autoPlay: true)
        rig.audio.testableSetPlaybackState(position: 1234, duration: 3600)
        rig.audio.replaceQueue([clip])
        rig.log.loadedUrls = []

        await rig.tap(clip)
        await waitUntilClipPlays(rig, Self.momentId)
        rig.audio.skipToNext(intent: .byPosition)
        await waitUntilEpisodePlays(rig, Self.listenerId)
        await waitUntil("the clip row DELETE") { await !rig.spy.snapshot().clipDeletes.isEmpty }
        await rig.drain()

        XCTAssertEqual(rig.audio.currentPosition, 1234)
        XCTAssertEqual(rig.audio.queue.map(\.id), [], "Next removes the clip row")
        XCTAssertEqual(rig.log.loadedUrls, [Self.clipSourceUrl, Self.listenerUrl], "A resumes once")
        let writes = await rig.spy.snapshot()
        XCTAssertEqual(writes.clipDeletes, [.init(episodeUrl: Self.clipSourceUrl, clipId: Self.momentId)])
        XCTAssertEqual(rig.log.doneMarks, [], "Next does not mark the clip done")
        XCTAssertEqual(rig.log.completed, [], "resuming A does not complete an episode")
        assertNoSessionLeft(rig, "after Next resumed A")
        await rig.shutdown()
    }

    /// The isolation pins of `UltraRunIsolationTests`, for a run that came from Up Next: a topic played through both parts writes
    /// nothing about the episode, records no listening, completes nothing, queues no episode action, and loads the enclosure byte
    /// for byte.
    func test_Scenario_aClipRun_writesNothingAboutTheEpisode() async throws {
        let rig = try await makeRig()
        let topic = try topicRow()
        await rig.loadListener()
        rig.audio.replaceQueue([topic])
        let writesBefore = await rig.spy.snapshot()
        let actionsBefore = rig.player.podcastManager.map { $0.episodeActionSync.outbox.count + $0.actionMap.count }
        let statsBefore = await rig.player.statsBuffer.pending.count
        rig.log.loadedUrls = []

        await rig.tap(topic)
        await waitUntilClipPlays(rig, Self.topicId)
        rig.tickToTheEnd(of: Self.topicParts[0])
        await waitUntil("part 2 to play") { rig.ultraRun.partIndex == 1 && rig.ultraRun.status == .playing }
        await waitUntil("the jump's load to finish") { !rig.audio.testableIsLoadingNewEpisode }
        // The jump sets `.playing` BEFORE it checks where the load landed; a tick put on the playhead first would read as a bad landing.
        await rig.settle()
        XCTAssertEqual(rig.audio.currentItem?.id, partId(Self.topicId, 2))
        rig.tickToTheEnd(of: Self.topicParts[1])
        await waitUntil("the session to end") { !rig.audio.isInSegmentSession && rig.audio.currentItem?.id == Self.listenerId }
        await rig.drain()

        let writesAfter = await rig.spy.snapshot()
        XCTAssertEqual(writesAfter, writesBefore, "a clip run reached /playback/sync, the queue endpoints or the action upload")
        let actionsAfter = rig.player.podcastManager.map { $0.episodeActionSync.outbox.count + $0.actionMap.count }
        XCTAssertEqual(actionsAfter, actionsBefore, "a clip run queued an episode action")
        let statsAfter = await rig.player.statsBuffer.pending.count
        XCTAssertEqual(statsAfter, statsBefore, "a clip run was recorded as listening or skipping")
        XCTAssertEqual(rig.log.completed, [], "reaching a part's end completed an episode")
        XCTAssertEqual(rig.log.loadedUrls, [Self.clipSourceUrl, Self.clipSourceUrl],
                       "each part loads the enclosure byte for byte, tracker prefix and parameters included")
        XCTAssertEqual(rig.audio.queue.map(\.id), [], "a part leaked into Up Next, or the topic's row stayed")
        XCTAssertEqual(rig.log.doneMarks, [Self.topicId])
        assertNoSessionLeft(rig, "after the topic")
        await rig.shutdown()
    }

    /// The run's own Stop (the banner's, `UltraRunPlayer.stop()`) ends the session and restores A paused: the row stays in Up
    /// Next, no done mark, nothing is written, and nothing starts playing afterwards.
    func test_Scenario_stop_restoresAPaused_rowStays_nothingPushed() async throws {
        let rig = try await makeRig()
        let clip = try momentRow()
        let b = episode(Self.bId, url: Self.bUrl)
        await rig.loadListener()
        rig.audio.replaceQueue([clip, b])
        let before = await rig.spy.snapshot()

        await rig.tap(clip)
        await waitUntilClipPlays(rig, Self.momentId)
        rig.ultraRun.stop()
        await rig.drain()

        XCTAssertEqual(rig.audio.currentItem?.id, Self.listenerId, "A is restored")
        XCTAssertEqual(rig.audio.currentPosition, 1234)
        XCTAssertFalse(rig.audio.isPlaying)
        XCTAssertFalse(rig.audio.intendsPlayback)
        XCTAssertEqual(rig.audio.queue.map(\.id), [Self.momentId, Self.bId], "the row stays in Up Next")
        let after = await rig.spy.snapshot()
        XCTAssertEqual(after, before, "stopping a clip wrote something")
        XCTAssertEqual(rig.log.doneMarks, [], "a stopped clip is not a finished one")
        XCTAssertNil(rig.audio.testablePlayerItemUrl, "the engine holds no item: A is restored unloaded, and nothing else loaded")
        XCTAssertFalse(rig.audio.testableIsLoadingNewEpisode, "no load is in flight")
        assertNoSessionLeft(rig, "after Stop")
        await rig.shutdown()
    }

    /// The run's own Stop restores and resumes A only when it was playing before the clip; the unfinished row remains in
    /// Up Next. An intent's stop never resumes A (below).
    func test_Scenario_stop_resumesAThatWasPlaying_andLeavesClipRow() async throws {
        let rig = try await makeRig()
        let clip = try momentRow()
        await rig.loadListener(autoPlay: true)
        rig.audio.testableSetPlaybackState(position: 1234, duration: 3600)
        rig.audio.replaceQueue([clip])
        rig.log.loadedUrls = []

        await rig.tap(clip)
        await waitUntilClipPlays(rig, Self.momentId)
        rig.ultraRun.stop()
        await waitUntilEpisodePlays(rig, Self.listenerId)
        await rig.drain()

        XCTAssertEqual(rig.audio.currentItem?.id, Self.listenerId)
        XCTAssertEqual(rig.audio.currentPosition, 1234)
        XCTAssertTrue(rig.audio.intendsPlayback, "A resumes at the place where it was set aside")
        XCTAssertEqual(rig.audio.queue.map(\.id), [Self.momentId], "Stop leaves the unfinished clip row in Up Next")
        XCTAssertEqual(rig.log.loadedUrls, [Self.clipSourceUrl, Self.listenerUrl], "A cold-loads once through ordinary episode playback")
        XCTAssertEqual(rig.log.doneMarks, [], "Stop does not mark the clip done")
        XCTAssertEqual(rig.log.completed, [], "resuming A does not complete an episode")
        assertNoSessionLeft(rig, "after Stop resumed A")
        await rig.shutdown()
    }

    /// Siri or Shortcuts "stop" during a tapped clip over a playing A (`PlayerManager.stopPlayback()`, through the handler Siri
    /// uses). Siri answers "Stopped.", so nothing may play afterwards: the run ends, A is back where it was set aside and paused,
    /// nothing else loads, and the unfinished row stays. Only the run's own Stop applies the resume rule (above).
    func test_Scenario_aSiriStopDuringAClip_leavesAPaused_andNothingPlaying() async throws {
        let rig = try await makeRig()
        let clip = try momentRow()
        await rig.loadListener(autoPlay: true)
        rig.audio.testableSetPlaybackState(position: 1234, duration: 3600)
        rig.audio.replaceQueue([clip])
        rig.log.loadedUrls = []
        let settings = SettingsManager()
        let sleepTimer = SleepTimerManager()
        let siri = SiriIntentHandler(audio: rig.audio, player: rig.player, settings: settings, sleepTimer: sleepTimer,
                                     podcastManager: nil, downloadManager: nil, navigationState: nil, chapterCoordinator: nil)

        await rig.tap(clip)
        await waitUntilClipPlays(rig, Self.momentId)
        _ = await siri.handle(.stop)
        await rig.settle()
        await rig.drain()

        XCTAssertEqual(rig.audio.currentItem?.id, Self.listenerId, "A is back")
        XCTAssertEqual(rig.audio.currentPosition, 1234, "where it was set aside")
        XCTAssertFalse(rig.audio.intendsPlayback, "a stop resumed A")
        XCTAssertFalse(rig.audio.isPlaying)
        XCTAssertEqual(rig.log.loadedUrls, [Self.clipSourceUrl], "nothing loaded after the stop")
        XCTAssertEqual(rig.audio.queue.map(\.id), [Self.momentId], "the unfinished row stays in Up Next")
        XCTAssertEqual(rig.log.doneMarks, [], "a stopped clip is not a finished one")
        assertNoSessionLeft(rig, "after a Siri stop")
        await rig.shutdown()
    }

    /// After a finished clip, three unplayable clip rows exhaust the session; the original playing episode resumes once.
    func test_Scenario_threeFailedRowsAfterAClip_resumePreviouslyPlayingA() async throws {
        let rig = try await makeRig()
        let clip = try momentRow()
        let failures = try (1...3).map { try unplayableRow("ultra-moment:broken-\($0)") }
        await rig.loadListener(autoPlay: true)
        rig.audio.testableSetPlaybackState(position: 1234, duration: 3600)
        rig.audio.replaceQueue([clip] + failures)
        rig.log.loadedUrls = []

        await rig.tap(clip)
        await waitUntilClipPlays(rig, Self.momentId)
        rig.tickToTheEnd(of: UltraPart(startSec: 10, endSec: 40))
        await waitUntilEpisodePlays(rig, Self.listenerId)
        await rig.drain()

        XCTAssertEqual(rig.audio.queue.map(\.id), failures.map(\.id), "failed clip rows stay queued")
        XCTAssertEqual(rig.audio.currentPosition, 1234)
        XCTAssertEqual(rig.log.loadedUrls, [Self.clipSourceUrl, Self.listenerUrl], "A resumes once after the third failure")
        XCTAssertEqual(rig.log.announcements, [Self.cannotPlay, Self.cannotPlay, Self.cannotPlay])
        XCTAssertEqual(rig.log.doneMarks, [Self.momentId], "only the completed clip is marked done")
        XCTAssertEqual(rig.log.completed, [], "the resumed episode is not spuriously completed")
        assertNoSessionLeft(rig, "after three failed clip rows")
        await rig.shutdown()
    }

    /// The listener plays B over the running clip: A goes back on top before B's own claim and load, and B loads and plays as
    /// it does on any tap. Up Next is then `[A, the clip row]`: the clip did not finish, so its row stays.
    func test_Scenario_playingBOverTheRun_returnsAOnTop() async throws {
        let rig = try await makeRig()
        let clip = try momentRow()
        let b = episode(Self.bId, url: Self.bUrl)
        await rig.loadListener()
        rig.audio.replaceQueue([clip, b])

        await rig.tap(clip)
        await waitUntilClipPlays(rig, Self.momentId)
        await rig.audio.playEpisode(b, initialPosition: TimeInterval(b.positionSeconds), preserveCurrent: true)
        await waitUntilEpisodePlays(rig, Self.bId)
        await waitUntil("A's not-now-playing push") { await !playbacks(rig, of: Self.listenerUrl).isEmpty }
        await rig.drain()

        XCTAssertEqual(rig.audio.currentItem?.id, Self.bId, "B loaded and plays")
        XCTAssertEqual(rig.audio.queue.map(\.id), [Self.listenerId, Self.momentId], "A on top, the unfinished clip's row below it, B is current")
        XCTAssertEqual(rig.audio.queue.first?.positionSeconds, 1234)
        let writes = await rig.spy.snapshot()
        XCTAssertEqual(writes.adds, [.init(episodeUrl: Self.listenerUrl, addToTop: true)], "one /queue/add, to the top")
        XCTAssertEqual(writes.playbacks.filter { $0.episodeUrl == Self.listenerUrl },
                       [.init(episodeUrl: Self.listenerUrl, positionSec: 1234, nowPlaying: false, completed: nil)])
        XCTAssertTrue(writes.playbacks.contains { $0.episodeUrl == Self.bUrl && $0.nowPlaying == true }, "B's own now-playing push")
        XCTAssertEqual(writes.clipDeletes, [])
        XCTAssertEqual(writes.queueSyncs, 0)
        XCTAssertEqual(rig.log.doneMarks, [])
        assertNoSessionLeft(rig, "after B started over the run")
        await rig.shutdown()
    }

    /// The app is killed mid-clip: the saved current item is A at its set-aside place, the clip row is still in Up Next, and
    /// nothing plays on launch.
    func test_Scenario_relaunchMidClip_restoresAPaused_andKeepsTheRow() async throws {
        let rig = try await makeRig()
        let clip = try momentRow()
        await rig.loadListener()
        rig.audio.replaceQueue([clip, episode(Self.bId, url: Self.bUrl)])

        await rig.tap(clip)
        await waitUntilClipPlays(rig, Self.momentId)
        _ = try await rig.audio.flushQueuePersistence()

        let relaunched = AudioManager(urlResolver: GatedURLResolver(), sessionActivator: NoopSession(), queueDefaults: rig.defaults,
                                      queueSnapshotStore: QueueSnapshotStore(fileURL: rig.queueFile))
        addTeardownBlock { @MainActor in relaunched.stop() }
        try await relaunched.restoreQueue()

        XCTAssertEqual(relaunched.currentItem?.id, Self.listenerId, "the saved current item is A, not the clip's part")
        XCTAssertEqual(relaunched.currentPosition, 1234, "at the place it was set aside")
        XCTAssertEqual(relaunched.queue.map(\.id), [Self.momentId, Self.bId], "the clip row is still in Up Next")
        XCTAssertEqual(relaunched.queue.first?.queueClip, clip.queueClip, "with its clip")
        XCTAssertFalse(relaunched.isPlaying)
        XCTAssertFalse(relaunched.intendsPlayback, "nothing plays on launch")
        XCTAssertFalse(relaunched.isInSegmentSession)
        XCTAssertNotEqual(relaunched.currentItem?.isClipRow, true, "a clip row is never the current item")
        await rig.shutdown()
    }

    /// The split twin of `PlaylistSegmentBoundaryTests.test_nextAndPrevious_inAScreenRun_goToThePlaylist_neverToUpNext`: in an
    /// Up Next run every Next route reaches the run, which leaves the clip; the driver removes its row and continues with the
    /// head. Previous restarts the stretch and leaves Up Next alone.
    func test_next_inAnUpNextRun_removesItsRow_andContinues() async throws {
        let nextRoutes: [(name: String, press: @MainActor (Rig) -> Void)] = [
            ("skipToNext(.byPosition)", { $0.audio.skipToNext(intent: .byPosition) }),
            ("skipToNext(.finished)", { $0.audio.skipToNext(intent: .finished) }),
            ("executeRemoteAction(.nextEpisode)", { $0.audio.executeRemoteAction(.nextEpisode) }),
        ]
        for route in nextRoutes {
            let rig = try await makeRig()
            let clip = try momentRow()
            await rig.loadListener()
            rig.audio.replaceQueue([clip, episode(Self.bId, url: Self.bUrl)])
            await rig.tap(clip)
            await waitUntilClipPlays(rig, Self.momentId)

            rig.audio.skipToPrevious()
            rig.audio.executeRemoteAction(.previousEpisode)
            await rig.settle()
            XCTAssertEqual(rig.ultraRun.status, .playing, "[\(route.name)] Previous left the run")
            XCTAssertEqual(rig.audio.queue.map(\.id), [Self.momentId, Self.bId], "[\(route.name)] Previous touched Up Next")

            route.press(rig)
            await waitUntilEpisodePlays(rig, Self.bId)
            await waitUntil("[\(route.name)] the clip's DELETE") { await !rig.spy.snapshot().clipDeletes.isEmpty }

            XCTAssertEqual(rig.audio.queue.map(\.id), [Self.listenerId], "[\(route.name)] the row is removed and A is on top")
            XCTAssertEqual(rig.log.completed, [], "[\(route.name)] no route to Next may complete an episode")
            XCTAssertEqual(rig.log.doneMarks, [], "[\(route.name)] Next is not a finish")
            assertNoSessionLeft(rig, route.name)
            await rig.shutdown()
        }
    }

    /// Next onto a clip row from an episode heard for 30 s or more returns that episode as
    /// Next onto an episode does. A is handed over (left, not finished) and waits at the top of Up Next, above the run, marked
    /// as left by Next. When the run ends, by playing out or by Next inside it, playback continues with B below it: A is never
    /// auto-played. The server hears of the return through the read-first re-add (`requeueUnlessFinished`):
    /// the spy holds no row for A, so exactly one `/queue/add` to the top goes out.
    func test_Scenario_nextOntoAClipRow_returnsAHeardAOnTop_andTheRunContinuesBelowIt_table() async throws {
        let routes: [(name: String, end: @MainActor (Rig) -> Void)] = [
            ("the clip plays out", { $0.tickToTheEnd(of: UltraPart(startSec: 10, endSec: 40)) }),
            ("Next inside the run leaves Up Next alone", { $0.audio.skipToNext(intent: .byPosition) }),
        ]
        for route in routes {
            let rig = try await makeRig()
            let clip = try momentRow()
            await rig.loadListener(autoPlay: true)
            rig.audio.replaceQueue([clip, episode(Self.bId, url: Self.bUrl)])
            rig.audio.testableSetPlaybackState(position: 1234, duration: 3600)
            rig.audio.setHeardSinceStartForTest(45)

            rig.audio.skipToNext(intent: .byPosition)
            await waitUntilClipPlays(rig, Self.momentId)
            XCTAssertEqual(rig.audio.queue.map(\.id), [Self.listenerId, Self.momentId, Self.bId],
                           "[\(route.name)] A waits at the top, above the clip run")

            route.end(rig)
            await waitUntilEpisodePlays(rig, Self.bId)
            await waitUntil("[\(route.name)] A's re-add") { await !rig.spy.snapshot().adds.isEmpty }
            await rig.drain()

            XCTAssertEqual(rig.audio.queue.map(\.id), [Self.listenerId], "[\(route.name)] the run continued below A; A is never auto-played")
            XCTAssertEqual(rig.audio.queue.first?.positionSeconds, 1234, "[\(route.name)] A waits at the place Next left it")
            XCTAssertEqual(rig.audio.leftByNext, [Self.listenerId], "[\(route.name)] A is marked as left by Next")
            XCTAssertEqual(rig.log.leaves, [Self.listenerId], "[\(route.name)] A was handed over once, as Next onto an episode hands it over")
            XCTAssertEqual(rig.log.completed, [], "[\(route.name)] A was left, not finished")
            let writes = await rig.spy.snapshot()
            XCTAssertEqual(writes.adds, [.init(episodeUrl: Self.listenerUrl, addToTop: true)], "[\(route.name)] one /queue/add, to the top")
            assertNoSessionLeft(rig, route.name)
            await rig.shutdown()
        }
    }

    /// EDGE: the stop a parked return now sends for an episode played but never
    /// heard belongs to the tapped entry, which sets A aside. The automatic entry (Next onto a clip row) parks nothing: it hands
    /// A over through the leave hooks, as Next onto an episode does, and the clear they send already has that shape. So a Play
    /// on the restored A, its load still in flight, then Next onto a clip clears A exactly once, when the episode after the run
    /// loads: not playing, no position (nobody heard its playhead), no `completed`. Nothing more goes out for A when the run ends.
    func test_EDGE_nextOntoAClipRow_fromAnEpisodePlayedButNeverHeard_clearsItOnce_throughTheLeaveHooks() async throws {
        let rig = try await makeRig(restoredListener: episode(Self.listenerId, url: Self.listenerUrl, position: 1234))
        let clip = try momentRow()
        await rig.attachSpy()
        rig.audio.replaceQueue([clip, episode(Self.bId, url: Self.bUrl)])
        await rig.resolver.hold(Self.listenerUrl)
        rig.audio.play()   // Play on the restored A: its load is held, so no audio comes out
        await rig.resolver.waitUntilHolding(Self.listenerUrl)
        XCTAssertTrue(rig.audio.playbackObservedThisLaunch, "precondition: the Play is an act on A")
        XCTAssertTrue(rig.audio.positionAwaitsObservation, "precondition: nobody heard A's playhead")

        rig.audio.skipToNext(intent: .byPosition)
        await waitUntilClipPlays(rig, Self.momentId)
        XCTAssertNil(rig.driver.parked, "precondition: the automatic entry parks nothing")
        XCTAssertNil(rig.audio.segmentSession?.item, "precondition: the session set nothing aside")
        XCTAssertEqual(rig.log.leaves, [Self.listenerId], "precondition: A was handed over through the leave hooks, once")
        rig.tickToTheEnd(of: UltraPart(startSec: 10, endSec: 40))
        await waitUntilEpisodePlays(rig, Self.bId)
        await waitUntil("A's clear") { await !playbacks(rig, of: Self.listenerUrl).isEmpty }
        await rig.drain()

        let aPushes = await playbacks(rig, of: Self.listenerUrl)
        XCTAssertEqual(aPushes, [.init(episodeUrl: Self.listenerUrl, positionSec: nil, nowPlaying: false, completed: nil)],
                       "A is cleared once, with no position and no completed, and nothing more goes out for it")
        XCTAssertEqual(rig.audio.queue.map(\.id), [], "Next dropped A (nothing heard), and the run returned nothing")
        assertNoSessionLeft(rig, "after B started")
        await rig.resolver.release(Self.listenerUrl, keepHolding: false)
        await rig.shutdown()
    }

    // MARK: - The host (carry-overs)

    /// A clip row that failed in this session can sit above B. B is taken out of Up Next by id, not as the head, and A returns above
    /// the failed row.
    func test_Scenario_aFailedClipRowAboveB_isSkipped_BPlaysByIdAndALandsAboveIt() async throws {
        let rig = try await makeRig()
        let clip = try momentRow()
        let broken = try unplayableRow()
        await rig.loadListener()
        rig.audio.replaceQueue([clip, broken, episode(Self.bId, url: Self.bUrl), episode(Self.cId, url: Self.cUrl)])

        await rig.tap(clip)
        await waitUntilClipPlays(rig, Self.momentId)
        rig.tickToTheEnd(of: UltraPart(startSec: 10, endSec: 40))
        await waitUntilEpisodePlays(rig, Self.bId)
        await rig.drain()

        XCTAssertEqual(rig.audio.currentItem?.id, Self.bId, "the head that did not fail plays, not the row at index 0")
        XCTAssertEqual(rig.audio.queue.map(\.id), [Self.listenerId, broken.id, Self.cId],
                       "B left Up Next by id; A sits above the failed row; the failed row stays")
        XCTAssertEqual(rig.log.announcements, [Self.cannotPlay], "the failed row was announced once")
        let writes = await rig.spy.snapshot()
        XCTAssertEqual(writes.adds, [.init(episodeUrl: Self.listenerUrl, addToTop: true)])
        XCTAssertEqual(rig.log.doneMarks, [Self.momentId], "the failed row was never marked done")
        assertNoSessionLeft(rig, "after B started")
        await rig.shutdown()
    }

    /// The driver's automatic arm begins a session unconditionally; a second begin inside a session is a no-op in the engine: it
    /// does not park again, loses nothing from the stash and fires the leave hooks no more than the first begin did.
    func test_EDGE_aSecondSessionBegin_insideAnOpenSession_changesNothing() async throws {
        let rig = try await makeRig()
        let clip = try momentRow()
        await rig.loadListener()
        rig.audio.replaceQueue([clip])
        await rig.tap(clip)
        await waitUntilClipPlays(rig, Self.momentId)
        let stash = try XCTUnwrap(rig.audio.segmentSession, "precondition: a session is open")
        let leavesBefore = rig.log.leaves
        let completedBefore = rig.log.completed

        rig.player.beginSessionLeavingCurrent()

        XCTAssertEqual(rig.audio.segmentSession, stash, "the stash was replaced or lost")
        XCTAssertEqual(rig.audio.segmentSession?.item?.id, Self.listenerId)
        XCTAssertEqual(rig.log.leaves, leavesBefore, "the leave hooks fired again")
        XCTAssertEqual(rig.log.completed, completedBefore, "a completion fired again")
        XCTAssertEqual(rig.audio.currentItem?.id, partId(Self.momentId), "the clip kept playing")
        await rig.shutdown()
    }

    /// A place nobody observed in this launch is not pushed. A restored A (nothing loaded since launch) goes back on
    /// top of Up Next, and the queue add is still sent, but no playback push is made for it.
    func test_Scenario_anUnobservedA_returnsOnTop_withTheAdd_andNoPlaybackPush() async throws {
        let restored = episode(Self.listenerId, url: Self.listenerUrl, position: 1234)
        let rig = try await makeRig(restoredListener: restored)
        let clip = try momentRow()
        XCTAssertEqual(rig.audio.currentItem?.id, Self.listenerId, "precondition: A was restored")
        XCTAssertFalse(rig.audio.playbackObservedThisLaunch, "precondition: a restore is not an observation")
        await rig.attachSpy()
        rig.audio.replaceQueue([clip, episode(Self.bId, url: Self.bUrl)])

        await rig.tap(clip)
        await waitUntilClipPlays(rig, Self.momentId)
        XCTAssertEqual(rig.driver.parked?.observedThisLaunch, false, "precondition: the stash carries the unobserved verdict")
        rig.tickToTheEnd(of: UltraPart(startSec: 10, endSec: 40))
        await waitUntilEpisodePlays(rig, Self.bId)
        await waitUntil("the queue add") { await !rig.spy.snapshot().adds.isEmpty }
        await rig.drain()

        let writes = await rig.spy.snapshot()
        XCTAssertEqual(writes.adds, [.init(episodeUrl: Self.listenerUrl, addToTop: true)])
        XCTAssertEqual(writes.playbacks.filter { $0.episodeUrl == Self.listenerUrl }, [], "an unobserved place was pushed")
        XCTAssertEqual(rig.audio.queue.map(\.id), [Self.listenerId])
        XCTAssertEqual(rig.audio.queue.first?.positionSeconds, 1234)
        await rig.shutdown()
    }

    /// A is already in Up Next (a sync put it there while it was set aside): it moves to the top once, at the place it was set
    /// aside, rather than appearing twice or keeping the queued copy's older place.
    func test_EDGE_aAlreadyQueuedA_movesToTheTop_once_atItsParkedPlace() async throws {
        let rig = try await makeRig()
        let clip = try momentRow()
        await rig.loadListener()
        rig.audio.replaceQueue([clip, episode(Self.bId, url: Self.bUrl), episode(Self.listenerId, url: Self.listenerUrl, position: 5)])

        await rig.tap(clip)
        await waitUntilClipPlays(rig, Self.momentId)
        rig.tickToTheEnd(of: UltraPart(startSec: 10, endSec: 40))
        await waitUntilEpisodePlays(rig, Self.bId)
        await rig.drain()

        XCTAssertEqual(rig.audio.queue.map(\.id), [Self.listenerId], "A appears once")
        XCTAssertEqual(rig.audio.queue.first?.positionSeconds, 1234, "at the place it was set aside, not the queued copy's")
        await rig.shutdown()
    }

    /// A Sync-tier account may not write the server queue: A still goes back on top locally and its place is
    /// still pushed, but there is no `/queue/add`.
    func test_EDGE_aSyncTierAccount_returnsAOnTop_withNoQueueAdd() async throws {
        let rig = try await makeRig(blockQueueWrites: true)
        XCTAssertTrue(rig.player.queueWritesBlocked, "precondition: the account may not write the queue")
        let clip = try momentRow()
        await rig.loadListener()
        rig.audio.replaceQueue([clip, episode(Self.bId, url: Self.bUrl)])

        await rig.tap(clip)
        await waitUntilClipPlays(rig, Self.momentId)
        rig.tickToTheEnd(of: UltraPart(startSec: 10, endSec: 40))
        await waitUntilEpisodePlays(rig, Self.bId)
        await waitUntil("A's push") { await !playbacks(rig, of: Self.listenerUrl).isEmpty }
        await rig.drain()

        let writes = await rig.spy.snapshot()
        XCTAssertEqual(writes.adds, [], "a Sync-tier account wrote the server queue")
        XCTAssertEqual(writes.playbacks.filter { $0.episodeUrl == Self.listenerUrl },
                       [.init(episodeUrl: Self.listenerUrl, positionSec: 1234, nowPlaying: false, completed: nil)],
                       "A's place is still pushed once, not playing: playback sync is not a Pro write")
        XCTAssertEqual(rig.audio.queue.map(\.id), [Self.listenerId])
        await rig.shutdown()
    }

    /// Ultra is off while a clip row sits in Up Next (a launch where the store never enabled). Neither Next nor the end of the
    /// episode may play the clip, get stuck behind it or loop on it: the clip is announced once per attempt, its row stays, and the
    /// next episode plays. A second Next does the same again.
    func test_Scenario_ultraDisabled_aClipRowAtTheHead_isSkipped_andPlaybackContinuesToTheNextEpisode() async throws {
        // `completed` is what leaving A records: nothing for a Next at the start of A, exactly one finish when A plays out. The
        // driver's own hand-over (`beginSessionLeavingCurrent`) must not record it a second time.
        let routes: [(name: String, listenerSeconds: Int, completed: [String], advance: @MainActor (Rig) -> Void)] = [
            ("Next", 120, [], { $0.audio.skipToNext(intent: .byPosition) }),
            // A's audio is one second long and plays out: the engine's own end-of-item auto-advance.
            ("the end of the episode", 1, [Self.listenerId], { _ in }),
        ]
        for route in routes {
            let rig = try await makeRig(listenerSeconds: route.listenerSeconds)
            rig.log.ultraEnabled = false
            let clip = try momentRow()
            rig.audio.replaceQueue([clip, episode(Self.bId, url: Self.bUrl), episode(Self.cId, url: Self.cUrl)])
            await rig.loadListener(autoPlay: true, durationSeconds: route.listenerSeconds)

            route.advance(rig)
            await waitUntilEpisodePlays(rig, Self.bId)
            await rig.settle()

            XCTAssertEqual(rig.log.announcements, [Self.cannotPlay], "[\(route.name)] the clip was announced once")
            XCTAssertEqual(rig.audio.queue.map(\.id), [Self.momentId, Self.cId], "[\(route.name)] the row stays; B left Up Next")
            XCTAssertFalse(rig.log.loadedUrls.contains(Self.clipSourceUrl), "[\(route.name)] the clip's enclosure was loaded: \(rig.log.loadedUrls)")
            XCTAssertEqual(rig.log.doneMarks, [], "[\(route.name)] a clip that never played was marked done")
            XCTAssertEqual(rig.log.leaves, [Self.listenerId], "[\(route.name)] A was handed over once, as Next onto an episode hands it over")
            XCTAssertEqual(rig.log.completed, route.completed, "[\(route.name)] A's finish was recorded the number of times leaving A implies")
            assertNoSessionLeft(rig, "[\(route.name)] after B started")

            rig.audio.skipToNext(intent: .byPosition)
            await waitUntilEpisodePlays(rig, Self.cId)
            XCTAssertEqual(rig.log.announcements, [Self.cannotPlay, Self.cannotPlay], "[\(route.name)] a second Next announces again")
            XCTAssertEqual(rig.audio.queue.map(\.id), [Self.momentId], "[\(route.name)] and the clip's row still stays")
            XCTAssertEqual(rig.log.leaves, [Self.listenerId, Self.bId], "[\(route.name)] B was handed over once")
            XCTAssertEqual(rig.log.completed, route.completed, "[\(route.name)] B, left at the start, recorded no finish")
            assertNoSessionLeft(rig, "[\(route.name)] after C started")
            await rig.shutdown()
        }
    }

    /// The clip -> episode hop is an advance like every other (`AutoAdvance`, `SkipToNext`, ...): the re-entry latch is up while B
    /// loads, so a second Next (or Mark Played, or Skip Outro) stays out of the load, and it is down once B plays. B is held in URL
    /// resolution so the test stands inside the load. The background-task lease the advance also takes returns nil under XCTest, so
    /// this test cannot show it; the latch is the half it can pin.
    func test_Scenario_theHopFromAClipToAnEpisode_holdsTheAdvanceLatchWhileTheEpisodeLoads() async throws {
        let rig = try await makeRig()
        let clip = try momentRow()
        await rig.loadListener()
        rig.audio.replaceQueue([clip, episode(Self.bId, url: Self.bUrl)])
        await rig.resolver.hold(Self.bUrl)

        await rig.tap(clip)
        await waitUntilClipPlays(rig, Self.momentId)
        XCTAssertFalse(rig.audio.testableIsAdvancingQueue, "precondition: nothing is advancing while the clip plays")
        rig.tickToTheEnd(of: UltraPart(startSec: 10, endSec: 40))
        await waitUntil("B's load to start") { rig.audio.currentItem?.id == Self.bId && rig.audio.testableIsLoadingNewEpisode }

        XCTAssertTrue(rig.audio.testableIsAdvancingQueue, "the hop is an advance: the latch is up while B loads")
        XCTAssertNil(rig.audio.skipToNext(intent: .byPosition), "a Next pressed during B's load is refused by the latch")
        XCTAssertEqual(rig.audio.queue.map(\.id), [Self.listenerId], "and A, returned to the top, was not touched by it")
        XCTAssertEqual(rig.log.completed, [], "the refused Next completed nothing")

        await rig.resolver.release(Self.bUrl, keepHolding: false)
        await waitUntilEpisodePlays(rig, Self.bId)
        await waitUntil("the latch to come down") { !rig.audio.testableIsAdvancingQueue }
        XCTAssertEqual(rig.audio.currentItem?.id, Self.bId)
        XCTAssertEqual(rig.audio.queue.map(\.id), [Self.listenerId])
        assertNoSessionLeft(rig, "after B started")
    }

    /// The episode -> clip hop is an advance, and the app must not be suspended between the episode's end and the clip's
    /// first sound. The transition that reaches the clip row returns as soon as the router has handed the row on; the part loads
    /// later, in the run player. So the advance lease (the engine's `queueTransitionProtection`, the seam every advance uses) must
    /// still be held when the part's load begins, and be given back once it settles: when the part plays, and when the engine
    /// reports the part failed during its load (the driver then plays B through its own advance). The part is held in URL
    /// resolution so the test stands inside the load.
    func test_Scenario_anEpisodeEndingIntoAClip_holdsTheAdvanceLeaseUntilThePartLoadSettles() async throws {
        for failing in [false, true] {
            let name = failing ? "the part fails" : "the part plays"
            let rig = try await makeRig()
            let clip = try momentRow()
            await rig.loadListener(autoPlay: true)
            rig.audio.replaceQueue([clip, episode(Self.bId, url: Self.bUrl)])
            await waitUntil("[\(name)] the listener's own load to give its lease back") { rig.lease.open == 0 }
            await rig.resolver.hold(Self.clipSourceUrl)

            rig.audio.testableSetPlaybackState(position: 3599, duration: 3600)   // A really ended: not a spurious end at 0 s
            _ = rig.audio.testableDeliverEndOfItem()
            await waitUntil("[\(name)] the part's load to start") {
                rig.audio.currentItem?.id == partId(Self.momentId) && rig.audio.testableIsLoadingNewEpisode
            }
            await rig.settle()
            XCTAssertGreaterThanOrEqual(rig.lease.open, 1, "[\(name)] the part loads with no background-task lease held")

            if failing { rig.ultraRun.handle(.failed(itemId: partId(Self.momentId))) }   // the engine's report, as the item fails
            await rig.resolver.release(Self.clipSourceUrl, keepHolding: false)
            if failing {
                await waitUntilEpisodePlays(rig, Self.bId)
            } else {
                await waitUntilClipPlays(rig, Self.momentId)
            }
            await waitUntil("[\(name)] every lease to be given back") { rig.lease.open == 0 }
            XCTAssertEqual(rig.lease.open, 0, "[\(name)] a lease outlived the load")
            await rig.shutdown()
        }
    }

    /// The clip -> clip hop. The first clip's end starts the next run from inside the run player's report, after the engine's
    /// end-of-part, with nothing playing: the next part's load must hold the advance lease too, and give it back once it plays.
    func test_Scenario_aClipEndingIntoTheNextClip_holdsTheAdvanceLeaseUntilThePartLoadSettles() async throws {
        let rig = try await makeRig()
        let first = try momentRow()
        let second = try momentRow("ultra-moment:second")
        await rig.loadListener()
        rig.audio.replaceQueue([first, second])

        await rig.tap(first)
        await waitUntilClipPlays(rig, Self.momentId)
        await waitUntil("the first part's load to give its lease back") { rig.lease.open == 0 }
        await rig.resolver.hold(Self.clipSourceUrl)
        rig.tickToTheEnd(of: UltraPart(startSec: 10, endSec: 40))
        await waitUntil("the second clip's load to start") {
            rig.audio.currentItem?.id == partId("ultra-moment:second") && rig.audio.testableIsLoadingNewEpisode
        }
        await rig.settle()
        XCTAssertGreaterThanOrEqual(rig.lease.open, 1, "the next clip loads with no background-task lease held")

        await rig.resolver.release(Self.clipSourceUrl, keepHolding: false)
        await waitUntilClipPlays(rig, "ultra-moment:second")
        await waitUntil("every lease to be given back") { rig.lease.open == 0 }
        XCTAssertEqual(rig.lease.open, 0, "a lease outlived the load")
        await rig.shutdown()
    }

    /// Next with auto-play off (Mark Played while paused) reaches a clip row at the head. A is handed over like any episode that
    /// is left, the player is emptied, and the clip row stays at the head, unplayed: a clip never starts sounding on a path that
    /// would have loaded an episode paused.
    func test_Scenario_nextWithAutoPlayOff_handsAOver_leavesTheClipUnplayed_andThePlayerEmpty() async throws {
        let rig = try await makeRig()
        let clip = try momentRow()
        let b = episode(Self.bId, url: Self.bUrl)
        await rig.loadListener()
        rig.audio.replaceQueue([clip, b])
        let loadsBefore = rig.log.loadedUrls.count

        await rig.audio.skipToNext(autoPlay: false, intent: .finished)?.value
        await rig.settle()
        await rig.drain()

        XCTAssertEqual(rig.log.leaves, [Self.listenerId], "A was handed over, as Next onto an episode hands it over")
        XCTAssertEqual(rig.log.completed, [Self.listenerId], "and finished, as that intent says")
        XCTAssertNil(rig.audio.currentItem, "the player is empty")
        XCTAssertFalse(rig.audio.intendsPlayback)
        XCTAssertFalse(rig.audio.isPlaying)
        XCTAssertEqual(rig.audio.queue.map(\.id), [Self.momentId, Self.bId], "the clip row stays at the head, unplayed")
        XCTAssertEqual(rig.log.loadedUrls.count, loadsBefore, "nothing was loaded: neither the clip nor an episode")
        XCTAssertEqual(rig.log.doneMarks, [])
        assertNoSessionLeft(rig, "after Next with auto-play off")
        await rig.shutdown()
    }

    /// The length the player measured reaches the run through the app's lookup, which stays a closure so the player manager never
    /// names the Ultra store.
    func test_measuredDuration_comesFromTheLookupTheAppInstalls() async throws {
        let rig = try await makeRig()
        let row = try momentRow()
        XCTAssertNil(rig.player.measuredDurationSec(for: row), "no lookup installed: unknown")
        var asked: [QueueItem] = []
        rig.player.measuredDurationLookup = { item in
            asked.append(item)
            return 7200
        }
        XCTAssertEqual(rig.player.measuredDurationSec(for: row), 7200)
        XCTAssertEqual(asked.map(\.id), [row.id])
        await rig.shutdown()
    }
}
