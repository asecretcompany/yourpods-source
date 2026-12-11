import XCTest
@testable import YourPods

/// Declaring clips and topics on the Pro queue wire.
///
/// The declaration is two top-level booleans on `POST /queue/sync` and a query on `GET /queue`. Sending it makes the server
/// hand over clip and topic rows and REPLACE them on the next push, so these tests prove what the REAL client puts on the wire
/// (`YourPodsProClient` over a `URLProtocol` stub), read the way the server reads it, against the fixture the server team
/// wrote (`queue-sync-topic-row.json`). Nothing here asserts what the client meant to send.
@MainActor
final class QueueClipDeclarationTests: XCTestCase {

    private let topicId = "ultra-topic:6d2f1b4e-0c3a-4f7e-9a1b-5e8c2d7f3a10"
    private let stateKeys = ["savedQueue", "savedCurrentItem", "savedCurrentPosition", "proQueueVersion",
                             "hasCompletedInitialQueuePull", "proQueueReadGated", "proQueueSyncCompleted",
                             PlayerManager.proQueueSyncServerGuidsKey]

    override func setUp() async throws {
        try await super.setUp()
        stateKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }

    override func tearDown() async throws {
        stateKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        try await super.tearDown()
    }

    // MARK: - The wire

    /// A real `YourPodsProClient` over the recording stub, on a host of its own.
    private struct Wire {
        let host = UUID().uuidString.lowercased() + ".example.invalid"
        let session: URLSession
        let client: YourPodsProClient

        init() {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [DeclarationWireProtocol.self]
            session = URLSession(configuration: config)
            client = YourPodsProClient(baseUrl: "https://" + host, authProvider: TranscriptFixtureAuth(), session: session)
        }

        /// The requests this client sent since the last call, in order.
        func take() -> [DeclarationWireProtocol.Request] { DeclarationWireProtocol.records.take(host: host) }
    }

    private func queuePosts(_ requests: [DeclarationWireProtocol.Request]) -> [DeclarationWireProtocol.Request] {
        requests.filter { $0.method == "POST" && $0.path == "/api/yourpods/queue/sync" }
    }

    private func queueGets(_ requests: [DeclarationWireProtocol.Request]) -> [DeclarationWireProtocol.Request] {
        requests.filter { $0.method == "GET" && $0.path == "/api/yourpods/queue" }
    }

    // MARK: - The fixture

    private struct TopicRowFixture {
        let canonicalBody: Data
        let row: QueueSyncItem
        let baseVersion: Int64
    }

