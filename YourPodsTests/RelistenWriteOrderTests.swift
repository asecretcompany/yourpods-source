import XCTest
import SwiftData
@testable import YourPods

/// Pro: a relisten's server write must land before any playback push for
/// that episode.
///
/// A relisten — Play on a played episode, Mark Unplayed, re-adding a played episode — tells
/// the server with `/playback/uncomplete` (or `/queue/add`), stamped at the tap. The load's
/// now-playing push follows with a LATER event time. Both were fire-and-forget, so the push
/// could land first; the server then holds the push's newer time, judges the un-complete
/// stale and ignores it, and the episode plays while the server still says finished.
/// The server has since stopped a now-playing push from un-completing on its own, so losing
/// that race now leaves the episode finished every time.
@MainActor
final class RelistenWriteOrderTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var spy: RelistenOrderSpyClient!
    private var log: OrderLog!

    private let testProfileId = "test-relisten-write-order"
    private let feedUrl = "https://relisten-order.example.com/feed"
    private let guid = "relisten-ep"
    private var audioUrl: String { "https://relisten-order.example.com/\(guid).mp3" }

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")

        manager = PodcastManager(modelContext: context)
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        settingsManager = SettingsManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager
        playerManager.settingsManager = settingsManager
        manager.playerManager = playerManager
        manager.settingsManager = settingsManager
        log = OrderLog()
        spy = RelistenOrderSpyClient(log: log)

        let podcast = Podcast(url: feedUrl, title: "Relisten Show")
        context.insert(podcast)
        let episode = Episode(guid: guid, title: "Heard it before", audioUrl: audioUrl,
                              pubDate: Date(), durationSeconds: 3600, podcast: podcast)
        episode.isPlayed = true
        context.insert(episode)
        try! context.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()
    }

    override func tearDown() async throws {
        playerManager?.cancelInFlightPlaybackSync()
        manager?.clearProfileData(profileId: testProfileId)
        spy = nil
        log = nil
        settingsManager = nil
        playerManager = nil
        audioManager = nil
        manager = nil
        context = nil
        container = nil
        clearTestDefaults()
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        for key in ["activeProfileId", "subscriptionUrls_\(testProfileId)",
                    "lastEpisodeActionSync_\(testProfileId)", "episodeActionMap",
                    "syncConflictStrategy"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        clearAudioPersistenceDefaults()
    }

    private func episode() -> Episode {
        let guid = guid
        return try! context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })).first!
    }

    /// Polls without sleeping: the condition is re-read after every yield.
    private func waitUntil(_ what: String, _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !(await condition()) {
            if Date() > deadline { XCTFail("timed out waiting for: \(what) — log: \(log.entries)"); return }
            await Task.yield()
        }
    }

    // MARK: - Ordering

    func test_playbackPush_waitsForTheRelistenWrite_toLand() async {
        let relistens: [(name: String, start: @MainActor (RelistenWriteOrderTests) -> Void)] = [
            ("Mark Unplayed / Play on a played episode", { test in
                test.manager.markEpisodeAsUnplayed(podcastUrl: test.feedUrl, episodeGuid: test.guid)
            }),
            ("re-add a played episode to Up Next", { test in
                test.playerManager.addToQueue(test.episode())
            }),
        ]

        for relisten in relistens {
            episode().isPlayed = true
            try! context.save()
            log.reset()
            manager.setSyncClient(spy, deviceId: "test-device")
            playerManager.cancelInFlightPlaybackSync()
            await playerManager.playbackSyncTask?.value
            await spy.setHoldWrites(true)
            log.reset()

            relisten.start(self)
            await waitUntil("[\(relisten.name)] the relisten write to be sent") {
                log.entries.contains { $0.hasSuffix(".sent") }
            }

            let item = QueueItem(id: guid, title: "Heard it before", podcastTitle: "Relisten Show",
                                 audioUrl: audioUrl, artworkUrl: nil, durationSeconds: 3600,
                                 positionSeconds: 0, podcastUrl: feedUrl, pubDate: nil)
            let push = Task { @MainActor in
                _ = await self.playerManager.pushPlaybackWithCAS(
                    item: item, positionSec: 0, nowPlaying: true, completed: false,
                    client: self.spy, eventTime: Date(), attempt: 1)
            }
            await waitUntil("[\(relisten.name)] the push to go out or to wait") {
                log.entries.contains { $0.hasPrefix("sync") }
                    || playerManager.episodesWaitingForRelistenWrite.contains(audioUrl)
            }
            XCTAssertFalse(log.entries.contains { $0.hasPrefix("sync") },
                           "[\(relisten.name)] the now-playing push went out while the relisten write was still in flight — log: \(log.entries)")

            await spy.releaseWrites()
            await push.value

            let landed = log.entries.firstIndex { $0.hasSuffix(".landed") }
            let sync = log.entries.firstIndex { $0.hasPrefix("sync") }
            XCTAssertNotNil(sync, "[\(relisten.name)] control: the push reaches the client — log: \(log.entries)")
            if let landed, let sync {
                XCTAssertLessThan(landed, sync, "[\(relisten.name)] log: \(log.entries)")
            }
            XCTAssertFalse(playerManager.episodesWaitingForRelistenWrite.contains(audioUrl))
            audioManager.replaceQueue([])
        }
    }

    /// On the server, `/queue/add` is never judged stale, but a
    /// now-playing push that lands FIRST, while the row is still completed, is undone by the late add (nowPlaying cleared,
    /// position 0, `client_updated_at` = server now). So the episode's playback push waits for its own playlist add with NO
    /// deadline: even with `playlistLaneFenceDeadline` at zero, it goes out only once the add has landed.
    func test_playbackPush_waitsForItsOwnPlaylistAdd_withNoDeadline_untilItLands() async {
        await assertThePlaybackPushWaitsForItsWrite(playlistLane: true)
    }

    /// A hand relisten's write holds the push until it lands, as before, whatever the lane's deadline.
    func test_playbackPush_aHandRelistensWrite_stillHoldsItUntilItLands_whateverTheLaneDeadline() async {
        await assertThePlaybackPushWaitsForItsWrite(playlistLane: false)
    }

    /// The timed wait: a `.deadlineThenSkip` push (the full sync's Group B, the lifecycle flush) still waits for the
    /// episode's playlist add while the deadline runs. Here the deadline is an hour and the add is released long before it: the
    /// push goes out after the add has landed, not skipped.
    func test_playbackPush_deadlineThenSkip_waitsWithinItsDeadline_andGoesOutAfterTheAddLands() async {
        await assertThePlaybackPushWaitsForItsWrite(playlistLane: true, laneWait: .deadlineThenSkip, deadline: .seconds(3600))
    }

    private func assertThePlaybackPushWaitsForItsWrite(playlistLane: Bool,
                                                       laneWait: PlayerManager.PlaylistAddWait = .untilItAnswers,
                                                       deadline: Duration = .zero,
                                                       file: StaticString = #filePath, line: UInt = #line) async {
        let name = playlistLane ? "a playlist add (\(laneWait))" : "a hand relisten"
        episode().isPlayed = true
        try! context.save()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value
        playerManager.playlistLaneFenceDeadline = deadline
        await spy.setHoldWrites(true)
        log.reset()

        playerManager.addToQueue(episode(), playlistLane: playlistLane)
        await waitUntil("[\(name)] the add to be sent") { log.entries.contains("queueAdd.sent") }
        let item = QueueItem(id: guid, title: "Heard it before", podcastTitle: "Relisten Show",
                             audioUrl: audioUrl, artworkUrl: nil, durationSeconds: 3600,
                             positionSeconds: 0, podcastUrl: feedUrl, pubDate: nil)
        let push = Task { @MainActor in
            _ = await self.playerManager.pushPlaybackWithCAS(
                item: item, positionSec: 0, nowPlaying: true, completed: false,
                client: self.spy, eventTime: Date(), attempt: 1, laneWait: laneWait)
        }
        await waitUntil("[\(name)] the push to wait") { playerManager.episodesWaitingForRelistenWrite.contains(audioUrl) }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertFalse(log.entries.contains { $0.hasPrefix("sync") },
                       "[\(name)] the push went out past a zero lane deadline, before the add landed — log: \(log.entries)",
                       file: file, line: line)
        await spy.releaseWrites()
        await push.value

        let landed = log.entries.firstIndex(of: "queueAdd.landed")
        let sync = log.entries.firstIndex { $0.hasPrefix("sync") }
        XCTAssertNotNil(sync, "[\(name)] control: the push reaches the client — log: \(log.entries)", file: file, line: line)
        if let landed, let sync {
            XCTAssertLessThan(landed, sync, "[\(name)] add, then push — log: \(log.entries)", file: file, line: line)
        }
        await waitUntil("[\(name)] the add settles") { !playerManager.hasPendingRelistenWrite(episodeUrl: audioUrl) }
        audioManager.replaceQueue([])
    }

    func test_playbackPush_withNoRelistenInFlight_goesOutAtOnce() async {
        // An unfinished episode: a played one pushing `nowPlaying: true` with no relisten is the shape
        // the now-playing gate withholds, and this test is about not waiting, not about that.
        episode().isPlayed = false
        try! context.save()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value
        await spy.setHoldWrites(true)
        log.reset()
        let item = QueueItem(id: guid, title: "Heard it before", podcastTitle: "Relisten Show",
                             audioUrl: audioUrl, artworkUrl: nil, durationSeconds: 3600,
                             positionSeconds: 1200, podcastUrl: feedUrl, pubDate: nil)

        await playerManager.pushPlaybackWithCAS(item: item, positionSec: 1200, nowPlaying: true,
                                                completed: false, client: spy, eventTime: Date(), attempt: 1)

        XCTAssertEqual(log.entries, ["sync nowPlaying=true"])
        await spy.releaseWrites()
    }
}

