import XCTest
import SwiftData
@testable import YourPods

/// Removing a clip row from Up Next, marking one done, and the episode-only consumers that must not see one
/// (minus Add).
///
/// A clip row shares its audio URL with its episode's row, so the episode tombstone
/// (`DELETE /queue?episodeUrl=`) would take every row of that URL. A clip row is removed by its clip id instead.
@MainActor
final class QueueClipRemovalTests: XCTestCase {

    private let episodeId = "ep-1"
    private var episodeAudio: String { "https://example.com/\(episodeId).mp3" }

    override func setUp() async throws {
        try await super.setUp()
        clearPersistedQueue()
    }

    override func tearDown() async throws {
        clearPersistedQueue()
        try await super.tearDown()
    }

    private func clearPersistedQueue() {
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Fixtures

    private func episodeRow(_ id: String = "ep-1") -> QueueItem {
        QueueItem(id: id, title: "Episode \(id)", podcastTitle: "Show", audioUrl: "https://example.com/\(id).mp3",
                  artworkUrl: nil, durationSeconds: 3600, positionSeconds: 0,
                  podcastUrl: "https://example.com/feed", pubDate: nil)
    }

    private func clipRow(_ clipId: String, of episode: String = "ep-1") -> QueueItem {
        let clip = QueueClip(id: clipId, title: "Clip \(clipId)", startSec: 10, endSec: 70, parts: nil, episodeGuid: episode)!
        return QueueItem(id: clip.id, title: "Episode \(episode)", podcastTitle: "Show",
                         audioUrl: "https://example.com/\(episode).mp3", artworkUrl: nil, durationSeconds: 3600,
                         positionSeconds: 0, podcastUrl: "https://example.com/feed", pubDate: nil, queueClip: clip)
    }

    private struct World {
        let audio: AudioManager
        let player: PlayerManager
        let spy: ClipRemovalSpy
    }

    /// A player manager over a recording client. The launch pull `setSyncClient` starts is drained first, so it
    /// cannot rewrite the queue a test then builds.
    private func makeWorld(settings: SettingsManager? = nil) async throws -> World {
        let audio = AudioManager()
        try await audio.awaitQueueRestoration()
        let player = PlayerManager(audioManager: audio)
        player.settingsManager = settings
        let spy = ClipRemovalSpy()
        player.setSyncClient(spy, deviceId: "clip-removal-device")
        await player.playbackSyncTask?.value
        return World(audio: audio, player: player, spy: spy)
    }

    /// Removes a row that is not in the queue and waits for its DELETE to reach the spy. The client calls
    /// are fire-and-forget tasks created in order, so once this one has landed, an earlier call that was
    /// going to happen has too: it turns "no call was made" from a hope into an observation.
    private func barrier(_ world: World) async {
        let row = clipRow("ultra-moment:barrier", of: "barrier-ep")
        world.player.removeClipRow(row)
        _ = await transcriptPoll("barrier clip delete reached the client") {
            await world.spy.clipDeletes.contains { $0.clipId == row.id }
        }
    }

    // MARK: - Removing

    func test_removingAClipRow_sendsOneClipDelete_andNoEpisodeDelete() async throws {
        let w = try await makeWorld()
        let clip = clipRow("ultra-moment:m1")
        w.audio.replaceQueue([episodeRow(), clip])

        w.player.removeFromQueue(clip)
        _ = await transcriptPoll("clip delete reached the client") { await w.spy.clipDeletes.count == 1 }
        await barrier(w)

        let deletes = await w.spy.clipDeletes
        XCTAssertEqual(deletes.filter { $0.clipId != "ultra-moment:barrier" }.map(\.episodeUrl), [clip.audioUrl])
        XCTAssertEqual(deletes.filter { $0.clipId != "ultra-moment:barrier" }.map(\.clipId), [clip.id])
        let episodeDeletes = await w.spy.episodeDeletes
        XCTAssertEqual(episodeDeletes, [], "the episode tombstone would take the episode's own row and its other clips")
        XCTAssertEqual(w.audio.queue.map(\.id), [episodeId], "the clip row left Up Next")
    }

    func test_EDGE_twoClipsAndTheirEpisode_removingOneClip_leavesTheOtherTwo() async throws {
        let w = try await makeWorld()
        let a = clipRow("ultra-moment:a"), b = clipRow("ultra-topic:b")
        w.audio.replaceQueue([a, episodeRow(), b])

        w.player.removeClipRow(a)

        XCTAssertEqual(w.audio.queue.map(\.id), [episodeId, b.id])
        _ = await transcriptPoll("clip delete reached the client") { await w.spy.clipDeletes.count == 1 }
        await barrier(w)
        let deletes = await w.spy.clipDeletes
        XCTAssertEqual(deletes.map(\.clipId).filter { $0 != "ultra-moment:barrier" }, [a.id])
        let episodeDeletes = await w.spy.episodeDeletes
        XCTAssertEqual(episodeDeletes, [], "no episode tombstone: it would take the episode's own row and the other clip")
    }

    func test_removeClipRow_makesNoDelete_whileQueueWritesAreBlocked() async throws {
        let defaults = UserDefaults(suiteName: "clip-removal-blocked-\(UUID().uuidString)")!
        let settings = SettingsManager(defaults: defaults)
        let w = try await makeWorld(settings: settings)
        settings.recordProVerdict(isPro: false, account: nil)
        XCTAssertTrue(w.player.queueWritesBlocked, "precondition: the account is known to be free")
        let clip = clipRow("ultra-moment:m1")
        w.audio.replaceQueue([episodeRow(), clip])

        w.player.removeClipRow(clip)

        XCTAssertEqual(w.audio.queue.map(\.id), [episodeId], "the local drop still happens")
        // Writes are blocked, so even the barrier sends nothing: let the tasks that would have run, run.
        for _ in 0..<50 { await Task.yield() }
        let deletes = await w.spy.clipDeletes
        XCTAssertEqual(deletes.count, 0)
    }

    // MARK: - Mark Done

    func test_markDone_marksOnce_dropsTheRow_andSendsNoDelete() async throws {
        let w = try await makeWorld()
        var done: [String] = []
        w.player.markClipDone = { done.append($0) }
        let clip = clipRow("ultra-moment:m1")
        w.audio.replaceQueue([episodeRow(), clip])

        w.player.markClipRowDone(clip)
        await barrier(w)

        XCTAssertEqual(done, [clip.id], "marked once, by clip id")
        XCTAssertEqual(w.audio.queue.map(\.id), [episodeId])
        let deletes = await w.spy.clipDeletes
        XCTAssertEqual(deletes.map(\.clipId), ["ultra-moment:barrier"], "the server removes the row on the done mark")
        let episodeDeletes = await w.spy.episodeDeletes
        XCTAssertEqual(episodeDeletes, [])
    }

    func test_markQueuedEpisodeAsPlayed_refusesAClipRow() async throws {
        let w = try await makeWorld()
        // A library whose episode shares the clip row's audio URL: marking by that URL would play the episode.
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcast = Podcast(url: "https://example.com/feed", title: "Show")
        let episode = Episode(guid: episodeId, title: "Episode", audioUrl: episodeAudio, durationSeconds: 3600, podcast: podcast)
        container.mainContext.insert(podcast)
        container.mainContext.insert(episode)
        let podcasts = PodcastManager(modelContext: container.mainContext)
        podcasts.subscriptions = [podcast]
        w.player.podcastManager = podcasts
        var done: [String] = []
        w.player.markClipDone = { done.append($0) }
        let clip = clipRow("ultra-moment:m1")
        w.audio.replaceQueue([clip])

        w.player.markQueuedEpisodeAsPlayed(clip)
        await barrier(w)

        XCTAssertEqual(w.audio.queue.map(\.id), [clip.id], "the row stays")
        XCTAssertFalse(episode.isPlayed, "a clip row's episode is not played by marking the clip")
        XCTAssertEqual(done, [])
        let deletes = await w.spy.clipDeletes
        XCTAssertEqual(deletes.map(\.clipId), ["ultra-moment:barrier"], "no client call for the refused row")
        let episodeDeletes = await w.spy.episodeDeletes
        XCTAssertEqual(episodeDeletes, [])
    }

    // MARK: - Clear all

    func test_clearAll_routesClipRowsByTheRemovalAction() async throws {
        for action in [QueueRemovalAction.removeOnly, .removeAndMarkPlayed] {
            let defaults = UserDefaults(suiteName: "clip-removal-clear-\(UUID().uuidString)")!
            let settings = SettingsManager(defaults: defaults)
            settings.queueRemovalAction = action
            let w = try await makeWorld(settings: settings)
            var done: [String] = []
            w.player.markClipDone = { done.append($0) }
            let clip = clipRow("ultra-moment:m1")
            w.audio.replaceQueue([episodeRow(), clip])

            w.player.clearAllQueue()
            _ = await transcriptPoll("[\(action)] episode tombstone reached the client") { await !w.spy.episodeDeletes.isEmpty }
            await barrier(w)

            let clipDeletes = Set(await w.spy.clipDeletes.map(\.clipId)).subtracting(["ultra-moment:barrier"])
            let episodeDeletes = await w.spy.episodeDeletes
            XCTAssertTrue(w.audio.queue.isEmpty, "[\(action)]")
            XCTAssertEqual(episodeDeletes, [episodeAudio], "[\(action)] one tombstone: the clip row adds none of its own")
            if action == .removeAndMarkPlayed {
                XCTAssertEqual(clipDeletes, [], "[\(action)] the done mark removes the row server side")
                XCTAssertEqual(done, [clip.id], "[\(action)] a clip row is marked done, not played")
            } else {
                XCTAssertEqual(clipDeletes, [clip.id], "[\(action)] a clip row is removed by its clip id")
                XCTAssertEqual(done, [], "[\(action)]")
            }
        }
    }

    // MARK: - Episode-only consumers

    func test_episodeOnlyConsumers_skipClipRows() async throws {
        let w = try await makeWorld()
        let clip = clipRow("ultra-moment:m1")
        let episode = episodeRow()
        w.audio.replaceQueue([episode, clip])

        XCTAssertEqual(w.player.queuedEpisodeGuids, [episodeId], "the clip's id is not an episode guid")

        // The local-file and feed-metadata resolvers are episode lookups: they never see a clip row.
        final class Asked { var ids: [String] = [] }
        let localAsked = Asked(), feedAsked = Asked()
        w.audio.rehydrateLocalFileUrls { localAsked.ids.append($0.id); return nil }
        w.audio.rehydrateFeedMetadata { feedAsked.ids.append($0); return nil }
        XCTAssertEqual(localAsked.ids, [episodeId], "rehydrateLocalFileUrls never asks its resolver about a clip row")
        XCTAssertEqual(feedAsked.ids, [episodeId], "rehydrateFeedMetadata never asks its resolver about a clip row")
        XCTAssertEqual(w.audio.queue.map(\.id), [episodeId, clip.id], "and neither drops it")
    }

    /// An episode whose guid is, by a freak of a feed, the clip's id and which is played: the clip row must
    /// still never reach a by-guid lookup, so it is the one thing `clearPlayedEpisodesFromQueue` leaves.
    func test_clearPlayedEpisodesFromQueue_keepsAClipRow_evenWhenAPlayedEpisodeHasItsId() async throws {
        let w = try await makeWorld()
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcast = Podcast(url: "https://example.com/feed", title: "Show")
        let clip = clipRow("ultra-moment:m1")
        for guid in [episodeId, clip.id] {
            let episode = Episode(guid: guid, title: guid, audioUrl: "https://example.com/\(guid).mp3",
                                  durationSeconds: 3600, podcast: podcast)
            episode.isPlayed = true
            container.mainContext.insert(episode)
        }
        container.mainContext.insert(podcast)
        let podcasts = PodcastManager(modelContext: container.mainContext)
        w.audio.replaceQueue([episodeRow(), clip])

        w.player.clearPlayedEpisodesFromQueue(podcastManager: podcasts)

        XCTAssertEqual(w.audio.queue.map(\.id), [clip.id], "the played episode row left; the clip row stayed")
    }

    func test_applyStagedPlayedState_skipsClipRows() throws {
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcast = Podcast(url: "https://example.com/feed", title: "Show")
        let episode = Episode(guid: episodeId, title: "Episode", audioUrl: episodeAudio, durationSeconds: 3600, podcast: podcast)
        container.mainContext.insert(podcast)
        container.mainContext.insert(episode)
        let service = EpisodeActionSyncService(
            modelContext: container.mainContext, subscriptionsProvider: { [podcast] }, syncClientProvider: { nil },
            profileIdProvider: { "clip-removal-staged" }, deviceIdProvider: { "clip-removal" },
            profileTypeProvider: { .yourpodsPro })
        // The server finished the episode. Its clip row names the same audio URL and no episode of its own.
        let window = EpisodeActionSyncService.PulledWindow(
            hidden: [], favorite: [], completed: [CompletedStateChange(guid: episodeAudio)], uncompleted: [],
            hasMore: false, cursor: nil, pulledAt: nil)

        let changed = service.applyStagedPlayedState(window: window, forQueueItems: [clipRow("ultra-moment:m1")], currentItem: nil)

        XCTAssertEqual(changed, 0, "a clip row is not an episode row: it resolves no episode")
        XCTAssertFalse(episode.isPlayed)
    }

    // MARK: - Local drop

    func test_dropClipRowsLocally_makesNoClientCall_andKeepsEpisodeRows() async throws {
        let w = try await makeWorld()
        let a = clipRow("ultra-moment:a"), b = clipRow("ultra-topic:b")
        w.audio.replaceQueue([a, episodeRow(), b, episodeRow("ep-2")])

        w.player.dropClipRowsLocally()
        await barrier(w)

        XCTAssertEqual(w.audio.queue.map(\.id), [episodeId, "ep-2"])
        let deletes = await w.spy.clipDeletes
        XCTAssertEqual(deletes.map(\.clipId), ["ultra-moment:barrier"], "a local drop is not a removal")
        let episodeDeletes = await w.spy.episodeDeletes
        XCTAssertEqual(episodeDeletes, [])
    }

    // MARK: - The wire

    func test_deleteQueueClip_realClientURL() async throws {
        let host = UUID().uuidString.lowercased() + ".example.invalid"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ClipWireProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = YourPodsProClient(baseUrl: "https://" + host, authProvider: TranscriptFixtureAuth(), session: session)
        // An enclosure URL is a whole URL inside a query value, tracking parameters included.
        let enclosure = "https://cdn.example.com/a b.mp3?utm_source=rss&utm_medium=pod"
        let sync: any SyncClient = client   // through the protocol, as PlayerManager calls it

        try await sync.deleteQueueClip(episodeUrl: enclosure, clipId: "ultra-moment:0a1b-2c3d")

        let sent = ClipWireProtocol.records.take(host: host)
        XCTAssertEqual(sent.count, 1)
        let request = try XCTUnwrap(sent.first)
        XCTAssertEqual(request.method, "DELETE")
        XCTAssertEqual(request.path, "/api/yourpods/queue")
        let components = try XCTUnwrap(URLComponents(string: "https://x/?" + (request.query ?? "")))
        XCTAssertEqual(components.queryItems?.count, 2)
        XCTAssertEqual(components.queryItems?.first { $0.name == "episodeUrl" }?.value, enclosure)
        XCTAssertEqual(components.queryItems?.first { $0.name == "clipId" }?.value, "ultra-moment:0a1b-2c3d")
        XCTAssertFalse((request.query ?? "").contains("&utm_medium"),
                       "the enclosure's own & must be percent-encoded, or the server reads a truncated episodeUrl")
        // Both values go through `encodedQueryValue`, byte for byte (the clip id's `:` included).
        let expected = "episodeUrl=\(YourPodsProClient.encodedQueryValue(enclosure) ?? "")&clipId=\(YourPodsProClient.encodedQueryValue("ultra-moment:0a1b-2c3d") ?? "")"
        XCTAssertEqual(request.query, expected)
        XCTAssertTrue(expected.contains("clipId=ultra-moment%3A0a1b-2c3d"), "precondition: the set escapes the colon")
    }

    /// The new `SyncClient` requirement must dispatch to `YourPodsProClient`, not to the protocol's no-op default
    /// (the `getCurrentPlayback` witness class): a mismatched signature compiles and silently sends nothing.
    func test_removeClipRow_throughPlayerManager_reachesTheRealClient() async throws {
        try await withCanonicalPlaybackFixture(played: false) { f in
            let host = UUID().uuidString.lowercased() + ".example.invalid"
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ClipWireProtocol.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            let client = YourPodsProClient(baseUrl: "https://" + host, authProvider: TranscriptFixtureAuth(), session: session)
            await f.connect(client)
            let clip = self.clipRow("ultra-moment:m1")
            f.audio.replaceQueue([self.episodeRow(), clip])

            f.player.removeClipRow(clip)

            var deletes: [ClipWireProtocol.Request] = []
            _ = await transcriptPoll("the DELETE reached the wire") {
                deletes += ClipWireProtocol.records.take(host: host).filter { $0.method == "DELETE" }
                return !deletes.isEmpty
            }
            XCTAssertEqual(deletes.count, 1)
            let request = try XCTUnwrap(deletes.first)
            XCTAssertEqual(request.path, "/api/yourpods/queue")
            let components = try XCTUnwrap(URLComponents(string: "https://x/?" + (request.query ?? "")))
            XCTAssertEqual(components.queryItems?.first { $0.name == "clipId" }?.value, clip.id)
            XCTAssertEqual(components.queryItems?.first { $0.name == "episodeUrl" }?.value, clip.audioUrl)
            XCTAssertEqual(f.audio.queue.map(\.id), [self.episodeId], "the clip row left Up Next")
        }
    }
}

// MARK: - Recording client

private actor ClipRemovalSpy: SyncClient {
    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { false }

    private(set) var clipDeletes: [(episodeUrl: String, clipId: String)] = []
    private(set) var episodeDeletes: [String] = []

    func deleteQueueClip(episodeUrl: String, clipId: String) async throws {
        clipDeletes.append((episodeUrl, clipId))
    }

    func deleteQueueItem(episodeUrl: String) async throws {
        episodeDeletes.append(episodeUrl)
    }

    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        QueueSyncResult(items: items, droppedItems: [])
    }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
}