    /// The server's own topic row, from the bundle: the request body it says a topic-aware client pushes, and that body's
    /// row as the sync item the client is handed.
    private func loadTopicRowFixture() throws -> TopicRowFixture {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "queue-sync-topic-row", withExtension: "json"))
        let file = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let canonical = try XCTUnwrap(file["canonical"] as? [String: Any])
        let items = try XCTUnwrap(canonical["items"] as? [[String: Any]])
        let item = try XCTUnwrap(items.first)
        let clip = try XCTUnwrap(item["clip"] as? [String: Any])
        let row = QueueSyncItem(
            podcastUrl: try XCTUnwrap(item["podcastUrl"] as? String),
            episodeUrl: try XCTUnwrap(item["episodeUrl"] as? String),
            episodeGuid: nil, sortOrder: 1, positionSec: nil,
            clip: QueueSyncClip(id: try XCTUnwrap(clip["id"] as? String)))
        return TopicRowFixture(canonicalBody: try JSONSerialization.data(withJSONObject: canonical), row: row,
                               baseVersion: try XCTUnwrap((canonical["baseVersion"] as? NSNumber)?.int64Value))
    }

    // MARK: - The push

    func test_theDeclaredPush_isWhatTheServerReads_perTheTopicRowFixture() async throws {
        let fixture = try loadTopicRowFixture()
        let wire = Wire()
        defer { wire.session.invalidateAndCancel() }
        let sync: any SyncClient = wire.client   // through the protocol, as PlayerManager calls it

        try await sync.syncQueue(items: [fixture.row], baseVersion: fixture.baseVersion, declaration: .declared)

        let posts = queuePosts(wire.take())
        XCTAssertEqual(posts.count, 1)
        let sent = try QueueSyncServerView(body: try XCTUnwrap(posts.first).body)
        let expected = try QueueSyncServerView(body: fixture.canonicalBody)
        XCTAssertEqual(sent, expected, "the client's declared push reads, to the server, as the fixture's canonical body")
        // The comparison above is of two projections; these pin that neither is empty.
        XCTAssertEqual(expected.rows.map(\.clipId), [topicId])
        XCTAssertTrue(expected.clips && expected.topics)
        XCTAssertEqual(expected.baseVersion, 7)
    }

    func test_anUndeclaredPush_hasNeitherKey() async throws {
        let item = QueueSyncItem(podcastUrl: "https://feeds.example.com/a.xml", episodeUrl: "https://cdn.example.com/a.mp3",
                                 episodeGuid: "a", sortOrder: 1, positionSec: 12)
        let wire = Wire()
        defer { wire.session.invalidateAndCancel() }
        let sync: any SyncClient = wire.client

        try await sync.syncQueue(items: [item])
        try await sync.syncQueue(items: [item], baseVersion: 7)
        try await sync.syncQueue(items: [item], baseVersion: 7, declaration: nil)

        let posts = queuePosts(wire.take())
        XCTAssertEqual(posts.count, 3)
        for post in posts {
            let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: post.body) as? [String: Any])
            XCTAssertNil(object["clips"], "an undeclared push names no clips")
            XCTAssertNil(object["topics"], "an undeclared push names no topics")
            XCTAssertNil(object["declaration"], "and no nested declaration")
            XCTAssertFalse(object.values.contains { $0 is NSNull }, "and no null")
            let view = try QueueSyncServerView(body: post.body)
            XCTAssertFalse(view.clips || view.topics, "the server reads it as an undeclared push")
        }
    }

    /// The body an undeclared push has always had, rebuilt with the request type as it was before the declaration.
    private struct TodaysSyncRequest: Encodable {
        let items: [ProQueueSyncItem]
        let baseVersion: Int64?
    }

    func test_anUndeclaredPush_isByteForByteTodaysBody() async throws {
        let item = QueueSyncItem(podcastUrl: "https://feeds.example.com/a.xml", episodeUrl: "https://cdn.example.com/a.mp3",
                                 episodeGuid: "a", sortOrder: 1, positionSec: 12, title: "A", podcastTitle: "P",
                                 artworkUrl: "https://cdn.example.com/a.jpg", durationSec: 90)
        let proItem = ProQueueSyncItem(
            podcastUrl: item.podcastUrl, episodeUrl: item.episodeUrl, episodeGuid: item.episodeGuid,
            sortOrder: item.sortOrder, positionSec: item.positionSec, title: item.title, podcastTitle: item.podcastTitle,
            artworkUrl: item.artworkUrl, durationSec: item.durationSec, clip: item.clip)
        // The client's own encoder, with the key order made stable so the bytes can be compared.
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys]

        for baseVersion in [Int64?.none, 7] {
            let now = try encoder.encode(ProQueueSyncRequest(items: [proItem], baseVersion: baseVersion))
            let before = try encoder.encode(TodaysSyncRequest(items: [proItem], baseVersion: baseVersion))
            XCTAssertEqual(String(decoding: now, as: UTF8.self), String(decoding: before, as: UTF8.self),
                           "an undeclared request encodes exactly as it did before the declaration (baseVersion \(String(describing: baseVersion)))")
        }

        // And on the wire: the real client's body, parsed, equals today's.
        let wire = Wire()
        defer { wire.session.invalidateAndCancel() }
        _ = try await wire.client.syncQueue(items: [item], baseVersion: 7)
        let sent = try XCTUnwrap(queuePosts(wire.take()).first)
        let sentObject = try XCTUnwrap(try JSONSerialization.jsonObject(with: sent.body) as? NSDictionary)
        let todayObject = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: encoder.encode(TodaysSyncRequest(items: [proItem], baseVersion: 7))) as? NSDictionary)
        XCTAssertEqual(sentObject, todayObject)
    }

    func test_aDeclaredRequest_roundTrips_andAnUndeclaredOneDecodesWithoutADeclaration() throws {
        let item = ProQueueSyncItem(podcastUrl: "p", episodeUrl: "e", episodeGuid: nil, sortOrder: 1, positionSec: nil,
                                    title: nil, podcastTitle: nil, artworkUrl: nil, durationSec: nil, clip: nil)
        let declared = ProQueueSyncRequest(items: [item], baseVersion: 7, declaration: .declared)
        let data = try JSONEncoder().encode(declared)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["clips"] as? Bool, true)
        XCTAssertEqual(object["topics"] as? Bool, true)
        XCTAssertEqual((object["baseVersion"] as? NSNumber)?.int64Value, 7)
        XCTAssertEqual((object["items"] as? [Any])?.count, 1)

        let decoded = try JSONDecoder().decode(ProQueueSyncRequest.self, from: data)
        XCTAssertEqual(decoded.declaration, .declared)
        XCTAssertEqual(decoded.baseVersion, 7)
        XCTAssertEqual(decoded.items.count, 1)

        let undeclared = try JSONDecoder().decode(
            ProQueueSyncRequest.self, from: JSONEncoder().encode(ProQueueSyncRequest(items: [item], baseVersion: 7)))
        XCTAssertNil(undeclared.declaration)
    }

    /// A carried row is echoed through the real client with every field the server gave it (the server
    /// stores only what the body carries, so a field left out is lost for the web too). The server's own row, the fixture
    /// response's moment row under an id this build cannot draw, goes the production way (decode, `carriedClipRows(in:)`,
    /// `pushItems`, the client's encoder), and the row sent is that row exactly: every field, the clip as its id alone, less only
    /// what the server assigns (`id`, `updatedAt`, `sortOrder`). A row the server sent without its optional fields is echoed
    /// without them: never an empty string, never a null.
    func test_aCarriedRow_echoesEveryFieldThePullGave_andLeavesAbsentFieldsAbsent() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "queue-sync-clips-response", withExtension: "json"))
        let file = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let fixtureMoment = try XCTUnwrap((file["queue"] as? [[String: Any]])?.first { ($0["clip"] as? [String: Any])?["parts"] == nil && $0["clip"] != nil })
        var pulled = fixtureMoment
        var clip = try XCTUnwrap(pulled["clip"] as? [String: Any])
        clip["id"] = "ultra-future:3b9e5c1a-72d4-4f08-8a6e-1c4d9b0f2e57"   // a kind this build cannot draw: carried
        pulled["clip"] = clip

        let optional = ["episodeGuid", "podcastTitle", "artUrl"]
        for (name, row) in [("every field", pulled), ("no optional field", pulled.filter { !optional.contains($0.key) })] {
            let item = try XCTUnwrap(QueueSyncItem(try JSONDecoder().decode(ProQueueItem.self, from: JSONSerialization.data(withJSONObject: row))))
            let carried = PlayerManager.carriedClipRows(in: [item])
            XCTAssertEqual(carried.count, 1, "[\(name)] the control: the row is carried")
            let echoed = PlayerManager.pushItems(for: [], declared: true, serverPositions: [:], carried: carried)

            let wire = Wire()
            defer { wire.session.invalidateAndCancel() }
            let sync: any SyncClient = wire.client
            try await sync.syncQueue(items: echoed, baseVersion: 8, declaration: .declared)
            let post = try XCTUnwrap(queuePosts(wire.take()).first, name)
            let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: post.body) as? [String: Any])
            let sentRow = try XCTUnwrap((object["items"] as? [[String: Any]])?.first, name)
            // The client spells item keys in snake_case and the art as `artwork_url`; the endpoint reads either spelling.
            let sent = Dictionary(uniqueKeysWithValues: sentRow.map { key, value -> (String, Any) in
                let parts = key.split(separator: "_").map(String.init)
                let camel = parts.prefix(1).joined() + parts.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
                return (camel == "artworkUrl" ? "artUrl" : camel, value)
            })

            var expected = row.filter { !["id", "updatedAt", "sortOrder"].contains($0.key) }
            expected["clip"] = ["id": clip["id"] as Any]
            expected["sortOrder"] = 1
            XCTAssertEqual(NSDictionary(dictionary: sent), NSDictionary(dictionary: expected),
                           "[\(name)] the echo is not the pulled row")
        }
    }

    /// The server's whole clip-aware push, rebuilt from its own rows and sent through the real client, is the fixture's canonical
    /// body: an episode row, a moment row, a topic row (`canonical`), and with a fourth unknown moment row
    /// (`canonicalUnknownClip`). Key order does not matter; key spelling is normalised, because the client writes snake_case
    /// (and `artwork_url` for `artUrl`) and the endpoint reads either, and inside `clip` it reads only `id`.
    func test_theClipAwarePush_isTheFixturesCanonicalBody_forTheCanonicalAndTheUnknownClipPush() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "queue-sync-clips-request", withExtension: "json"))
        let file = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        for name in ["canonical", "canonicalUnknownClip"] {
            let canonical = try XCTUnwrap(file[name] as? [String: Any], name)
            let rows = try XCTUnwrap(canonical["items"] as? [[String: Any]])
            let items = try rows.map { row -> QueueSyncItem in
                let clip = try (row["clip"] as? [String: Any]).map {
                    try JSONDecoder().decode(QueueSyncClip.self, from: JSONSerialization.data(withJSONObject: $0))
                }
                return QueueSyncItem(
                    podcastUrl: try XCTUnwrap(row["podcastUrl"] as? String), episodeUrl: try XCTUnwrap(row["episodeUrl"] as? String),
                    episodeGuid: row["episodeGuid"] as? String, sortOrder: try XCTUnwrap(row["sortOrder"] as? Int),
                    positionSec: nil, title: row["title"] as? String, podcastTitle: row["podcastTitle"] as? String,
                    artworkUrl: row["artUrl"] as? String, durationSec: nil, clip: clip)
            }
            let wire = Wire()
            defer { wire.session.invalidateAndCancel() }
            let sync: any SyncClient = wire.client
            try await sync.syncQueue(items: items, baseVersion: try XCTUnwrap(canonical["baseVersion"] as? Int64), declaration: .declared)
            let post = try XCTUnwrap(queuePosts(wire.take()).first, name)
            let sent = try XCTUnwrap(try JSONSerialization.jsonObject(with: post.body) as? [String: Any])
            let normalised = try XCTUnwrap(Self.normalisingKeys(sent) as? [String: Any], name)
            XCTAssertEqual(NSDictionary(dictionary: normalised), NSDictionary(dictionary: canonical), name)
        }
    }

    /// The wire key spellings the client uses, read the way the endpoint reads them: snake_case to camelCase, and `artworkUrl`
    /// (from `artwork_url`) as the fixture's `artUrl`.
    private static func normalisingKeys(_ value: Any) -> Any {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (key, inner) in dict {
                let parts = key.split(separator: "_").map(String.init)
                let camel = parts.prefix(1).joined() + parts.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
                out[camel == "artworkUrl" ? "artUrl" : camel] = normalisingKeys(inner)
            }
            return out
        }
        if let array = value as? [Any] { return array.map(normalisingKeys) }
        return value
    }

    // MARK: - The pull

    /// Only a declared pull asks for clip and topic rows; every pull asks for `enrich=cached`. The strings
    /// are the server's (its queue handler reads `clips`, `topics` and `enrich` from the query),
    /// written out here rather than composed from the client's constants, so a constant that drifts from the wire fails.
    func test_aDeclaredPull_requestsClipsAndTopics_andAnUndeclaredOneDoesNot() async throws {
        let wire = Wire()
        defer { wire.session.invalidateAndCancel() }
        let sync: any SyncClient = wire.client

        _ = try await sync.getQueueWithVersion(declaration: .declared)
        _ = try await sync.getQueueWithVersion(declaration: nil)
        _ = try await sync.getQueueWithVersion()
        _ = try await sync.getQueue()

        let gets = queueGets(wire.take())
        XCTAssertEqual(gets.map(\.query), ["clips=1&topics=1&enrich=cached", "enrich=cached", "enrich=cached", "enrich=cached"])
        XCTAssertEqual(QueueClipDeclaration.pullQuery, "clips=1&topics=1", "the declaration itself is unchanged: enrich is not part of it")
    }

    // MARK: - The declaration

    func test_theDeclaration_isClipsAndTopicsTogether() {
        XCTAssertEqual(QueueClipDeclaration.declared, QueueClipDeclaration(clips: true, topics: true),
                       "topics without clips is a 400 on the server, so the two travel together")
    }

    /// The server fixtures agree with the client and the server serves clip rows (and reports dropped clip ids), so clip
    /// sync is on. A test that needs the off state injects `PlayerManager.clipDeclarationSwitch`.
    func test_theSwitchIsOn() {
        XCTAssertTrue(QueueClipDeclaration.isOn)
    }

    func test_aProductionPlayerManager_declaresClipsOnlyWhileTheStoreIsOn() throws {
        let suite = "QueueClipDeclaration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let fresh = PlayerManager(audioManager: AudioManager(queueDefaults: defaults))

        XCTAssertEqual(fresh.clipDeclarationSwitch(), QueueClipDeclaration.isOn)
        XCTAssertFalse(fresh.queueSyncDeclaresClips)
        fresh.ultraIsEnabled = { true }
        XCTAssertEqual(fresh.queueSyncDeclaresClips, QueueClipDeclaration.isOn,
                       "with the store on, the declaration's flag decides, and it is on")
    }

    func test_aSyncDeclaresClips_onlyWhileTheSwitchAndTheStoreAgree() throws {
        let suite = "QueueClipDeclaration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let player = PlayerManager(audioManager: AudioManager(queueDefaults: defaults))
        let rows: [(switchOn: Bool, storeOn: Bool, declares: Bool)] = [
            (false, false, false), (true, false, false), (false, true, false), (true, true, true),
        ]
        for row in rows {
            player.clipDeclarationSwitch = { row.switchOn }
            player.ultraIsEnabled = { row.storeOn }
            XCTAssertEqual(player.queueSyncDeclaresClips, row.declares, "switch \(row.switchOn), store \(row.storeOn)")
            XCTAssertEqual(player.queueSyncDeclaresClips, player.canQueueClips, "one rule for adding and declaring")
        }
    }

    // MARK: - Through PlayerManager to the real client

    private func topicRow(of episode: String) throws -> QueueItem {
        let clip = try XCTUnwrap(QueueClip(
            id: topicId, title: "Why the tests were green", startSec: 110, endSec: 2100,
            parts: [QueueClipPart(startSec: 110, endSec: 420), QueueClipPart(startSec: 1800, endSec: 2100)],
            episodeGuid: episode))
        return QueueItem.clipRow(clip, source: UltraRunSource(
            episodeGuid: episode, podcastUrl: "https://feeds.example.com/the-long-road.xml",
            audioUrl: "https://cdn.example.com/\(episode).mp3", episodeTitle: "Episode \(episode)",
            podcastTitle: "The Long Road", artworkUrl: nil, durationSeconds: 3600))
    }

    /// The two new `SyncClient` requirements must dispatch to `YourPodsProClient`, not to the protocol's default (the
    /// `getCurrentPlayback` witness class): a signature that differs by one label compiles and silently sends nothing.
    func test_aDeclaredSync_throughPlayerManager_reachesTheRealClient() async throws {
        let wire = Wire()
        defer { wire.session.invalidateAndCancel() }
        let suite = "QueueClipDeclaration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let audio = AudioManager(queueDefaults: defaults)
        let episode = QueueItem(id: "e1", title: "Episode e1", podcastTitle: "The Long Road",
                                audioUrl: "https://cdn.example.com/e1.mp3", artworkUrl: nil, durationSeconds: 3600,
                                positionSeconds: 0, podcastUrl: "https://feeds.example.com/the-long-road.xml", pubDate: nil)
        audio.replaceQueue([episode, try topicRow(of: "e1")])
        let player = PlayerManager(audioManager: audio)
        player.clipDeclarationSwitch = { true }
        player.ultraIsEnabled = { true }
        player.setSyncClient(wire.client, deviceId: "declaration-device")
        await player.playbackSyncTask?.value
        _ = wire.take()   // the launch pulls are not the queue sync under test

        await player.syncQueueWithServer()

        let sent = wire.take()
        let gets = queueGets(sent)
        XCTAssertEqual(gets.map(\.query), ["clips=1&topics=1&enrich=cached"], "the pull declared, and asked for the cached answer")
        let post = try XCTUnwrap(queuePosts(sent).first, "no queue push reached the wire")
        let view = try QueueSyncServerView(body: post.body)
        XCTAssertTrue(view.clips && view.topics, "the push declared")
        XCTAssertEqual(view.baseVersion, 1, "a declared push is a versioned one: the stub's pull answered version 1")
        XCTAssertEqual(view.rows.map(\.clipId), [nil, topicId], "the topic row went as its clip id, the episode row as itself")
        XCTAssertEqual(view.rows.map(\.episodeGuid), ["e1", "e1"])
    }
}

