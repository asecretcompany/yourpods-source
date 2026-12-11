import XCTest
@testable import YourPods

/// A clip row on the Pro queue wire: the wire types carry the
/// row's `clip`, every response mapping reads it defensively, and every local rebuild site keys the row by its
/// clip id instead of the episode's guid.
///
/// The rows below are written inline in the shape the server fixture `queue-sync-topic-row.json` will have.
/// They are replaced with the vendored fixture once the server publishes it.
@MainActor
final class QueueClipWireTests: XCTestCase {

    private static let feedUrl = "https://example.com/feed.xml"
    private static let audioUrl = "https://example.com/ep-src.mp3"

    private let topicId = "ultra-topic:3f1c0a52-0000-4000-8000-000000000001"
    private let momentId = "ultra-moment:3f1c0a52-0000-4000-8000-000000000002"

    // MARK: - Decoding the server's rows

    private enum Outcome: Equatable {
        case dropped
        case episodeRow
        case clipRow(id: String, startSec: Int?, endSec: Int?, parts: Int?)
    }

    private func decode(rowClip: String?) throws -> [QueueSyncItem] {
        let clipMember = rowClip.map { #","clip":\#($0)"# } ?? ""
        let body = """
        {"queue":[{"podcast_url":"\(Self.feedUrl)","episode_url":"\(Self.audioUrl)","episode_guid":"ep-src",
        "sort_order":1,"title":"Episode","position_sec":0\(clipMember)}],"version":3}
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let response = try decoder.decode(ProQueueResponse.self, from: Data(body.utf8))
        return response.queue.compactMap(QueueSyncItem.init)
    }

    private func outcome(of items: [QueueSyncItem]) -> Outcome {
        guard let item = items.first else { return .dropped }
        guard let clip = item.clip else { return .episodeRow }
        return .clipRow(id: clip.id, startSec: clip.startSec, endSec: clip.endSec, parts: clip.parts?.count)
    }

    func test_EDGE_serverClipShapes_neverBecomeAnEpisodeRow() throws {
        let topic = #"{"id":"\#(topicId)","title":"On pricing","startSec":110,"endSec":2100,"parts":[{"startSec":110,"endSec":420},{"startSec":1800,"endSec":2100}]}"#
        let cases: [(name: String, clip: String?, expected: Outcome)] = [
            ("the fixture topic row", topic, .clipRow(id: topicId, startSec: 110, endSec: 2100, parts: 2)),
            ("snake_case keys inside clip",
             #"{"id":"\#(topicId)","start_sec":110,"end_sec":2100}"#,
             .clipRow(id: topicId, startSec: 110, endSec: 2100, parts: nil)),
            ("a float second rounds down",
             #"{"id":"\#(momentId)","title":"m","startSec":110.7,"endSec":420.9}"#,
             .clipRow(id: momentId, startSec: 110, endSec: 420, parts: nil)),
            ("a partial clip keeps its id", #"{"id":"\#(momentId)"}"#,
             .clipRow(id: momentId, startSec: nil, endSec: nil, parts: nil)),
            ("an unreadable range reads nil, the clip stays",
             #"{"id":"\#(momentId)","startSec":"soon","endSec":1e30}"#,
             .clipRow(id: momentId, startSec: nil, endSec: nil, parts: nil)),
            ("unreadable parts read nil, the clip stays",
             #"{"id":"\#(topicId)","startSec":1,"endSec":9,"parts":[{"startSec":"a","endSec":2}]}"#,
             .clipRow(id: topicId, startSec: 1, endSec: 9, parts: nil)),
            ("an empty clip object has no id", "{}", .dropped),
            ("an empty id", #"{"id":""}"#, .dropped),
            ("a numeric id", #"{"id":5}"#, .dropped),
            ("a string clip", #""x""#, .dropped),
            ("an array clip", "[]", .dropped),
            ("a null clip is an episode row", "null", .episodeRow),
            ("no clip key is an episode row", nil, .episodeRow),
        ]
        for c in cases {
            XCTAssertEqual(outcome(of: try decode(rowClip: c.clip)), c.expected, c.name)
        }
    }

    func test_serverTopicRow_keepsItsPartsInOrder() throws {
        let items = try decode(rowClip: #"{"id":"\#(topicId)","title":"On pricing","startSec":110,"endSec":2100,"parts":[{"startSec":110,"endSec":420},{"startSec":1800,"endSec":2100}]}"#)
        XCTAssertEqual(items.first?.clip?.parts,
                       [QueueClipPart(startSec: 110, endSec: 420), QueueClipPart(startSec: 1800, endSec: 2100)])
        XCTAssertEqual(items.first?.clip?.title, "On pricing")
    }

    // MARK: - The row key and the local clip

    func test_rowKey_isTheClipId_elseTheGuid_elseTheUrl() {
        func row(guid: String?, clip: QueueSyncClip?) -> QueueSyncItem {
            QueueSyncItem(podcastUrl: Self.feedUrl, episodeUrl: Self.audioUrl, episodeGuid: guid,
                          sortOrder: 1, positionSec: 0, clip: clip)
        }
        XCTAssertEqual(QueueRowKey.of(row(guid: "g", clip: QueueSyncClip(id: topicId))), topicId)
        XCTAssertEqual(QueueRowKey.of(row(guid: "g", clip: nil)), "g")
        XCTAssertEqual(QueueRowKey.of(row(guid: nil, clip: nil)), Self.audioUrl)
    }

    func test_EDGE_queueClipFromSync_partialClipKeepsEmptyTitleAndZeros_unknownPrefixIsNil() throws {
        let partial = try XCTUnwrap(QueueClip(sync: QueueSyncClip(id: momentId), episodeGuid: "g"))
        XCTAssertEqual(partial.kind, .moment)
        XCTAssertEqual(partial.title, "")
        XCTAssertEqual(partial.startSec, 0)
        XCTAssertEqual(partial.endSec, 0)
        XCTAssertEqual(partial.episodeGuid, "g")

        let full = try XCTUnwrap(QueueClip(
            sync: QueueSyncClip(id: topicId, title: "T", startSec: 110, endSec: 2100,
                                parts: [QueueClipPart(startSec: 110, endSec: 2100)]),
            episodeGuid: nil))
        XCTAssertEqual(full.kind, .topic)
        XCTAssertEqual(full.parts?.count, 1)
        XCTAssertNil(full.episodeGuid)

        XCTAssertNil(QueueClip(sync: QueueSyncClip(id: "clip-9"), episodeGuid: "g"), "no known prefix")
    }

    // MARK: - The real client

    private final class StubProtocol: URLProtocol {
        // Concurrency-safety: written on the main actor before a request starts and read by URLSession's loading
        // thread only while that request is in flight. Tests in this class run serially.
        nonisolated(unsafe) static var responseBody = Data()
        nonisolated(unsafe) static var lastRequestBody = Data()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            if let stream = request.httpBodyStream {
                stream.open()
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&buffer, maxLength: buffer.count)
                    if n <= 0 { break }
                    data.append(buffer, count: n)
                }
                stream.close()
                Self.lastRequestBody = data
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.responseBody)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private final class StubAuth: AuthProvider, @unchecked Sendable {
        var isAuthenticated: Bool { true }
        var currentUserEmail: String? { "t@example.com" }
        func signIn(email: String, password: String) async throws -> String { "tok" }
        func createUser(email: String, password: String) async throws -> String { "tok" }
        func getValidToken() async throws -> String { "tok" }
        func signOut() async {}
    }

    private func makeClient() -> YourPodsProClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: StubAuth(),
                                 session: URLSession(configuration: config))
    }

    private var mixedQueueBody: Data {
        Data("""
        {"queue":[
          {"podcast_url":"\(Self.feedUrl)","episode_url":"\(Self.audioUrl)","episode_guid":"ep-src","sort_order":1,"title":"Episode"},
          {"podcast_url":"\(Self.feedUrl)","episode_url":"\(Self.audioUrl)","episode_guid":"ep-src","sort_order":2,"clip":"broken"},
          {"podcast_url":"\(Self.feedUrl)","episode_url":"\(Self.audioUrl)","episode_guid":"ep-src","sort_order":3,
           "clip":{"id":"\(topicId)","title":"On pricing","startSec":110,"endSec":2100,
                   "parts":[{"startSec":110,"endSec":420},{"startSec":1800,"endSec":2100}]}}
        ],"version":3}
        """.utf8)
    }

    func test_clientPull_dropsAnUnreadableClipRow_andKeepsTheClip() async throws {
        StubProtocol.responseBody = mixedQueueBody
        let pulled = try await makeClient().getQueueWithVersion()
        XCTAssertEqual(pulled.items.map(\.sortOrder), [1, 3], "the unreadable clip row never becomes an episode row")
        XCTAssertNil(pulled.items.first?.clip)
        XCTAssertEqual(pulled.items.last?.clip?.id, topicId)
        XCTAssertEqual(pulled.items.last?.clip?.parts?.count, 2)
        XCTAssertEqual(pulled.version, 3)
    }

    func test_clientSyncQueue_responseCarriesTheClip_andTheRequestSendsIt() async throws {
        StubProtocol.responseBody = mixedQueueBody
        StubProtocol.lastRequestBody = Data()
        let pushed = [
            QueueSyncItem(podcastUrl: Self.feedUrl, episodeUrl: Self.audioUrl, episodeGuid: "ep-src",
                          sortOrder: 1, positionSec: 0),
            QueueSyncItem(podcastUrl: Self.feedUrl, episodeUrl: Self.audioUrl, episodeGuid: "ep-src",
                          sortOrder: 2, positionSec: 0, clip: QueueSyncClip(id: topicId)),
        ]
        let result = try await makeClient().syncQueue(items: pushed, baseVersion: 2)

        XCTAssertEqual(result.items.map(\.sortOrder), [1, 3])
        XCTAssertEqual(result.items.last?.clip?.id, topicId)

        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: StubProtocol.lastRequestBody) as? [String: Any])
        let items = try XCTUnwrap(body["items"] as? [[String: Any]])
        XCTAssertNil(items[0]["clip"], "an episode row sends no clip key")
        XCTAssertEqual((items[1]["clip"] as? [String: Any])?["id"] as? String, topicId)
    }

    // MARK: - The server's fixtures

    private func fixtureData(_ name: String) throws -> Data {
        try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "json")))
    }

    /// The `GET /queue?clips=1&topics=1` answer after the canonical push, through the real client: the episode's own row, then
    /// a moment row and a topic row, each a clip row keyed by its clip id.
    func test_theClipsResponseFixture_decodesIntoAnEpisodeRowAMomentRowAndATopicRow() async throws {
        StubProtocol.responseBody = try fixtureData("queue-clips-response")
        let pulled = try await makeClient().getQueueWithVersion()

        XCTAssertEqual(pulled.version, 8)
        XCTAssertEqual(pulled.items.map(\.sortOrder), [0, 1, 2])
        XCTAssertNil(pulled.items[0].clip, "the episode's own row has no clip")
        XCTAssertEqual(pulled.items[0].episodeGuid, "ep-412")
        let moment = try XCTUnwrap(pulled.items[1].clip)
        XCTAssertEqual(moment.id, "ultra-moment:3b9e5c1a-72d4-4f08-8a6e-1c4d9b0f2e57")
        XCTAssertEqual([moment.title, moment.startSec.map(String.init), moment.endSec.map(String.init)], ["Lasers in, fusion out", "300", "360"])
        XCTAssertNil(moment.parts)
        let topic = try XCTUnwrap(pulled.items[2].clip)
        XCTAssertEqual(topic.id, "ultra-topic:c1a7e0b2-5d3f-4a96-b8e4-7f2a9d6c4b31")
        XCTAssertEqual(topic.parts, [QueueClipPart(startSec: 100, endSec: 400), QueueClipPart(startSec: 1700, endSec: 2000)])
        // Each clip row becomes a clip row locally: the kind comes from the id's prefix, and the row keeps the episode's guid.
        let local = try pulled.items.dropFirst().map {
            try XCTUnwrap(QueueClip(sync: try XCTUnwrap($0.clip), episodeGuid: $0.episodeGuid))
        }
        XCTAssertEqual(local.map(\.kind), [.moment, .topic])
        XCTAssertEqual(local.map(\.episodeGuid), ["ep-412", "ep-412"])
    }

    /// The `GET /queue?enrich=cached` answer, through the real client:
    /// one row the server holds warm (a feed read it in the last 10 minutes, so it carries `duration` and `pubDate`) and one it
    /// does not. The cold row lacks exactly those two feed-derived keys. `positionSec`, `durationSec` and `nowPlaying` come from
    /// `playback_states`, which `enrich` does not touch, so the cold row still has them.
    ///
    /// The client models neither `pubDate` nor `nowPlaying` (`ProQueueItem` reads no such key), so their absence cannot be read as
    /// zero or as a change. `duration` and `durationSec` both land in `QueueSyncItem.durationSec`, `durationSec` first
    /// (`ProQueueItem.init(from:)`), so the model alone cannot tell a cold row from a warm one; the file is read raw for that half.
    func test_theEnrichCachedFixture_warmRowCarriesAFeedDuration_coldRowDoesNot_andKeepsItsPlaybackStateFields() async throws {
        let body = try fixtureData("queue-enrich-cached-response")

        // The wire, read from the file rather than through the client's model.
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let rows = try XCTUnwrap(wire["queue"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 2)
        let (warmWire, coldWire) = (rows[0], rows[1])
        XCTAssertEqual(warmWire["duration"] as? Int, 3600)
        XCTAssertEqual(warmWire["pubDate"] as? String, "2026-10-05T07:00:00Z")
        XCTAssertTrue(["positionSec", "durationSec", "nowPlaying"].allSatisfy { warmWire[$0] == nil },
                      "the warm row has no playback state in this fixture")
        XCTAssertNil(coldWire["duration"], "a cold row has no feed duration")
        XCTAssertNil(coldWire["pubDate"], "and no pubDate")
        XCTAssertEqual(coldWire["positionSec"] as? Int, 610)
        XCTAssertEqual(coldWire["durationSec"] as? Int, 2700)
        XCTAssertEqual(coldWire["nowPlaying"] as? Bool, false)

        // What the real client makes of it.
        StubProtocol.responseBody = body
        let pulled = try await makeClient().getQueueWithVersion(declaration: .declared)

        XCTAssertEqual(pulled.version, 7)
        XCTAssertEqual(pulled.items.map(\.episodeGuid), ["ep-412", "ns-88"])
        XCTAssertEqual(pulled.items.map(\.sortOrder), [1, 2])
        let (warm, cold) = (pulled.items[0], pulled.items[1])
        XCTAssertEqual(warm.durationSec, 3600, "the warm row's feed duration")
        XCTAssertNil(warm.positionSec)
        XCTAssertEqual(cold.positionSec, 610, "the cold row keeps its playback-state position")
        XCTAssertEqual(cold.durationSec, 2700, "and its playback-state length, which is what the model reads when `duration` is absent")
        // Unchanged by enrich: the stored title, show and artwork.
        XCTAssertEqual(pulled.items.map(\.title), ["412: The Long Road to Fusion", "88: Graveyard Hours"])
        XCTAssertEqual(pulled.items.map(\.podcastTitle), ["The Long Road", "Night Shift"])
        XCTAssertEqual(pulled.items.map(\.artworkUrl), ["https://cdn.example.com/long-road.jpg", "https://cdn.example.com/night-shift.jpg"])
    }

    /// The `POST /queue/sync` answer to the canonical push with a fourth, unknown clip: the stored rows come back, and the
    /// `clip_not_found` entry decodes with the clip id it names (additive: the server sets `clipId` on every dropped clip or topic).
    func test_theClipsSyncResponseFixture_decodesTheRowsAndTheDroppedClipEntryWithItsClipId() async throws {
        StubProtocol.responseBody = try fixtureData("queue-sync-clips-response")
        let result = try await makeClient().syncQueue(items: [], baseVersion: 7, declaration: .declared)

        XCTAssertEqual(result.version, 8)
        XCTAssertEqual(result.items.map { $0.clip?.id }, [nil, "ultra-moment:3b9e5c1a-72d4-4f08-8a6e-1c4d9b0f2e57",
                                                            "ultra-topic:c1a7e0b2-5d3f-4a96-b8e4-7f2a9d6c4b31"])
        let dropped = try XCTUnwrap(result.droppedItems.first)
        XCTAssertEqual(result.droppedItems.count, 1)
        XCTAssertEqual(dropped.reason, "clip_not_found")
        XCTAssertEqual(dropped.episodeUrl, "https://cdn.example.com/411.mp3")
        XCTAssertEqual(dropped.guid, "")
        XCTAssertEqual(dropped.clipId, "ultra-moment:f0b8a3d6-1c27-4e95-9a4b-6d3e8c1f5a72")
    }

    /// An entry from a server that predates `clipId` (and every episode entry) has none, and still decodes. The body is the
    /// server's own `queue-sync-response.json` (it carries the `version`): a plain episode push answered with the stored rows and one over-cap entry. This test used to decode an
    /// inline copy of it.
    func test_theSyncResponseFixture_decodesTheVersionTheRowsAndAnEntryWithoutAClipId() async throws {
        StubProtocol.responseBody = try ServerFixtures.data("queue-sync-response")
        let result = try await makeClient().syncQueue(items: [], baseVersion: 6)

        XCTAssertEqual(result.version, 7, "the version the next push's baseVersion carries")
        XCTAssertEqual(result.items.map(\.episodeGuid), ["guid-ep1", "guid-ep2"])
        XCTAssertEqual(result.items.map(\.sortOrder), [0, 1])
        XCTAssertEqual(result.droppedItems.count, 1)
        XCTAssertNil(result.droppedItems.first?.clipId)
        XCTAssertEqual(result.droppedItems.first?.reason, "capped")
        XCTAssertEqual(result.droppedItems.first?.episodeUrl, "https://cdn.example.com/ep201.mp3")
        XCTAssertEqual(result.droppedItems.first?.guid, "guid-ep201")

        XCTAssertEqual(result.items.first?.title, "Episode One", "a known title is kept as sent")
        XCTAssertEqual(result.items.first?.artworkUrl, "https://img.example.com/art.jpg")
        XCTAssertNil(result.items.last?.title, "\"\" is the server's unknown: it must never blank a local twin's title")
        XCTAssertNil(result.items.last?.podcastTitle)
        XCTAssertNil(result.items.last?.artworkUrl)
    }

    /// `present` applies to each spelling before the fallback: a blank `artworkUrl` must not hide a real `artUrl`.
    func test_aBlankArtworkUrl_fallsBackToArtUrl_andBlankEverywhereIsUnknown_table() throws {
        let row = #"{"podcastUrl":"https://f.example.com/feed.xml","episodeUrl":"https://f.example.com/e.mp3","sortOrder":0,%@}"#
        let rows: [(name: String, keys: String, expected: String?)] = [
            ("a blank artworkUrl falls back to artUrl", #""artworkUrl":"","artUrl":"https://img.example.com/a.jpg""#, "https://img.example.com/a.jpg"),
            ("blank under both spellings is unknown", #""artworkUrl":"  ","artUrl":"""#, nil),
            ("a known artworkUrl wins over artUrl", #""artworkUrl":"https://img.example.com/w.jpg","artUrl":"https://img.example.com/a.jpg""#,
             "https://img.example.com/w.jpg"),
        ]
        for r in rows {
            let item = try JSONDecoder().decode(ProQueueItem.self, from: Data(String(format: row, r.keys).utf8))
            XCTAssertEqual(item.artworkUrl, r.expected, r.name)
        }
    }

