import XCTest
import SwiftData
@testable import YourPods

/// A star may carry the episode's display metadata: a `POST /episodes/favorite` item carries the episode's `episodeGuid`, `title`, `podcastTitle` and
/// `artUrl`, so a starred episode keeps its name on the web after it leaves its feed.
///
/// The bodies are compared with the server's own fixture, `episodes-favorite-request.json`
/// (vendored in `Fixtures/`), through the real `YourPodsProClient` held as `any SyncClient`. A signature that stops
/// witnessing the requirement would dispatch to the protocol's no-op default and send nothing, and
/// `CapturingURLProtocol.sentArray` fails on an empty capture rather than skipping. The endpoint is camelCase only (the
/// handler reads no snake_case key), so `canonical` is the whole body and nothing is allowed to differ from it.
///
/// The drain tests run `PodcastManager.drainPendingHiddenAndFavoritePushes` against that same real client, because the drain
/// is where a star's metadata is read from the star's snapshot (`FavoriteEpisodeSnapshot`).
@MainActor
final class FavoriteMetadataFixtureTests: XCTestCase {

    // MARK: - Transport

    private static let defaultsKeys = [
        "activeProfileId", "serverProfiles", "favoriteEpisodeGuids", "favoriteEpisodeSnapshots", "episodeActionMap",
        "pendingHiddenPushes_global", "pendingFavoritePushes_global",
    ]

    private var client: (any SyncClient)!
    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!