// MARK: - The server's reading of a queue push

/// What the server's queue handler (at the commit the fixture is vendored from) makes of a `POST /queue/sync` body. Two
/// bodies that project equal are the same request to the server, whatever their key casing or extra fields.
///
/// Rules, each mirrored from the handler:
/// - Item fields are read in either casing: `"podcastUrl"`/`"podcast_url"`, `"episodeUrl"`/`"episode_url"`,
///   `"episodeGuid"`/`"episode_guid"` (empty reads as no guid). An item with no `episodeUrl` is skipped.
/// - A row's `clip` is read only when the body declares `"clips": true`, and only `clip.id` of it is read; every other key of `clip` is a copy the server takes from its own moment or topic.
/// - `clips` and `topics` are JSON booleans; absent or `null` reads as not declared.
/// - `baseVersion` is read first, and `base_version` only when it is absent.
/// - Not mirrored: the title, artwork, sort order and duration the handler also reads (the client sends them and the fixture
///   does not), and the server's drop of an item whose clip id is malformed or unknown.
fileprivate struct QueueSyncServerView: Equatable {
    struct Row: Equatable {
        let podcastUrl: String
        let episodeUrl: String
        let episodeGuid: String?
        let clipId: String?
    }

    let rows: [Row]
    let clips: Bool
    let topics: Bool
    let baseVersion: Int64?

    private struct Header: Decodable {
        let clips: Bool?
        let topics: Bool?
        let baseVersion: Int64?
        let snakeBaseVersion: Int64?

        private enum CodingKeys: String, CodingKey {
            case clips, topics, baseVersion, snakeBaseVersion = "base_version"
        }
    }

    init(body: Data) throws {
        let header = try JSONDecoder().decode(Header.self, from: body)
        let declaresClips = header.clips ?? false
        clips = declaresClips
        topics = header.topics ?? false
        baseVersion = header.baseVersion ?? header.snakeBaseVersion
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let items = object["items"] as? [[String: Any]] ?? []
        rows = items.compactMap { item in
            let episodeUrl = Self.string(item, "episodeUrl", "episode_url")
            guard !episodeUrl.isEmpty else { return nil }
            let guid = Self.string(item, "episodeGuid", "episode_guid")
            let clip = declaresClips ? item["clip"] as? [String: Any] : nil
            return Row(podcastUrl: Self.string(item, "podcastUrl", "podcast_url"), episodeUrl: episodeUrl,
                       episodeGuid: guid.isEmpty ? nil : guid, clipId: clip.map { Self.string($0, "id") })
        }
    }

    /// `strFrom`: the first of `keys` that is present as a string, else the empty string.
    private static func string(_ object: [String: Any], _ keys: String...) -> String {
        for key in keys {
            if let value = object[key] as? String { return value }
        }
        return ""
    }
}

// MARK: - Recording stub

/// Records each request's method, path, query and body, per host, and answers the queue routes an empty queue at version 1.
/// It asserts nothing: the tests read what it recorded (`ProWireCasingAuditTests` bars assertions inside a handler).
private final class DeclarationWireProtocol: URLProtocol {
    struct Request { let method: String; let path: String; let query: String?; let body: Data }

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
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
        }
        Self.records.append(host: url.host ?? "",
                            Request(method: request.httpMethod ?? "GET", path: url.path, query: url.query, body: body))
        let reply: String
        if url.path.hasSuffix("/queue/sync") || url.path.hasSuffix("/queue") {
            reply = #"{"queue":[],"version":1}"#
        } else if url.path.hasSuffix("/playback/current") {
            reply = #"{"state":null}"#
        } else {
            reply = #"{"states":[],"timestamp":"fixture-token"}"#
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
