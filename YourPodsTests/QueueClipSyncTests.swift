import XCTest
@testable import YourPods

/// The sync loop's handling of a clip row.
///
/// An episode and each of its clips are different Up Next rows that share one `audioUrl`, so the push, the
/// prune and the adopt key rows by `QueueRowKey`, never by url. A sync that does not declare clips treats
/// every local clip row as invisible: it never pushes, prunes or drops one, and puts each back at its place.
@MainActor
final class QueueClipSyncTests: XCTestCase {

    private let feedUrl = "https://example.com/feed.xml"
    private let momentA = "ultra-moment:3f1c0a52-0000-4000-8000-00000000000a"
    private let momentB = "ultra-moment:3f1c0a52-0000-4000-8000-00000000000b"

    private let defaultsKeys = ["savedQueue", "savedCurrentItem", "savedCurrentPosition", "proQueueVersion",
                                "hasCompletedInitialQueuePull", "proQueueReadGated", "proQueueSyncCompleted",
                                PlayerManager.proQueueSyncServerGuidsKey]

    override func setUp() async throws {
        try await super.setUp()
        defaultsKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }

    override func tearDown() async throws {
        defaultsKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func episodeRow(_ guid: String, position: Int = 0) -> QueueItem {
        QueueItem(id: guid, title: "Episode \(guid)", podcastTitle: "Podcast",
                  audioUrl: "https://example.com/\(guid).mp3", artworkUrl: nil,
                  durationSeconds: 3600, positionSeconds: position, podcastUrl: feedUrl, pubDate: nil)
    }

    /// A clip row of the episode `guid`. It shares that episode's audio url.
    private func clipRow(_ id: String, of guid: String?, audioOf episode: String = "e1", position: Int = 0) -> QueueItem {
        let clip = QueueClip(id: id, title: "Clip \(id.suffix(1))", startSec: 110, endSec: 420,
                             parts: nil, episodeGuid: guid)!
        var row = QueueItem.clipRow(clip, source: UltraRunSource(
            episodeGuid: guid ?? "", podcastUrl: feedUrl, audioUrl: "https://example.com/\(episode).mp3",
            episodeTitle: "Episode \(episode)", podcastTitle: "Podcast", artworkUrl: nil, durationSeconds: 3600))
        row.positionSeconds = position
        return row
    }

    private func serverEpisode(_ guid: String, sortOrder: Int) -> QueueSyncItem {
        QueueSyncItem(podcastUrl: feedUrl, episodeUrl: "https://example.com/\(guid).mp3", episodeGuid: guid,
                      sortOrder: sortOrder, positionSec: 0, title: "Episode \(guid)", podcastTitle: "Podcast")
    }

    private func serverClip(_ id: String, of guid: String, audioOf episode: String = "e1", sortOrder: Int,
                            title: String = "Server clip") -> QueueSyncItem {
        QueueSyncItem(podcastUrl: feedUrl, episodeUrl: "https://example.com/\(episode).mp3", episodeGuid: guid,
                      sortOrder: sortOrder, positionSec: 0, title: title, podcastTitle: "Podcast",
                      clip: QueueSyncClip(id: id, title: title, startSec: 110, endSec: 420))
    }

    private func seedPreviousSync(_ keys: [String]) {
        UserDefaults.standard.set(true, forKey: "proQueueSyncCompleted")
        UserDefaults.standard.set(keys, forKey: PlayerManager.proQueueSyncServerGuidsKey)
    }

    // MARK: - pushItems

    func test_pushItems_dedupesByEpisodeUrlAndClipId_notByUrl() {
        let episode = episodeRow("e1")
        let rows: [(name: String, rows: [QueueItem], expected: Int)] = [
            ("an episode row and two clips of it share one url", [episode, clipRow(momentA, of: "e1"), clipRow(momentB, of: "e1")], 3),
            ("two rows with one clip id are one row", [clipRow(momentA, of: "e1"), clipRow(momentA, of: "e1")], 1),
            ("two episode rows with one url are one row", [episode, episode], 1),
        ]
        for c in rows {
            XCTAssertEqual(PlayerManager.pushItems(for: c.rows, declared: true, serverPositions: [:]).count,
                           c.expected, c.name)
        }
    }

    func test_pushItems_undeclared_omitsEveryClipRow_andNumbersTheRestFromOne() {
        let rows = [clipRow(momentA, of: "e1"), episodeRow("e1"), clipRow(momentB, of: "e1"), episodeRow("e2")]
        let undeclared = PlayerManager.pushItems(for: rows, declared: false, serverPositions: [:])
        XCTAssertEqual(undeclared.map(\.episodeGuid), ["e1", "e2"])
        XCTAssertEqual(undeclared.map(\.sortOrder), [1, 2])
        XCTAssertTrue(undeclared.allSatisfy { $0.clip == nil })

        let declared = PlayerManager.pushItems(for: rows, declared: true, serverPositions: [:])
        XCTAssertEqual(declared.map { QueueRowKey.of($0) }, [momentA, "e1", momentB, "e2"])
        XCTAssertEqual(declared.map(\.sortOrder), [1, 2, 3, 4])
    }

    func test_pushItems_clipRow_sendsOnlyItsId_asTheClip_andItsEpisodesGuid() throws {
        let rows = [clipRow(momentA, of: "e1")]
        let item = try XCTUnwrap(PlayerManager.pushItems(for: rows, declared: true, serverPositions: [:]).first)
        XCTAssertEqual(item.clip, QueueSyncClip(id: momentA), "the server reads only clip.id")
        XCTAssertEqual(item.episodeGuid, "e1")
        XCTAssertEqual(item.episodeUrl, "https://example.com/e1.mp3")
        XCTAssertEqual(item.title, "Episode e1")
    }

    func test_pushItems_clipRowWithNoGuid_sendsNilGuid_neverTheClipId() throws {
        let item = try XCTUnwrap(PlayerManager.pushItems(
            for: [clipRow(momentA, of: nil)], declared: true, serverPositions: [:]).first)
        XCTAssertNil(item.episodeGuid)
        XCTAssertEqual(item.clip?.id, momentA)
    }

    func test_pushItems_aClipRowsPositionIsNeverPushed_anEpisodeRowsServerPositionStillWins() throws {
        let rows = [episodeRow("e1", position: 10), clipRow(momentA, of: "e1", position: 77), episodeRow("e2", position: 20)]
        let items = PlayerManager.pushItems(for: rows, declared: true, serverPositions: ["e1": 500, momentA: 900])
        XCTAssertEqual(items.map(\.positionSec), [500, nil, 20])
    }

    // MARK: - The undeclared invariant

    /// A pull and push spy: the server holds `pull`, answers a push with `pushResponse` (an echo when nil),
    /// and remembers every push.
    private actor ClipQueueSpy: SyncClient {
        var supportsQueueSync: Bool { true }
        var supportsSettingsSync: Bool { false }
        private var pull: [QueueSyncItem]
        private var pushResponse: [QueueSyncItem]?
        private(set) var pushes: [[QueueSyncItem]] = []

        init(pull: [QueueSyncItem], pushResponse: [QueueSyncItem]? = nil) {
            self.pull = pull
            self.pushResponse = pushResponse
        }

        /// Runs on the main actor while a push is in flight, after the payload was built.
        private var onPush: (@MainActor () -> Void)?

        func setOnPush(_ hook: @escaping @MainActor () -> Void) { onPush = hook }

        func getQueue() async throws -> [QueueSyncItem] { pull }
        func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
            pushes.append(items)
            await onPush?()
            return QueueSyncResult(items: pushResponse ?? items, droppedItems: [])
        }

        func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
        func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
            SubscriptionDelta(add: [], remove: [], timestamp: 0)
        }
        func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
        func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    }

    private func sync(local: [QueueItem], spy: ClipQueueSpy) async throws -> AudioManager {
        let audio = AudioManager()
        try await audio.awaitQueueRestoration()
        audio.appendToQueue(local)
        let player = PlayerManager(audioManager: audio)
        player.setSyncClient(spy, deviceId: "test-device")
        await player.syncQueueWithServer()
        return audio
    }

    func test_EDGE_anUndeclaredSync_neverPushesPrunesOrDropsALocalClipRow() async throws {
        // The previous server set names the clip: a declared sync that no longer saw it would prune it.
        seedPreviousSync(["e1", momentA, "e2"])
        let spy = ClipQueueSpy(pull: [serverEpisode("e1", sortOrder: 1), serverEpisode("e2", sortOrder: 2)])

        let audio = try await sync(local: [episodeRow("e1"), clipRow(momentA, of: "e1"), episodeRow("e2")], spy: spy)

        XCTAssertEqual(audio.queue.map(\.id), ["e1", momentA, "e2"], "the clip row survives at its place")
        XCTAssertTrue(audio.queue[1].isClipRow)
        let pushes = await spy.pushes
        XCTAssertEqual(pushes.count, 1)
        XCTAssertEqual(pushes.first?.map { QueueRowKey.of($0) }, ["e1", "e2"])
        XCTAssertTrue(pushes.flatMap { $0 }.allSatisfy { $0.clip == nil })
        let acknowledged = UserDefaults.standard.stringArray(forKey: PlayerManager.proQueueSyncServerGuidsKey) ?? []
        XCTAssertTrue(acknowledged.contains(momentA),
                      "an undeclared response shows no clip row, so the baseline keeps the clip key the previous one held")
    }

    func test_EDGE_anUndeclaredSync_neverAcknowledgesALocalOnlyClipRow() async throws {
        seedPreviousSync(["e1", "e2"])
        let spy = ClipQueueSpy(pull: [serverEpisode("e1", sortOrder: 1), serverEpisode("e2", sortOrder: 2)])

        _ = try await sync(local: [episodeRow("e1"), clipRow(momentA, of: "e1"), episodeRow("e2")], spy: spy)

        let acknowledged = UserDefaults.standard.stringArray(forKey: PlayerManager.proQueueSyncServerGuidsKey) ?? []
        XCTAssertEqual(Set(acknowledged), ["e1", "e2"], "the server never acknowledged the clip row: only a previous baseline's clip keys carry over")
    }

    func test_EDGE_anUndeclaredSync_keepsEachClipRowWhereItWas_whenTheServerReordersAndAddsAround() async throws {
        let spy = ClipQueueSpy(pull: [serverEpisode("e3", sortOrder: 1), serverEpisode("e2", sortOrder: 2),
                                      serverEpisode("e1", sortOrder: 3)])
        let audio = try await sync(local: [episodeRow("e1"), clipRow(momentA, of: "e1"), episodeRow("e2")], spy: spy)
        // e3 is new at the top, the shared episodes follow the server (e2, e1), the clip follows e1.
        XCTAssertEqual(audio.queue.map(\.id), ["e3", "e2", "e1", momentA])
    }

    func test_EDGE_anUndeclaredFreshAdopt_keepsALocalClipRow() async throws {
        let spy = ClipQueueSpy(pull: [serverEpisode("e1", sortOrder: 1), serverEpisode("e2", sortOrder: 2)])
        let audio = try await sync(local: [clipRow(momentA, of: "e1")], spy: spy)
        XCTAssertEqual(audio.queue.map(\.id), [momentA, "e1", "e2"])
        let pushes = await spy.pushes
        XCTAssertTrue(pushes.flatMap { $0 }.allSatisfy { $0.clip == nil })
    }

    func test_anUndeclaredSync_whenTheServerReturnsTheClipRowAnyway_keepsOneRow_theServersCopy() async throws {
        // A real undeclared server never returns a clip row; a spy (and an old server) can.
        let rows = [serverEpisode("e1", sortOrder: 1), serverClip(momentA, of: "e1", sortOrder: 2),
                    serverEpisode("e2", sortOrder: 3)]
        let spy = ClipQueueSpy(pull: rows, pushResponse: rows)
        let audio = try await sync(local: [episodeRow("e1"), clipRow(momentA, of: "e1"), episodeRow("e2")], spy: spy)
        XCTAssertEqual(audio.queue.map(\.id), ["e1", momentA, "e2"])
    }

    func test_aClipRowTheListenerRemovesDuringASync_staysGone() async throws {
        seedPreviousSync(["e1", "e2"])
        let spy = ClipQueueSpy(pull: [serverEpisode("e1", sortOrder: 1), serverEpisode("e2", sortOrder: 2)])
        let audio = AudioManager()
        try await audio.awaitQueueRestoration()
        let clip = clipRow(momentA, of: "e1")
        audio.appendToQueue([episodeRow("e1"), clip, episodeRow("e2")])
        await spy.setOnPush { audio.removeFromQueue(clip) }
        let player = PlayerManager(audioManager: audio)
        player.setSyncClient(spy, deviceId: "test-device")

        await player.syncQueueWithServer()

        XCTAssertEqual(audio.queue.map(\.id), ["e1", "e2"], "the held-aside row was not put back after its removal")
        let pushes = await spy.pushes
        XCTAssertEqual(pushes.count, 1, "the hook ran during the push")
    }

    // MARK: - The debounced membership push

    func test_pushQueueToProServer_undeclared_sendsNoClipRow_andNumbersTheEpisodesFromOne() async throws {
        UserDefaults.standard.set(true, forKey: "hasCompletedInitialQueuePull")
        let spy = ClipQueueSpy(pull: [])
        let audio = AudioManager()
        try await audio.awaitQueueRestoration()
        audio.appendToQueue([episodeRow("e1"), clipRow(momentA, of: "e1"), episodeRow("e2")])
        let player = PlayerManager(audioManager: audio)
        player.setSyncClient(spy, deviceId: "test-device")

        await player.pushQueueToProServer()

        let pushes = await spy.pushes
        XCTAssertEqual(pushes.count, 1)
        let items = pushes.first ?? []
        XCTAssertTrue(items.allSatisfy { $0.clip == nil }, "no clip on the wire")
        XCTAssertFalse(items.contains { $0.episodeGuid == momentA }, "the clip id is never an episode guid")
        XCTAssertEqual(items.map(\.episodeGuid), ["e1", "e2"])
        XCTAssertEqual(items.map(\.sortOrder), [1, 2])
        XCTAssertEqual(audio.queue.map(\.id), ["e1", momentA, "e2"], "a push never changes the local queue")
    }

    // MARK: - A pull

    func test_aPull_collapsesTwoRowsWithOneClipId_toTheFirstInServerOrder() async throws {
        let rows = [serverEpisode("e1", sortOrder: 1),
                    serverClip(momentA, of: "e1", sortOrder: 2, title: "First"),
                    serverEpisode("e2", sortOrder: 3),
                    serverClip(momentA, of: "e1", sortOrder: 4, title: "Second")]
        let spy = ClipQueueSpy(pull: rows, pushResponse: rows)
        let audio = try await sync(local: [episodeRow("e1")], spy: spy)
        XCTAssertEqual(audio.queue.map(\.id), ["e1", momentA, "e2"])
        XCTAssertEqual(audio.queue[1].queueClip?.title, "First")
    }

    func test_aFreshAdopt_collapsesTwoRowsWithOneClipId_toTheFirstInServerOrder() async throws {
        let rows = [serverClip(momentA, of: "e1", sortOrder: 1, title: "First"),
                    serverEpisode("e2", sortOrder: 2),
                    serverClip(momentA, of: "e1", sortOrder: 3, title: "Second")]
        let spy = ClipQueueSpy(pull: rows)
        let audio = try await sync(local: [], spy: spy)
        XCTAssertEqual(audio.queue.map(\.id), [momentA, "e2"])
        XCTAssertEqual(audio.queue.first?.queueClip?.title, "First")
    }
}