// MARK: - Test doubles

/// A client whose relisten writes (`/playback/uncomplete`, `/queue/add`) can be held in
/// flight, and which logs every playback push.
actor RelistenOrderSpyClient: SyncClient {
    nonisolated let log: OrderLog
    init(log: OrderLog) { self.log = log }

    private var holdWrites = false
    private var parked: [CheckedContinuation<Void, Never>] = []

    func setHoldWrites(_ hold: Bool) { holdWrites = hold }
    func releaseWrites() {
        holdWrites = false
        parked.forEach { $0.resume() }
        parked.removeAll()
    }
    private func parkIfHeld() async {
        guard holdWrites else { return }
        await withCheckedContinuation { parked.append($0) }
    }

    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { false }

    func uncompletePlayback(podcastUrl: String, episodeUrl: String, episodeGuid: String?,
                            clientUpdatedAt: Date?) async throws {
        log.append("uncomplete.sent")
        await parkIfHeld()
        log.append("uncomplete.landed")
    }

    func addToQueue(item: QueueSyncItem, addToTop: Bool) async throws -> Int? {
        log.append("queueAdd.sent")
        await parkIfHeld()
        log.append("queueAdd.landed")
        return nil
    }

    @discardableResult
    func syncPlayback(podcastUrl: String, episodeUrl: String, episodeGuid: String?,
                      positionSec: Double?, durationSec: Double?, nowPlaying: Bool?,
                      completed: Bool?, deviceId: String?, clientUpdatedAt: Date?,
                      baseVersion: Int64?, metadata: PlaybackRowMetadata?) async throws -> ProPlaybackSyncResponse? {
        log.append("sync nowPlaying=\(nowPlaying.map(String.init) ?? "nil")")
        return nil
    }

    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        QueueSyncResult(items: items, droppedItems: [])
    }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: Int(Date().timeIntervalSince1970))
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
}