    // MARK: - The rebuild sites

    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!

    override func setUp() async throws {
        try await super.setUp()
        clearDefaults()
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        playerManager = PlayerManager(audioManager: audioManager)
    }

    override func tearDown() async throws {
        playerManager = nil
        audioManager = nil
        clearDefaults()
        try await super.tearDown()
    }

    private func clearDefaults() {
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition",
                    "proQueueSyncCompleted", "proQueueSyncServerGuids", "proQueueVersion"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func episodeRow(order: Int) -> QueueSyncItem {
        QueueSyncItem(podcastUrl: Self.feedUrl, episodeUrl: Self.audioUrl, episodeGuid: "ep-src",
                      sortOrder: order, positionSec: 0, title: "Episode", podcastTitle: "Podcast")
    }

    private func clipRow(order: Int, id: String? = nil) -> QueueSyncItem {
        QueueSyncItem(podcastUrl: Self.feedUrl, episodeUrl: Self.audioUrl, episodeGuid: "ep-src",
                      sortOrder: order, positionSec: 0, title: "Episode", podcastTitle: "Podcast",
                      clip: QueueSyncClip(id: id ?? topicId, title: "On pricing", startSec: 110, endSec: 2100,
                                          parts: [QueueClipPart(startSec: 110, endSec: 420),
                                                  QueueClipPart(startSec: 1800, endSec: 2100)]))
    }

    private func filler(_ id: String) -> QueueItem {
        QueueItem(id: id, title: "Filler", podcastTitle: "Podcast", audioUrl: "https://example.com/\(id).mp3",
                  artworkUrl: nil, durationSeconds: 60, podcastUrl: Self.feedUrl, pubDate: nil)
    }

    func test_buildQueueItemFromSyncItem_carriesTheClip_andTakesTheClipIdAsTheRowId() async throws {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        // The episode's own row, a topic of it, and a clip no build of this app can name.
        await spy.setServerQueue([episodeRow(order: 1), clipRow(order: 2), clipRow(order: 3, id: "clip-9")])
        playerManager.setSyncClient(spy, deviceId: "test-device")
        XCTAssertTrue(audioManager.queue.isEmpty)
        XCTAssertNil(audioManager.currentItem)

        _ = await playerManager.syncQueueWithServer()

        XCTAssertEqual(audioManager.queue.map(\.id), ["ep-src", topicId],
                       "the clip row is its own row, keyed by its clip id; the unknown prefix is dropped")
        let clipItem = try XCTUnwrap(audioManager.queue.last)
        XCTAssertTrue(clipItem.isClipRow)
        XCTAssertEqual(clipItem.id, clipItem.queueClip?.id)
        XCTAssertEqual(clipItem.queueClip?.kind, .topic)
        XCTAssertEqual(clipItem.queueClip?.episodeGuid, "ep-src")
        XCTAssertEqual(clipItem.queueClip?.parts?.count, 2)
        XCTAssertEqual(clipItem.queueClip?.title, "On pricing")
        XCTAssertEqual(clipItem.audioUrl, Self.audioUrl)
        XCTAssertFalse(audioManager.queue[0].isClipRow, "the episode's own row stays an episode row")
    }

    /// A clip that decodes but names no known kind must be dropped at every rebuild site, never rebuilt as
    /// an episode row. Step 2b and Step 4 each get a run in which only that site can see the bad row; the
    /// fresh-device site is covered by the test above.
    func test_EDGE_anUnrecognisedClip_isDroppedAtStep2bAndAtStep4() async throws {
        let badUrl = "https://example.com/ep-bad.mp3"
        func badRow() -> QueueSyncItem {
            QueueSyncItem(podcastUrl: Self.feedUrl, episodeUrl: badUrl, episodeGuid: "ep-bad", sortOrder: 2,
                          positionSec: 0, title: "Bad", podcastTitle: "Podcast",
                          clip: QueueSyncClip(id: "ultra-chapter:x", title: "Chapter", startSec: 1, endSec: 9))
        }
        func isBad(_ guid: String?, _ url: String) -> Bool { guid == "ultra-chapter:x" || guid == "ep-bad" || url == badUrl }
        let keep = episodeRow(order: 1)

        // Step 2b: only the pull holds the bad row, so what Step 3 pushes shows what the merge built.
        do {
            let spy = QueueFlowSpy()
            await spy.setSupportsQueue(true)
            await spy.setServerQueue([keep, badRow()])
            await spy.setSyncResponse([keep])
            playerManager.setSyncClient(spy, deviceId: "test-device")
            audioManager.replaceQueue([filler("ep-other")])
            _ = await playerManager.syncQueueWithServer()
            let pushed = await spy.syncedQueueItems
            XCTAssertFalse(pushed.isEmpty, "precondition: the sync pushed")
            XCTAssertFalse(pushed.contains { isBad($0.episodeGuid, $0.episodeUrl) },
                           "Step 2b made an episode row out of an unrecognised clip row")
            XCTAssertFalse(audioManager.queue.contains { isBad($0.id, $0.audioUrl) })
        }

        // Step 4: the pull is clean and only the push response holds the bad row.
        do {
            audioManager.replaceQueue([])
            clearDefaults()
            let spy = QueueFlowSpy()
            await spy.setSupportsQueue(true)
            await spy.setServerQueue([keep])
            await spy.setSyncResponse([keep, badRow()])
            playerManager.setSyncClient(spy, deviceId: "test-device")
            audioManager.replaceQueue([filler("ep-other")])
            _ = await playerManager.syncQueueWithServer()
            XCTAssertTrue(audioManager.queue.contains { $0.id == "ep-src" }, "precondition: the adopt ran")
            XCTAssertFalse(audioManager.queue.contains { isBad($0.id, $0.audioUrl) },
                           "Step 4 made an episode row out of an unrecognised clip row")
        }
    }

    func test_aServerClipRow_mergesIn_besideTheEpisodesOwnRow() async throws {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        let server = [episodeRow(order: 1), clipRow(order: 2)]
        await spy.setServerQueue(server)
        await spy.setSyncResponse(server)
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let own = QueueItem(id: "ep-src", title: "Episode", podcastTitle: "Podcast", audioUrl: Self.audioUrl,
                        artworkUrl: nil, durationSeconds: 60, podcastUrl: Self.feedUrl, pubDate: nil)
        audioManager.replaceQueue([filler("ep-other"), own])

        _ = await playerManager.syncQueueWithServer()

        let ids = audioManager.queue.map(\.id)
        XCTAssertEqual(ids.filter { $0 == "ep-src" }.count, 1, "the episode row is not duplicated")
        XCTAssertEqual(ids.filter { $0 == topicId }.count, 1, "the clip row is not mistaken for the episode row")
        let clipItem = try XCTUnwrap(audioManager.queue.first { $0.id == topicId })
        XCTAssertEqual(clipItem.queueClip?.id, topicId)
        XCTAssertEqual(clipItem.queueClip?.episodeGuid, "ep-src")
        XCTAssertNil(audioManager.queue.first { $0.id == "ep-src" }?.queueClip)
    }
}
