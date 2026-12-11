import XCTest
import SwiftData
@testable import YourPods

/// `POST /playback/sync` rows carry the episode's title, its show's title and its artwork URL,
/// so the web player can list the episode a listener played on this device.
///
/// The bodies are compared with the server's own fixture, `playback-sync-request.json` (vendored in
/// `Fixtures/`), through the real `YourPodsProClient` held as `any SyncClient`: a signature that stops witnessing
/// the requirement would dispatch to the no-op default and send nothing, and an encoder built inside a test proves nothing
/// about the one the client uses. This endpoint stays on the shared snake_case encoder in both its single and its array
/// form (one casing per body), so the fixture's `legacySnake` is the body to match; the handler reads `canonical`'s
/// spelling the same way.
@MainActor
final class PlaybackSyncFixtureTests: XCTestCase {

    // MARK: - Transport

    private final class CapturingProtocol: URLProtocol {
        nonisolated(unsafe) static var bodies: [Data] = []
        /// The method, path and query of every request, in order: held against the fixture's `endpoint`.
        nonisolated(unsafe) static var endpoints: [(method: String, path: String, query: String?)] = []
        nonisolated(unsafe) static var responseBody = Data(#"{"message":"synced","count":0,"accepted":[],"conflicts":[]}"#.utf8)

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            Self.endpoints.append((request.httpMethod ?? "", request.url?.path ?? "", request.url?.query))
            if let stream = request.httpBodyStream {
                stream.open()
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 1024)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buffer, maxLength: buffer.count)
                    if read > 0 { data.append(buffer, count: read) }
                }
                stream.close()
                Self.bodies.append(data)
            } else if let body = request.httpBody {
                Self.bodies.append(body)
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.responseBody)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private static let keys: Set<String> = ["title", "podcast_title", "art_url"]
    private let profileId = "playback-fixture-profile"
    private let feedUrl = "https://feeds.example.com/show.xml"

    private var client: (any SyncClient)!
    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!

    override func setUp() async throws {
        try await super.setUp()
        CapturingProtocol.bodies = []
        CapturingProtocol.endpoints = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CapturingProtocol.self]
        client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: StubAuthProvider(),
                                   session: URLSession(configuration: config))
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        manager = PodcastManager(modelContext: context)
        activateYourPodsTestProfile(id: profileId, on: manager)   // completions queue only for a YourPods profile (audit 05.15)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "activeProfileId")
        UserDefaults.standard.removeObject(forKey: "serverProfiles")
        try? FileManager.default.removeItem(at: EpisodeActionSyncService.completionOutboxFileURL(forProfile: profileId))
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            try? FileManager.default.removeItem(at: appSupport.appendingPathComponent("pendingActionOutbox.json"))
        }
        CapturingProtocol.bodies = []
        client = nil; manager = nil; context = nil; container = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func legacySnake() throws -> [String: Any] {
        try XCTUnwrap(ServerFixtures.object("playback-sync-request")["legacySnake"] as? [String: Any])
    }

    /// A request that never happened is a failure, not a skip: the real client is held as `any SyncClient` to catch a
    /// signature that stopped witnessing the requirement, and that dispatches to the no-op default and sends nothing.
    private func capturedBody(_ index: Int) throws -> Data {
        try XCTUnwrap(CapturingProtocol.bodies.indices.contains(index) ? CapturingProtocol.bodies[index] : nil,
                      "no request body captured: the client never reached the network (a signature that stopped witnessing SyncClient.syncPlayback?)")
    }

    private func sentObject(_ index: Int = 0) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: try capturedBody(index)) as? [String: Any], "the body is not a JSON object")
    }

    private func sentArray(_ index: Int = 0) throws -> [[String: Any]] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: try capturedBody(index)) as? [[String: Any]], "the body is not a JSON array")
    }

    /// Request `index` went to the endpoint `playback-sync-request.json` names. `assertMatchesCanonical` compares bodies only.
    private func assertSentToTheFixturesEndpoint(_ index: Int = 0, file: StaticString = #filePath, line: UInt = #line) throws {
        let request = try XCTUnwrap(CapturingProtocol.endpoints.indices.contains(index) ? CapturingProtocol.endpoints[index] : nil,
                                    "no request captured", file: file, line: line)
        XCTAssertNil(ServerFixtures.endpointMismatch(fixture: "playback-sync-request", method: request.method, path: request.path,
                                                     query: request.query), file: file, line: line)
    }

    private func assertSnake(_ body: [String: Any], _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        for key in body.keys {
            XCTAssertEqual(key, key.lowercased(), "\(message): \(key) is not snake_case", file: file, line: line)
        }
    }

    private let fixtureMetadata = PlaybackRowMetadata(title: "Episode 42", podcastTitle: "Example Show",
                                                      artUrl: "https://cdn.example.com/art.jpg")

    @discardableResult
    private func push(rowMetadata: PlaybackRowMetadata?) async throws -> ProPlaybackSyncResponse? {
        try await client.syncPlayback(
            podcastUrl: feedUrl, episodeUrl: "https://cdn.example.com/ep-42.mp3", episodeGuid: "ep-42-guid",
            positionSec: 828, durationSec: 3600, nowPlaying: false, completed: false, deviceId: "yourpods-ios",
            clientUpdatedAt: ISO8601DateFormatter().date(from: "2026-07-30T02:00:00Z"), baseVersion: 0, metadata: rowMetadata)
    }

    // MARK: - The single form

    /// The server's own example of this body. The metadata keys are the three this task adds; every other key was already
    /// sent, so a missing, extra or renamed key anywhere in the body fails here.
    func test_syncPlayback_encodesTheFixturesLegacySnakeBody() async throws {
        try await push(rowMetadata: fixtureMetadata)

        let sent = try sentObject()
        ServerFixtures.assertMatchesCanonical(sent, try legacySnake(), instantKeys: ["client_updated_at"],
                                              allowedExtraKeys: [], allowedMissingKeys: [], file: #filePath, line: #line)
        assertSnake(sent, "single form")
        try assertSentToTheFixturesEndpoint()
    }

    /// The batch an outbox flush sends (`uploadEpisodeActionsRecordingVersions`) is built from gPodder-shaped actions,
    /// which have no title, show or artwork, so its items carry none of the three keys and stay inside the fixture's keys.
    func test_uploadEpisodeActions_itemsAreSnakeCase() async throws {
        let allowed = Set(try legacySnake().keys)
        let action = EpisodeAction(podcast: feedUrl, episode: "https://cdn.example.com/ep-42.mp3", guid: "ep-42-guid", action: "play",
                                   timestamp: 1_785_376_800, position: 828, started: 0, total: 3600, device: "yourpods-ios")

        _ = try await client.uploadEpisodeActions([action])

        let items = try sentArray()
        XCTAssertEqual(items.count, 1)
        for item in items {
            XCTAssertTrue(Set(item.keys).isSubset(of: allowed), "keys outside the fixture's: \(Set(item.keys).subtracting(allowed).sorted())")
            XCTAssertTrue(Set(item.keys).isDisjoint(with: Self.keys), "an EpisodeAction has no metadata to send")
            assertSnake(item, "uploaded action")
        }
    }

    // MARK: - The array form

    func test_syncPlaybackBatch_itemsCarryTheirMetadata_inTheFixturesSpelling() async throws {
        let allowed = Set(try legacySnake().keys)
        let second = PlaybackRowMetadata(title: "Episode 43", podcastTitle: "Example Show", artUrl: "https://cdn.example.com/art-43.jpg")
        let items = [
            ProPlaybackSyncRequest(podcastUrl: feedUrl, episodeUrl: "https://cdn.example.com/ep-42.mp3", episodeGuid: "ep-42-guid",
                                   positionSec: 3600, durationSec: 3600, nowPlaying: false, completed: true, deviceId: "yourpods-ios",
                                   clientUpdatedAt: Date(timeIntervalSince1970: 1_785_376_800), baseVersion: nil,
                                   title: fixtureMetadata.title, podcastTitle: fixtureMetadata.podcastTitle, artUrl: fixtureMetadata.artUrl),
            ProPlaybackSyncRequest(podcastUrl: feedUrl, episodeUrl: "https://cdn.example.com/ep-43.mp3", episodeGuid: "ep-43-guid",
                                   positionSec: 3600, durationSec: 3600, nowPlaying: false, completed: true, deviceId: "yourpods-ios",
                                   clientUpdatedAt: Date(timeIntervalSince1970: 1_785_376_801), baseVersion: nil,
                                   title: second.title, podcastTitle: second.podcastTitle, artUrl: second.artUrl),
        ]

        _ = try await client.syncPlaybackBatch(items)

        let sent = try sentArray()
        XCTAssertEqual(sent.count, 2)
        for (item, metadata) in zip(sent, [fixtureMetadata, second]) {
            XCTAssertTrue(Set(item.keys).isSubset(of: allowed), "keys outside the fixture's: \(Set(item.keys).subtracting(allowed).sorted())")
            XCTAssertEqual(item["title"] as? String, metadata.title)
            XCTAssertEqual(item["podcast_title"] as? String, metadata.podcastTitle)
            XCTAssertEqual(item["art_url"] as? String, metadata.artUrl)
            assertSnake(item, "array form")
        }
        try assertSentToTheFixturesEndpoint()
    }

    // MARK: - Absent and empty

    /// A queue item rebuilt from a server row with no title carries the placeholder the rebuild uses (`WireString`), which is
    /// not the episode's name; the server writes any non-empty title over the stored one, so it is never sent.
    private func placeholderItem(title: String, podcastTitle: String) -> QueueItem {
        QueueItem(id: "ph-1", title: title, podcastTitle: podcastTitle, audioUrl: "https://cdn.example.com/ep-42.mp3",
                  artworkUrl: "https://cdn.example.com/art.jpg", durationSeconds: 3600, positionSeconds: 0,
                  podcastUrl: feedUrl, pubDate: nil)
    }

    /// An empty string says nothing, and a `null` or an empty `title` on the row would blank what a better-informed device
    /// already put there; a placeholder name says something false. Each of the three is a key that is either present with
    /// text or absent, in both forms.
    func test_emptyMetadataStrings_areOmitted() async throws {
        let rows: [(name: String, rowMetadata: PlaybackRowMetadata?, present: Set<String>)] = [
            ("no metadata", nil, []),
            ("all three nil", PlaybackRowMetadata(title: nil, podcastTitle: nil, artUrl: nil), []),
            ("all three empty", PlaybackRowMetadata(title: "", podcastTitle: "", artUrl: ""), []),
            ("only a title", PlaybackRowMetadata(title: "Episode 42", podcastTitle: "", artUrl: nil), ["title"]),
            ("a show and artwork, no title", PlaybackRowMetadata(title: "", podcastTitle: "Example Show", artUrl: "https://cdn.example.com/art.jpg"),
             ["podcast_title", "art_url"]),
            ("a placeholder episode title, a real show", PlaybackRowMetadata(placeholderItem(title: WireString.unknownEpisode, podcastTitle: "Example Show")),
             ["podcast_title", "art_url"]),
            ("a real title, a placeholder show", PlaybackRowMetadata(placeholderItem(title: "Episode 42", podcastTitle: WireString.unknownPodcast)),
             ["title", "art_url"]),
            ("both placeholders", PlaybackRowMetadata(placeholderItem(title: WireString.unknownEpisode, podcastTitle: WireString.unknownPodcast)),
             ["art_url"]),
            ("a real title and show", PlaybackRowMetadata(placeholderItem(title: "Episode 42", podcastTitle: "Example Show")),
             ["title", "podcast_title", "art_url"]),
            // The server keeps "  " as a value, which would overwrite the stored value with blanks.
            ("all three whitespace-only", PlaybackRowMetadata(title: "  ", podcastTitle: "\n", artUrl: " \t "), []),
            ("a whitespace-only title next to a real show", PlaybackRowMetadata(title: "   ", podcastTitle: "Example Show", artUrl: nil),
             ["podcast_title"]),
            ("padded text is real text and goes as it is", PlaybackRowMetadata(title: " Episode 42 ", podcastTitle: "Example Show", artUrl: nil),
             ["title", "podcast_title"]),
        ]
        for row in rows {
            CapturingProtocol.bodies = []
            try await push(rowMetadata: row.rowMetadata)
            let single = try sentObject()
            XCTAssertEqual(Set(single.keys).intersection(Self.keys), row.present, "\(row.name): single form")
            XCTAssertFalse(single.values.contains { $0 is NSNull }, "\(row.name): absent, never null")
            for (key, expected) in [("title", row.rowMetadata?.title), ("podcast_title", row.rowMetadata?.podcastTitle), ("art_url", row.rowMetadata?.artUrl)]
            where row.present.contains(key) {
                XCTAssertEqual(single[key] as? String, expected, "\(row.name): \(key) goes out as it is")
            }

            CapturingProtocol.bodies = []
            _ = try await client.syncPlaybackBatch([
                ProPlaybackSyncRequest(podcastUrl: feedUrl, episodeUrl: "https://cdn.example.com/ep-42.mp3", episodeGuid: nil,
                                       positionSec: 1, durationSec: nil, title: row.rowMetadata?.title,
                                       podcastTitle: row.rowMetadata?.podcastTitle, artUrl: row.rowMetadata?.artUrl)
            ])
            let item = try XCTUnwrap(try sentArray().first)
            XCTAssertEqual(Set(item.keys).intersection(Self.keys), row.present, "\(row.name): array form")
            XCTAssertFalse(item.values.contains { $0 is NSNull }, "\(row.name): absent, never null (array form)")
        }
    }

    // MARK: - The episode_guid rule

    /// The server takes any string as the guid,
    /// `""` included, and both of its write paths store a sent guid over the stored one. An episode kept under its audio URL
    /// (a star or an action that arrived with no GUID) carries that URL as its guid, and sending it replaces the episode's real
    /// GUID. So the key is sent only when it is a real GUID: not nil, not blank, not the episode's own address.
    ///
    /// One encoder serves every arm, so each arm is pinned through the real client: the single form (`syncPlayback`), the array
    /// form (`syncPlaybackBatch`, the completion drain) and the action upload that `uploadActionMap` calls
    /// (`uploadEpisodeActionsRecordingVersions`, read at its call site in `EpisodeActionSyncService.uploadActionMap`).
    private static let guidEpisodeUrl = "https://cdn.example.com/ep-42.mp3"

    private static let guidRows: [(name: String, guid: String?, sent: String?)] = [
        ("a real guid", "ep-42-guid", "ep-42-guid"),
        ("a guid that is only spelled like a path", "tag:example.com,2026:42", "tag:example.com,2026:42"),
        ("no guid", nil, nil),
        ("an empty guid", "", nil),
        ("a whitespace-only guid", "  \n", nil),
        ("the audio URL, as a URL-keyed episode carries it", guidEpisodeUrl, nil),
    ]

    func test_episodeGuid_singleForm_isSentOnlyWhenItIsARealGuid() async throws {
        for row in Self.guidRows {
            CapturingProtocol.bodies = []
            try await client.syncPlayback(
                podcastUrl: feedUrl, episodeUrl: Self.guidEpisodeUrl, episodeGuid: row.guid, positionSec: 828, durationSec: 3600,
                nowPlaying: false, completed: false, deviceId: "yourpods-ios", clientUpdatedAt: nil, baseVersion: nil, metadata: nil)

            let sent = try sentObject()
            XCTAssertEqual(sent["episode_guid"] as? String, row.sent, "\(row.name): single form")
            if row.sent == nil { XCTAssertNil(sent["episode_guid"], "\(row.name): absent, never null or empty (single form)") }
        }
    }

    func test_episodeGuid_arrayForm_isSentOnlyWhenItIsARealGuid() async throws {
        // One array carrying every row, so a URL-keyed item sits next to a real one and each is judged on its own.
        let items = Self.guidRows.enumerated().map { index, row in
            ProPlaybackSyncRequest(podcastUrl: feedUrl, episodeUrl: row.guid == Self.guidEpisodeUrl ? Self.guidEpisodeUrl : "https://cdn.example.com/ep-\(index).mp3",
                                   episodeGuid: row.guid, positionSec: 1, durationSec: nil)
        }

        _ = try await client.syncPlaybackBatch(items)

        let sent = try sentArray()
        XCTAssertEqual(sent.count, Self.guidRows.count)
        for (item, row) in zip(sent, Self.guidRows) {
            XCTAssertEqual(item["episode_guid"] as? String, row.sent, "\(row.name): array form")
            if row.sent == nil { XCTAssertFalse(item.keys.contains("episode_guid"), "\(row.name): the key is absent (array form)") }
        }
    }

    /// `uploadActionMap` and the outbox flush send `EpisodeAction`s, whose `guid` is the episode's URL when the action was
    /// recorded for a URL-keyed item (YourPodsProClient.uploadEpisodeActionsRecordingVersions).
    func test_episodeGuid_actionUpload_isSentOnlyWhenItIsARealGuid() async throws {
        for row in Self.guidRows {
            CapturingProtocol.bodies = []
            let action = EpisodeAction(podcast: feedUrl, episode: Self.guidEpisodeUrl, guid: row.guid, action: "play",
                                       timestamp: 1_785_376_800, position: 828, started: 0, total: 3600, device: "yourpods-ios")

            _ = try await client.uploadEpisodeActionsRecordingVersions([action])

            let item = try XCTUnwrap(try sentArray().first, "\(row.name): an item was sent")
            XCTAssertEqual(item["episode_guid"] as? String, row.sent, "\(row.name): action upload")
            if row.sent == nil { XCTAssertFalse(item.keys.contains("episode_guid"), "\(row.name): the key is absent (action upload)") }
        }
    }

    // MARK: - The completion outbox

    private func makeService(file: URL) -> EpisodeActionSyncService {
        EpisodeActionSyncService(
            modelContext: context, subscriptionsProvider: { [] }, syncClientProvider: { nil },
            profileIdProvider: { self.profileId }, deviceIdProvider: { "fixture-device" }, completionOutboxFileURL: file)
    }

    private func temporaryOutboxFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("playback-fixture-outbox-\(UUID().uuidString).json")
    }

    /// A completion outbox written by 26.10.0 has none of the three keys. It decodes, and it drains, through
    /// the batch path, without metadata rather than throwing away every completion the device had queued.
    func test_pendingCompletion_decodesAnOutboxWrittenBeforeMetadata() async throws {
        let legacy = """
        {"guid-legacy":{"podcastUrl":"https://example.com/feed.xml","episodeUrl":"https://example.com/ep-legacy.mp3",\
        "episodeGuid":"guid-legacy","durationSec":2400,"positionSec":2300,"eventTime":747000000.0}}
        """
        let decoded = try JSONDecoder().decode([String: PendingCompletion].self, from: Data(legacy.utf8))
        XCTAssertNil(try XCTUnwrap(decoded["guid-legacy"]).metadata, "no keys on disk, no metadata")

        let file = temporaryOutboxFile()
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(legacy.utf8).write(to: file)
        let service = makeService(file: file)
        service.loadCompletionOutbox()
        XCTAssertEqual(service.completionOutbox.count, 1, "the record survives the load")

        let spy = BatchCompletionSpy()
        await service.drainCompletionOutbox(using: spy, baselines: nil)

        let items = await spy.batches.flatMap { $0 }
        XCTAssertEqual(items.map(\.episodeUrl), ["https://example.com/ep-legacy.mp3"])
        XCTAssertNil(items.first?.title)
        XCTAssertNil(items.first?.podcastTitle)
        XCTAssertNil(items.first?.artUrl)
        XCTAssertTrue(service.completionOutbox.isEmpty, "and it drained")
    }

    /// What is on disk when the app relaunches before the drain: the three values come back with the record.
    func test_pendingCompletion_metadataSurvivesPersistence() {
        let file = temporaryOutboxFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let service = makeService(file: file)
        service.enqueueCompletion(PendingCompletion(
            podcastUrl: feedUrl, episodeUrl: "https://cdn.example.com/ep-42.mp3", episodeGuid: "ep-42-guid", durationSec: 3600,
            eventTime: Date(timeIntervalSince1970: 1_785_376_800), positionSec: 3600,
            title: "Episode 42", podcastTitle: "Example Show", artUrl: "https://cdn.example.com/art.jpg"))

        let reloaded = makeService(file: file)
        reloaded.loadCompletionOutbox()

        XCTAssertEqual(reloaded.completionOutbox["ep-42-guid"]?.metadata, fixtureMetadata)
    }

    private func makeShow() -> (show: Podcast, withArtwork: Episode, withoutArtwork: Episode) {
        let show = Podcast(url: feedUrl, title: "Example Show")
        show.logoUrl = "https://cdn.example.com/logo.jpg"
        context.insert(show)
        let withArtwork = Episode(guid: "fx-1", title: "Episode One", audioUrl: "https://cdn.example.com/fx-1.mp3",
                                  pubDate: Date(timeIntervalSince1970: 1_700_000_001), imageUrl: "https://cdn.example.com/fx-1.jpg",
                                  durationSeconds: 1800, podcast: show)
        let withoutArtwork = Episode(guid: "fx-2", title: "Episode Two", audioUrl: "https://cdn.example.com/fx-2.mp3",
                                     pubDate: Date(timeIntervalSince1970: 1_700_000_002), durationSeconds: 1800, podcast: show)
        context.insert(withArtwork)
        context.insert(withoutArtwork)
        try? context.save()
        manager.subscriptions = [show]
        return (show, withArtwork, withoutArtwork)
    }

    private let expectedOne = PlaybackRowMetadata(title: "Episode One", podcastTitle: "Example Show", artUrl: "https://cdn.example.com/fx-1.jpg")
    /// An episode with no artwork of its own shows its show's logo.
    private let expectedTwo = PlaybackRowMetadata(title: "Episode Two", podcastTitle: "Example Show", artUrl: "https://cdn.example.com/logo.jpg")

    /// Mark as Played: the completion queued at the tap carries the episode's title, its show's title and its artwork (the
    /// logo when the episode has none), and each drain path hands them to the client: the batch (`BatchCompletionSpy`'s
    /// items) and one `syncPlayback` per entry (`CompletionOutboxSpy`'s calls).
    func test_completionOutbox_sendsTheEpisodesMetadata() async throws {
        let batchSpy = BatchCompletionSpy()
        manager.setSyncClient(batchSpy, deviceId: "fixture-device")
        _ = makeShow()

        manager.markEpisodeAsPlayed(podcastUrl: feedUrl, episodeGuid: "fx-1")
        manager.markEpisodeAsPlayed(podcastUrl: feedUrl, episodeGuid: "fx-2")
        let queued = Array(manager.episodeActionSync.completionOutbox.values)
        XCTAssertEqual(queued.count, 2, "precondition: both completions are queued")

        await manager.episodeActionSync.drainCompletionOutbox(using: batchSpy, baselines: nil)

        let items = await batchSpy.batches.flatMap { $0 }
        let batched = Dictionary(uniqueKeysWithValues: items.map { ($0.episodeUrl, PlaybackRowMetadata(title: $0.title, podcastTitle: $0.podcastTitle, artUrl: $0.artUrl)) })
        XCTAssertEqual(batched["https://cdn.example.com/fx-1.mp3"], expectedOne)
        XCTAssertEqual(batched["https://cdn.example.com/fx-2.mp3"], expectedTwo)

        manager.episodeActionSync.enqueueCompletions(queued)
        let singleSpy = CompletionOutboxSpy(failCount: 0)
        await manager.episodeActionSync.drainCompletionOutbox(using: singleSpy, baselines: nil)

        let calls = await singleSpy.syncPlaybackCalls
        let single = Dictionary(uniqueKeysWithValues: calls.map { ($0.episodeUrl, $0.rowMetadata) })
        XCTAssertEqual(single["https://cdn.example.com/fx-1.mp3"] ?? nil, expectedOne)
        XCTAssertEqual(single["https://cdn.example.com/fx-2.mp3"] ?? nil, expectedTwo)
    }

    /// Mark All as Played goes through the same outbox, one completion per episode.
    func test_bulkMarkPlayed_sendsEachEpisodesMetadata() async throws {
        let spy = BatchCompletionSpy()
        manager.setSyncClient(spy, deviceId: "fixture-device")
        let show = makeShow().show

        manager.markAllEpisodesAsPlayed(for: show)
        await manager.bulkPlayedUploadTask?.value

        let items = await spy.batches.flatMap { $0 }
        let batched = Dictionary(uniqueKeysWithValues: items.map { ($0.episodeUrl, PlaybackRowMetadata(title: $0.title, podcastTitle: $0.podcastTitle, artUrl: $0.artUrl)) })
        XCTAssertEqual(batched["https://cdn.example.com/fx-1.mp3"], expectedOne)
        XCTAssertEqual(batched["https://cdn.example.com/fx-2.mp3"], expectedTwo)
    }

    /// An episode that finishes in the player is queued from its `QueueItem`.
    func test_aFinishedEpisode_queuedByThePlayer_carriesItsQueueItemsMetadata() {
        let spy = BatchCompletionSpy()
        let player = PlayerManager(audioManager: AudioManager())
        player.podcastManager = manager
        manager.setSyncClient(spy, deviceId: "fixture-device")
        player.setSyncClient(spy, deviceId: "fixture-device")
        let item = QueueItem(id: "fx-1", title: "Episode One", podcastTitle: "Example Show", audioUrl: "https://cdn.example.com/fx-1.mp3",
                             artworkUrl: "https://cdn.example.com/fx-1.jpg", durationSeconds: 1800, positionSeconds: 1790,
                             podcastUrl: feedUrl, pubDate: nil)

        player.syncCompletedEpisodeToProServer(item, authoritativeDurationSec: 1800, reportedPositionSec: 1800)

        XCTAssertEqual(manager.episodeActionSync.completionOutbox["fx-1"]?.metadata, expectedOne)
    }

    /// The player's completion takes its three values from `PlaybackRowMetadata(item)`, so the rule that keeps a placeholder
    /// title off the periodic push keeps it off the queued completion too.
    func test_aFinishedEpisode_withPlaceholderTitles_queuesNoTitles() {
        let spy = BatchCompletionSpy()
        let player = PlayerManager(audioManager: AudioManager())
        player.podcastManager = manager
        manager.setSyncClient(spy, deviceId: "fixture-device")
        player.setSyncClient(spy, deviceId: "fixture-device")
        let item = QueueItem(id: "ph-1", title: WireString.unknownEpisode, podcastTitle: WireString.unknownPodcast,
                             audioUrl: "https://cdn.example.com/ph-1.mp3", artworkUrl: "https://cdn.example.com/ph-1.jpg",
                             durationSeconds: 1800, positionSeconds: 1790, podcastUrl: feedUrl, pubDate: nil)

        player.syncCompletedEpisodeToProServer(item, authoritativeDurationSec: 1800, reportedPositionSec: 1800)

        XCTAssertEqual(manager.episodeActionSync.completionOutbox["ph-1"]?.metadata,
                       PlaybackRowMetadata(title: nil, podcastTitle: nil, artUrl: "https://cdn.example.com/ph-1.jpg"),
                       "the artwork is real; the two names are placeholders")
    }

    // MARK: - The server's GET /playback/current answers

    /// `playback-current-response.json` holds the four answers the
    /// endpoint gives, each a 200 with its row wrapped in `state`. Each is served to the real client as the body of
    /// `getCurrentPlayback()`, the read `restoreNowPlayingFromProServer` makes, and the fields iOS reads are held to the table.
    ///
    /// - `nowPlaying`: another device's claim, with the version a reconcile adopts at.
    /// - `fallback`: no device is playing, so the newest unfinished row, `fallback: true`. `ProPlaybackState` has no field for the
    ///   marker; iOS tells the row from a claim by `nowPlaying == false`, which is what this pins. (The raw marker is checked, so
    ///   the row cannot stop being a fallback unnoticed.)
    /// - `byEpisodeUrl`: a legacy or gPodder-origin row, `clientUpdatedAt: null`. It decodes as no event time, not as a failed
    ///   decode, and the `updatedAt` the event-time fallback reads is still there.
    /// - `none`: `state: null`, no row to offer. It decodes as no state.
    func test_theCurrentResponseFixture_everyAnswerDecodesThroughTheClient_table() async throws {
        let fixture = try ServerFixtures.object("playback-current-response")
        let answers = try XCTUnwrap(fixture["responses"] as? [String: [String: Any]], "playback-current-response.json has no responses")
        XCTAssertEqual(Set(answers.keys), ["nowPlaying", "fallback", "byEpisodeUrl", "none"], "the fixture's four answers")

        let rows: [(answer: String, episodeUrl: String?, positionSec: Double, durationSec: Double?, nowPlaying: Bool,
                    version: Int64, clientUpdatedAt: String?, updatedAt: String)] = [
            ("nowPlaying", "https://cdn.example.com/ep3.mp3", 600, 2400, true, 12, "2026-06-12T09:59:51.077Z", "2026-06-12T10:00:00Z"),
            ("fallback", "https://cdn.example.com/ep4.mp3", 912, 3000, false, 5, "2026-06-11T21:13:58.940Z", "2026-06-11T21:14:02Z"),
            ("byEpisodeUrl", "https://cdn.example.com/ep5.mp3", 61.5, 1500, false, 1, nil, "2026-06-10T08:00:00Z"),
            ("none", nil, 0, nil, false, 0, nil, ""),
        ]
        for row in rows {
            let body = try XCTUnwrap(answers[row.answer]?["body"], "\(row.answer): the fixture has no body")
            let rawState = (body as? [String: Any])?["state"]
            CapturingProtocol.responseBody = try JSONSerialization.data(withJSONObject: body)

            let decoded = try await client.getCurrentPlayback()

            guard let episodeUrl = row.episodeUrl else {
                XCTAssertTrue(rawState is NSNull, "\(row.answer): precondition: the fixture's state is null")
                XCTAssertNil(decoded, "\(row.answer): no row to offer decodes as no state")
                continue
            }
            let state = try XCTUnwrap(decoded, "\(row.answer): the row did not decode")
            XCTAssertEqual(state.episodeUrl, episodeUrl, row.answer)
            XCTAssertEqual(state.positionSec, row.positionSec, accuracy: 0.0001, row.answer)
            XCTAssertEqual(state.durationSec, row.durationSec, row.answer)
            XCTAssertEqual(state.nowPlaying, row.nowPlaying, row.answer)
            XCTAssertEqual(state.completed, false, row.answer)
            XCTAssertEqual(state.version, row.version, row.answer)
            XCTAssertEqual(state.clientUpdatedAt, row.clientUpdatedAt, "\(row.answer): a null clientUpdatedAt reads as nil")
            XCTAssertNil(state.hidden, "\(row.answer): the row never carries hidden")
            XCTAssertNotNil(state.updatedAtDate, "\(row.answer): updatedAt parses")
            XCTAssertEqual(state.updatedAtDate, ISO8601DateFormatter().date(from: row.updatedAt), row.answer)
            // The event time is clientUpdatedAt, else updatedAt. Both forms of clientUpdatedAt parse; a null one falls back.
            XCTAssertEqual(state.clientUpdatedAtDate == nil, row.clientUpdatedAt == nil, row.answer)
            XCTAssertNotNil(state.clientUpdatedAtDate ?? state.updatedAtDate, "\(row.answer): the event time the reconcile compares")
            let rawFallback = ((rawState as? [String: Any])?["fallback"] as? Bool)
            XCTAssertEqual(rawFallback, row.answer == "fallback" ? true : nil, "\(row.answer): the fallback marker is on the fallback answer only")
        }
    }

    /// The `byEpisodeUrl` answer is the reply to `GET /playback/current?episodeUrl=`, which is `getPlaybackState(episodeUrl:)`
    /// (the per-episode read behind the ladder's fallback). The request carries the fixture's own `query`
    /// (compared as name/value pairs: the server decodes the value), and the reply decodes through that method as it does through
    /// `getCurrentPlayback()`.
    func test_theCurrentResponseFixture_byEpisodeUrl_isTheQueryThePerEpisodeReadSends() async throws {
        let fixture = try ServerFixtures.object("playback-current-response")
        let answer = try XCTUnwrap((fixture["responses"] as? [String: [String: Any]])?["byEpisodeUrl"])
        let fixtureQuery = try XCTUnwrap(answer["query"] as? String, "the fixture names the query")
        CapturingProtocol.responseBody = try JSONSerialization.data(withJSONObject: try XCTUnwrap(answer["body"]))

        let state = try await client.getPlaybackState(episodeUrl: "https://cdn.example.com/ep5.mp3")

        let request = try XCTUnwrap(CapturingProtocol.endpoints.first, "getPlaybackState never reached the network")
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.path, "/api/yourpods/playback/current")
        func items(_ query: String?) -> [String] {
            (URLComponents(string: "?\(query ?? "")")?.queryItems ?? []).map { "\($0.name)=\($0.value ?? "")" }.sorted()
        }
        XCTAssertEqual(items(request.query), items(String(fixtureQuery.drop(while: { $0 == "?" }))),
                       "the request asks for the episode the fixture's query names")
        XCTAssertEqual(state?.episodeUrl, "https://cdn.example.com/ep5.mp3")
        XCTAssertEqual(state?.version, 1)
        XCTAssertNil(state?.clientUpdatedAt, "a null clientUpdatedAt reads as nil")
    }

    // MARK: - The data-transparency row

    private func repoFile(_ path: String) throws -> Data {
        var url = URL(fileURLWithPath: #filePath)
        url.deleteLastPathComponent()
        url.deleteLastPathComponent()
        return try Data(contentsOf: url.appendingPathComponent(path))
    }

    /// The titles and the artwork link are new Sync-tier collection, so the "Playback positions" row says so. The row's
    /// `dataRow` draws a `String` verbatim, so the detail has to go through `String(localized:)` to reach the other languages.
    func test_theDataTransparencyRow_namesTheTitlesAndArtwork_inAllFiveLanguages() throws {
        let source = try XCTUnwrap(String(data: try repoFile("YourPods/YourPods/Views/DataTransparencyView.swift"), encoding: .utf8))
        XCTAssertTrue(source.contains("String(localized: \"privacy.playbackPositions.detail\""),
                      "the Playback positions detail must be read with String(localized:)")
        XCTAssertFalse(source.contains("detail: \"So you can resume across devices\")"), "the bare English literal is gone")

        let catalog = try XCTUnwrap(try JSONSerialization.jsonObject(with: try repoFile("YourPods/YourPods/Localizable.xcstrings")) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: Any])
        let entry = try XCTUnwrap(strings["privacy.playbackPositions.detail"] as? [String: Any], "the key must be in the catalog")
        let localizations = try XCTUnwrap(entry["localizations"] as? [String: Any])
        var english = ""
        for language in ["en", "de", "es", "fr", "it", "nl"] {
            let unit = (localizations[language] as? [String: Any])?["stringUnit"] as? [String: Any]
            let value = try XCTUnwrap(unit?["value"] as? String, "\(language) is missing")
            XCTAssertFalse(value.isEmpty, language)
            // The row sits under "With a YourPods Sync Account", and the web player is a Pro feature: Pro features never appear
            // as part of the free Sync tier, so the row says what is sent and not where it is shown.
            XCTAssertFalse(value.lowercased().contains("web"), "\(language): the Sync-tier row does not name the web player")
            if language == "en" {
                english = value
                for word in ["title", "artwork"] {
                    XCTAssertTrue(value.lowercased().contains(word), "the English names the \(word)")
                }
            } else {
                XCTAssertNotEqual(value, english, "\(language) is translated, not the English copied")
            }
        }
    }
}