// MARK: - Wire stub

/// Records each request's method, path and (still percent-encoded) query, per host. The server answers the
/// queue DELETE `204 No Content`; every other route gets the empty-state reply
/// the canonical fixture's launch pulls expect.
private final class ClipWireProtocol: URLProtocol {
    struct Request { let method: String; let path: String; let query: String? }

    // Concurrency-safety: the lock guards the one array; each test reads only its own unique host.
    final class Records: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(host: String, request: Request)] = []
        func append(host: String, _ request: Request) { lock.withLock { entries.append((host, request)) } }
        func take(host: String) -> [Request] {
            lock.withLock {
                let mine = entries.filter { $0.host == host }.map(\.request)
                entries.removeAll { $0.host == host }
                return mine
            }
        }
    }
    static let records = Records()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let method = request.httpMethod ?? "GET"
        Self.records.append(host: url.host ?? "", Request(method: method, path: url.path, query: url.query))
        let status: Int
        let reply: String
        if method == "DELETE" && url.path == "/api/yourpods/queue" {
            status = 204
            reply = ""
        } else if url.path.hasSuffix("/queue/sync") || url.path.hasSuffix("/queue") {
            status = 200
            reply = #"{"queue":[],"version":1}"#
        } else if url.path.hasSuffix("/playback/current") {
            status = 200
            reply = #"{"state":null}"#
        } else {
            status = 200
            reply = #"{"states":[],"timestamp":"fixture-token"}"#
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !reply.isEmpty { client?.urlProtocol(self, didLoad: Data(reply.utf8)) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