    override func setUp() async throws {
        try await super.setUp()
        Self.defaultsKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        CapturingURLProtocol.reset()
        client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: StubAuthProvider(),
                                   session: CapturingURLProtocol.session())
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        manager = PodcastManager(modelContext: context)
    }

    override func tearDown() async throws {
        Self.defaultsKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        CapturingURLProtocol.reset()
        client = nil; manager = nil; context = nil; container = nil
        try await super.tearDown()
    }

    // MARK: - Fixture access

    private func fixture() throws -> [String: Any] { try ServerFixtures.object("episodes-favorite-request") }

    /// The fixture's `canonical` body: an array of two items, the first carrying every key and the second the bare
    /// `{episodeUrl, podcastUrl}` every client sent before a server update.
    private func canonicalItems() throws -> [[String: Any]] {
        let items = try XCTUnwrap(fixture()["canonical"] as? [[String: Any]], "episodes-favorite-request.json has no canonical array")
        XCTAssertEqual(items.count, 2, "the fixture is one fully described star and one bare one")
        return items
    }

    private func string(_ item: [String: Any], _ key: String) throws -> String {
        try XCTUnwrap(item[key] as? String, "the fixture item has no string \(key)")
    }

    /// The star `item` describes, with every optional key the item has and none it lacks.
    private func request(from item: [String: Any]) throws -> ProFavoriteEpisodeRequest {
        ProFavoriteEpisodeRequest(
            episodeUrl: try string(item, "episodeUrl"), podcastUrl: try string(item, "podcastUrl"),
            title: item["title"] as? String, podcastTitle: item["podcastTitle"] as? String,
            artUrl: item["artUrl"] as? String, episodeGuid: item["episodeGuid"] as? String)
    }

    /// The method and path the fixture's `endpoint` names ("POST /api/yourpods/episodes/favorite") against what the real
    /// client sent. `assertMatchesCanonical` compares bodies only, so a body that matched on the wrong route would pass it.
    private func assertSentToTheFixturesEndpoint(file: StaticString = #filePath, line: UInt = #line) throws {
        let endpoint = try XCTUnwrap(fixture()["endpoint"] as? String, "the fixture has no endpoint", file: file, line: line)
        let parts = endpoint.split(separator: " ").map(String.init)
        XCTAssertEqual(parts.count, 2, "endpoint is 'METHOD /path': \(endpoint)", file: file, line: line)
        let sent = try XCTUnwrap(CapturingURLProtocol.requests.first, "nothing was sent", file: file, line: line)
        XCTAssertEqual(sent.method, parts.first, "HTTP method", file: file, line: line)
        XCTAssertEqual(sent.path, parts.last, "path", file: file, line: line)
    }

    /// The body is camelCase only: the handler reads `encoding/json` keys and nothing else.
    private func assertCamelCase(_ item: [String: Any], file: StaticString = #filePath, line: UInt = #line) {
        for key in item.keys {
            XCTAssertFalse(key.contains("_"), "\(key): a snake_case key the handler does not read", file: file, line: line)
        }
        XCTAssertFalse(item.values.contains { $0 is NSNull }, "a null value: an absent key is the only way to say 'nothing'",
                       file: file, line: line)
    }

    // MARK: - The client

    /// The server's own example of this body, through the real client: the first item carries every key, and the second is
    /// the bare shape, so a key that is missing, extra, renamed or snake_case anywhere fails here.
    func test_favoriteEpisodes_encodesTheFixturesCanonical() async throws {
        let canonical = try canonicalItems()

        try await client.favoriteEpisodes(try canonical.map(request(from:)))

        try assertSentToTheFixturesEndpoint()
        let sent = try CapturingURLProtocol.sentArray(from: "favoriteEpisodes(_:)")
        XCTAssertEqual(sent.count, canonical.count)
        for (item, expected) in zip(sent, canonical) {
            ServerFixtures.assertMatchesCanonical(item, expected)
            assertCamelCase(item)
        }
    }

    // MARK: - The drain

    private let feedUrl = "https://feeds.example.com/show.xml"

    /// A pending star for `guid` whose snapshot is `snapshot` (none when nil).
    private func pendingStar(guid: String, episodeUrl: String, snapshot: FavoriteEpisodeSnapshot?) {
        let sync: EpisodeActionSyncService = manager.episodeActionSync
        sync.setFavorite(guid: guid, favorited: true, snapshot: snapshot)
        sync.recordPendingFavoritePush(guid: guid, episodeUrl: episodeUrl, podcastUrl: feedUrl, favorited: true)
    }

    private func drain() async {
        await manager.drainPendingHiddenAndFavoritePushes(using: client)
    }

    /// The items of the one star request the drain sent, by the address each names.
    private func drainedItems() throws -> [String: [String: Any]] {
        XCTAssertEqual(CapturingURLProtocol.requests.count, 1, "one request for every pending star")
        let sent = try CapturingURLProtocol.sentArray(from: "drainPendingHiddenAndFavoritePushes(using:)")
        var byUrl: [String: [String: Any]] = [:]
        for item in sent { byUrl[item["episodeUrl"] as? String ?? ""] = item }
        XCTAssertEqual(byUrl.count, sent.count, "every item names its own address")
        return byUrl
    }

    /// A star made here is pushed with what its snapshot remembers. With one star that has a snapshot and one that has none,
    /// the drain's request is the fixture's `canonical`, item for item.
    func test_drain_sendsTheSnapshotsMetadata() async throws {
        let canonical = try canonicalItems()
        let described = canonical[0]
        let bare = canonical[1]
        pendingStar(
            guid: try string(described, "episodeGuid"), episodeUrl: try string(described, "episodeUrl"),
            snapshot: FavoriteEpisodeSnapshot(
                title: try string(described, "title"), podcastTitle: try string(described, "podcastTitle"),
                podcastUrl: feedUrl, artworkUrl: try string(described, "artUrl"),
                episodeUrl: try string(described, "episodeUrl")))
        pendingStar(guid: "ep-43-guid", episodeUrl: try string(bare, "episodeUrl"), snapshot: nil)

        await drain()

        try assertSentToTheFixturesEndpoint()
        let items = try drainedItems()
        for expected in canonical {
            let url = try string(expected, "episodeUrl")
            let item = try XCTUnwrap(items[url], "no item for \(url)")
            ServerFixtures.assertMatchesCanonical(item, expected)
            assertCamelCase(item)
        }
        XCTAssertTrue(manager.episodeActionSync.pendingFavoritePushes().isEmpty, "the stars the server stored are settled")
    }

    /// A star with no snapshot (one made before snapshots existed, or handed over by a Vault promotion for an episode whose
    /// row is gone) has nothing to say about its episode but where it is: the request is exactly the one every client sent
    /// before a server update. Its guid travels with a snapshot only (`ProFavoriteEpisodeRequest.init(episodeUrl:podcastUrl:snapshot:episodeGuid:)`).
    func test_aStarWithoutASnapshot_sendsOnlyTheAddresses() async throws {
        let bare = try canonicalItems()[1]
        let url = try string(bare, "episodeUrl")
        pendingStar(guid: "no-snapshot-guid", episodeUrl: url, snapshot: nil)

        await drain()

        let item = try XCTUnwrap(try drainedItems()[url])
        XCTAssertEqual(Set(item.keys), ["episodeUrl", "podcastUrl"])
        ServerFixtures.assertMatchesCanonical(item, bare)
    }

    /// What a snapshot can hold that must not be sent. The server stores `COALESCE(NULLIF(new, ''), stored)`: a non-empty
    /// title replaces the stored one, so the placeholder a rebuilt queue item carries (`WireString`) would overwrite the real
    /// title another device already pushed, and an empty or `null` value says nothing. A star kept under its audio URL (it
    /// arrived by sync with no `episodeGuid`) has no guid to send: the server writes `episodeGuid` into the playback row's own
    /// `episode_guid`, so the URL would replace the episode's real GUID. Each row names the keys that remain.
    func test_drain_leavesOutWhatIsNotTheEpisodesOwn() async throws {
        let art = "https://cdn.example.com/art.jpg"
        /// What the star is kept under: a GUID, its own audio URL (no GUID is known), or a GUID that is itself a URL (some feeds
        /// use their permalink), which is a real GUID and is sent.
        enum KeyedBy { case guid, audioUrl, urlShapedGuid }
        let rows: [(name: String, snapshot: FavoriteEpisodeSnapshot, present: Set<String>, keyedBy: KeyedBy)] = [
            ("every field real",
             FavoriteEpisodeSnapshot(title: "Episode 42", podcastTitle: "Example Show", artworkUrl: art),
             ["title", "podcastTitle", "artUrl", "episodeGuid"], .guid),
            ("a placeholder episode title, a real show",
             FavoriteEpisodeSnapshot(title: WireString.unknownEpisode, podcastTitle: "Example Show", artworkUrl: art),
             ["podcastTitle", "artUrl", "episodeGuid"], .guid),
            ("a real title, a placeholder show",
             FavoriteEpisodeSnapshot(title: "Episode 42", podcastTitle: WireString.unknownPodcast, artworkUrl: art),
             ["title", "artUrl", "episodeGuid"], .guid),
            ("both placeholders",
             FavoriteEpisodeSnapshot(title: WireString.unknownEpisode, podcastTitle: WireString.unknownPodcast, artworkUrl: art),
             ["artUrl", "episodeGuid"], .guid),
            ("nils",
             FavoriteEpisodeSnapshot(),
             ["episodeGuid"], .guid),
            ("only artwork",
             FavoriteEpisodeSnapshot(artworkUrl: art),
             ["artUrl", "episodeGuid"], .guid),
            ("a GUID that is itself a URL, different from the audio URL, is still sent",
             FavoriteEpisodeSnapshot(title: "Episode 42", podcastTitle: "Example Show", artworkUrl: art),
             ["title", "podcastTitle", "artUrl", "episodeGuid"], .urlShapedGuid),
            ("a URL-keyed star sends its metadata but no GUID",
             FavoriteEpisodeSnapshot(title: "Episode 42", podcastTitle: "Example Show", artworkUrl: art),
             ["title", "podcastTitle", "artUrl"], .audioUrl),
            ("a URL-keyed star with nothing else to say sends only the addresses",
             FavoriteEpisodeSnapshot(),
             [], .audioUrl),
        ]
        for (index, row) in rows.enumerated() {
            // Its own star each time: a star's snapshot is merged into what the store already holds, field by field, so a row
            // starring the same guid again would inherit the previous row's artwork.
            CapturingURLProtocol.reset()
            let url = "https://cdn.example.com/ep-\(index).mp3"
            let guid: String
            switch row.keyedBy {
            case .guid: guid = "ep-\(index)-guid"
            case .audioUrl: guid = url
            case .urlShapedGuid: guid = "https://feeds.example.com/guids/ep-\(index)"
            }
            pendingStar(guid: guid, episodeUrl: url, snapshot: row.snapshot)

            await drain()

            let item = try XCTUnwrap(try drainedItems()[url], row.name)
            XCTAssertEqual(Set(item.keys).subtracting(["episodeUrl", "podcastUrl"]), row.present, row.name)
            assertCamelCase(item)
            if row.present.contains("title") { XCTAssertEqual(item["title"] as? String, "Episode 42", row.name) }
            if row.present.contains("podcastTitle") { XCTAssertEqual(item["podcastTitle"] as? String, "Example Show", row.name) }
            if row.present.contains("artUrl") { XCTAssertEqual(item["artUrl"] as? String, art, row.name) }
            if row.present.contains("episodeGuid") { XCTAssertEqual(item["episodeGuid"] as? String, guid, row.name) }
        }
    }

    // MARK: - A blank value

    /// The server stores `NULLIF($n, '')`, which turns `""` into NULL (and `COALESCE` then keeps what it has) but leaves
    /// `"  "` as a value: a whitespace title would overwrite the stored title with blanks. So a title, show, artwork URL or
    /// guid that is empty or only whitespace is left out of the body, built directly (the snapshot merge drops `""` before the
    /// drain ever sees it) and sent through the real client. Every other key stays, and a value that is not blank is sent
    /// unchanged, not trimmed.
    func test_aBlankValue_isNeverSent_andANonBlankOneIsSentUnchanged() async throws {
        let url = "https://cdn.example.com/ep-42.mp3"
        let keys = ["title", "podcastTitle", "artUrl", "episodeGuid"]
        let real = ["title": "Episode 42", "podcastTitle": "Example Show",
                    "artUrl": "https://cdn.example.com/art.jpg", "episodeGuid": "ep-42-guid"]
        func star(_ values: [String: String]) -> ProFavoriteEpisodeRequest {
            ProFavoriteEpisodeRequest(episodeUrl: url, podcastUrl: feedUrl, title: values["title"], podcastTitle: values["podcastTitle"],
                                      artUrl: values["artUrl"], episodeGuid: values["episodeGuid"])
        }
        for key in keys {
            for (name, blank) in [("empty", ""), ("spaces and a newline", "  \n"), ("a tab", "\t")] {
                CapturingURLProtocol.reset()
                var values = real
                values[key] = blank

                try await client.favoriteEpisodes([star(values)])

                let item = try XCTUnwrap(try CapturingURLProtocol.sentArray(from: "favoriteEpisodes(_:)").first)
                XCTAssertFalse(item.keys.contains(key), "\(key) = \(name): a blank value is left out of the body")
                for other in keys where other != key {
                    XCTAssertEqual(item[other] as? String, real[other], "\(key) = \(name): \(other) is still sent")
                }
                assertCamelCase(item)
            }
        }

        CapturingURLProtocol.reset()
        var padded = real
        for key in keys { padded[key] = "  \(real[key] ?? "")\n" }
        try await client.favoriteEpisodes([star(padded)])
        let item = try XCTUnwrap(try CapturingURLProtocol.sentArray(from: "favoriteEpisodes(_:)").first)
        for key in keys { XCTAssertEqual(item[key] as? String, padded[key], "\(key): a non-blank value is sent as it is, not trimmed") }
    }
}
