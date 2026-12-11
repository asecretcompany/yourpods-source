import XCTest
@testable import YourPods

/// The real `YourPodsProClient` driven against fourteen of the server's own fixtures (vendored in two sets of seven, all byte for
/// byte in `Fixtures/`, each with a `.provenance.json`), so the wire shapes this app sends are proven against the server's
/// contract rather than against what the app meant to send.
///
/// One test per fixture, each asserting exactly what the fixtures README allows for it. The rule differs by
/// endpoint, because the endpoints differ: `canonical` exactly where the endpoint has one spelling, a subset or superset
/// where the client legitimately omits or adds one key, and a per-key choice of spelling for `/queue/sync`, whose handler
/// accepts both casings and whose iOS body is snake_case by design.
///
/// The calls that are `SyncClient` requirements go through `any SyncClient`, not through the concrete client: a signature
/// that stops witnessing the requirement would dispatch to the protocol's no-op default and send nothing (the capture would
/// be empty, and `CapturingURLProtocol.sentBody` fails on that rather than skipping). `pushStatsEvents`, `resolveConflict`,
/// `migrate`, `forkProfile` and `resolveAllConflicts` are not `SyncClient` requirements, so those rows call `YourPodsProClient`
/// itself, and `syncAnnotations` goes through `AnnotationSyncCapable`, the protocol it is a requirement of.
///
/// Skipped on purpose: `stats-response-pro.json` (wrong on the server side, so nothing here should be held to it), and
/// `annotations-create-request.json`, which is vendored with its set but has no row here because iOS never calls
/// `POST /annotations` (the web's note create).
@MainActor
final class ServerRequestFixtureTests: XCTestCase {

    // MARK: - Transport

    private var proClient: YourPodsProClient!
    /// The same client, held as the protocol: the rows whose method is a `SyncClient` requirement call through this.
    private var client: (any SyncClient)!

    override func setUp() async throws {
        try await super.setUp()
        CapturingURLProtocol.reset()
        let real = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: StubAuthProvider(),
                                     session: CapturingURLProtocol.session())
        proClient = real
        client = real
    }

    override func tearDown() async throws {
        CapturingURLProtocol.reset()
        proClient = nil
        client = nil
        try await super.tearDown()
    }

    // MARK: - Fixture access

    private func canonical(_ name: String) throws -> [String: Any] {
        try XCTUnwrap(ServerFixtures.object(name)["canonical"] as? [String: Any], "\(name).json has no canonical object")
    }

    /// A fixture whose `canonical` is an array of bodies (the hide and unhide fixtures send one object per episode).
    private func canonicalArray(_ name: String) throws -> [[String: Any]] {
        try XCTUnwrap(ServerFixtures.object(name)["canonical"] as? [[String: Any]], "\(name).json has no canonical array")
    }

    /// An object under `key` of the fixture `name` other than `canonical` (`canonicalSingle`, `legacySnake`).
    private func fixtureObject(_ name: String, _ key: String) throws -> [String: Any] {
        try XCTUnwrap(ServerFixtures.object(name)[key] as? [String: Any], "\(name).json has no \(key) object")
    }

    private func string(_ object: [String: Any], _ key: String) throws -> String {
        try XCTUnwrap(object[key] as? String, "the fixture has no string \(key)")
    }

    // MARK: - queue-sync-request

    /// Where `Handler.SyncQueue` reads an item key from: `strFrom(m, <camelCase>, <snake_case>)`
    /// for the strings, `m["sortOrder"]` then `m["sort_order"]`, and `baseVersion` then `base_version` at the top level.
    /// Note `artUrl`'s snake spelling is `artwork_url`, not `art_url`: the handler reads only the former.
    private static let queueItemSnakeSpelling: [String: String] = [
        "podcastUrl": "podcast_url", "episodeUrl": "episode_url", "episodeGuid": "episode_guid",
        "title": "episode_title", "podcastTitle": "podcast_title", "artUrl": "artwork_url", "sortOrder": "sort_order",
    ]

    /// For `key`, exactly one of its two spellings is in `sent`, and it carries `expected`.
    private func assertOneSpelling(of key: String, or snake: String, in sent: [String: Any], expected: Any?,
                                   file: StaticString = #filePath, line: UInt = #line) {
        let present = [key, snake].filter { sent[$0] != nil }
        XCTAssertEqual(present.count, 1, "\(key): the handler reads \(key) or \(snake), and the client sent \(present)", file: file, line: line)
        guard let spelling = present.first, let value = sent[spelling], let expected else { return }
        XCTAssertTrue(ServerFixtures.jsonValuesEqual(value, expected), "\(spelling): sent \(value), the fixture's \(key) is \(expected)", file: file, line: line)
    }

    /// Row `queue-sync-request`, `syncQueue(items:baseVersion: 0, declaration: nil)`. Snake by design:
    /// `artworkUrl` would drop the art, because the handler reads `artUrl` or `artwork_url` and nothing else. For every key of
    /// `canonical`, exactly one of the handler's spellings is present with the canonical value, and the two spellings the
    /// handler does not read for the art (`artworkUrl`, `art_url`) are absent.
    func test_queueSyncRequest_eachCanonicalKeyIsSentInOneOfTheHandlersSpellings() async throws {
        let body = try canonical("queue-sync-request")
        let canonicalItem = try XCTUnwrap((body["items"] as? [[String: Any]])?.first, "queue-sync-request.json has no canonical item")
        let item = QueueSyncItem(
            podcastUrl: try string(canonicalItem, "podcastUrl"), episodeUrl: try string(canonicalItem, "episodeUrl"),
            episodeGuid: try string(canonicalItem, "episodeGuid"),
            sortOrder: try XCTUnwrap(canonicalItem["sortOrder"] as? Int), positionSec: nil,
            title: try string(canonicalItem, "title"), podcastTitle: try string(canonicalItem, "podcastTitle"),
            artworkUrl: try string(canonicalItem, "artUrl"))

        _ = try await client.syncQueue(items: [item], baseVersion: 0, declaration: nil)

        let sent = try CapturingURLProtocol.sentObject(from: "syncQueue(items:baseVersion:declaration:)")
        try CapturingURLProtocol.assertSentToFixtureEndpoint("queue-sync-request", from: "syncQueue(items:baseVersion:declaration:)")
        assertOneSpelling(of: "baseVersion", or: "base_version", in: sent, expected: body["baseVersion"])
        let sentItems = try XCTUnwrap(sent["items"] as? [[String: Any]], "the body has no items array")
        XCTAssertEqual(sentItems.count, 1)
        let sentItem = try XCTUnwrap(sentItems.first)
        for (key, expected) in canonicalItem {
            let snake = try XCTUnwrap(Self.queueItemSnakeSpelling[key], "the fixture item has a key (\(key)) this test has no handler spelling for")
            assertOneSpelling(of: key, or: snake, in: sentItem, expected: expected)
        }
        XCTAssertNil(sentItem["artworkUrl"], "artworkUrl: the handler does not read it, so the art would be dropped")
        XCTAssertNil(sentItem["art_url"], "art_url: the handler does not read it, so the art would be dropped")
    }

    /// `queueItemSnakeSpelling` is hard-coded from the handler's `strFrom` calls. The fixture's `legacySnake` is the
    /// server's own statement of the same spellings (its note says the artwork one is `artwork_url`, and why), so the table is
    /// held against it: a spelling the server changes fails here at the next vendoring, not silently in production. Every
    /// canonical key's snake spelling must be a key of the legacy item, with the same value, and nothing else.
    func test_queueSyncSpellingTable_agreesWithTheFixturesLegacySnake() throws {
        let fixture = try ServerFixtures.object("queue-sync-request")
        let canonicalBody = try XCTUnwrap(fixture["canonical"] as? [String: Any])
        let snakeBody = try XCTUnwrap(fixture["legacySnake"] as? [String: Any], "queue-sync-request.json has no legacySnake object")
        let canonicalItem = try XCTUnwrap((canonicalBody["items"] as? [[String: Any]])?.first)
        let snakeItem = try XCTUnwrap((snakeBody["items"] as? [[String: Any]])?.first, "legacySnake has no item")

        XCTAssertEqual(Set(Self.queueItemSnakeSpelling.keys), Set(canonicalItem.keys), "the table names exactly the canonical item's keys")
        XCTAssertEqual(Set(Self.queueItemSnakeSpelling.values), Set(snakeItem.keys), "and exactly the legacy item's keys")
        for (key, snake) in Self.queueItemSnakeSpelling {
            let legacyValue = try XCTUnwrap(snakeItem[snake], "legacySnake has no \(snake) for \(key)")
            XCTAssertTrue(ServerFixtures.jsonValuesEqual(legacyValue, try XCTUnwrap(canonicalItem[key])),
                          "\(key) / \(snake): the two spellings carry the same value")
        }
        XCTAssertNotNil(snakeBody["base_version"], "the top-level baseVersion's snake spelling")
        XCTAssertTrue(ServerFixtures.jsonValuesEqual(try XCTUnwrap(snakeBody["base_version"]), try XCTUnwrap(canonicalBody["baseVersion"])))
    }

    // MARK: - queue-add-request

    /// Row `queue-add-request`, `addToQueue(item:addToTop: false)`: this endpoint has one spelling per key,
    /// so the body is `canonical` exactly. Its `artUrl` is the plain `art_url` in snake case, not `/queue/sync`'s `artwork_url`.
    func test_queueAddRequest_matchesCanonicalExactly() async throws {
        let body = try canonical("queue-add-request")
        let item = QueueSyncItem(
            podcastUrl: try string(body, "podcastUrl"), episodeUrl: try string(body, "episodeUrl"),
            episodeGuid: try string(body, "episodeGuid"), sortOrder: 0, positionSec: nil,
            title: try string(body, "title"), podcastTitle: try string(body, "podcastTitle"),
            artworkUrl: try string(body, "artUrl"))

        _ = try await client.addToQueue(item: item, addToTop: false)

        let sent = try CapturingURLProtocol.sentObject(from: "addToQueue(item:addToTop:)")
        try CapturingURLProtocol.assertSentToFixtureEndpoint("queue-add-request", from: "addToQueue(item:addToTop:)")
        ServerFixtures.assertMatchesCanonical(sent, body)
    }

    // MARK: - stats-events-request

    /// An event carrying the fixture's `clientUuid` and `timestamp`. `ProStatsEvent.init` mints both itself (a fresh UUID and
    /// the current time), so an event the fixture can be compared with can only come from its decoder: the fixture's own
    /// item, plus the `actuallyPlayed` the model derives from the event type (`true` for a listen, `false` for a skip), which
    /// the fixture leaves out and the decoder requires.
    private func statsEvent(from canonicalItem: [String: Any]) throws -> ProStatsEvent {
        var item = canonicalItem
        item["actuallyPlayed"] = (canonicalItem["eventType"] as? String) == "listen"
        return try JSONDecoder().decode(ProStatsEvent.self, from: JSONSerialization.data(withJSONObject: item))
    }

    /// Row `stats-events-request`, `pushStatsEvents` with the two canonical events. Per item, every
    /// `canonical` key is sent with its value, and the only key beyond them is `actuallyPlayed` (the handler reads it; the
    /// fixture omits it). `timestamp` is compared as an instant, because the client writes fractional seconds. The second
    /// event has no `episodeGuid`, and the body omits the key rather than sending a `null` for it.
    func test_statsEventsRequest_everyCanonicalKeyIsSent_andNothingBeyondActuallyPlayed() async throws {
        let canonicalItems = try XCTUnwrap(ServerFixtures.object("stats-events-request")["canonical"] as? [[String: Any]],
                                           "stats-events-request.json has no canonical array")
        XCTAssertEqual(canonicalItems.count, 2)
        let events = try canonicalItems.map(statsEvent(from:))

        // `pushStatsEvents` is not a `SyncClient` requirement, so this row calls the concrete client.
        try await proClient.pushStatsEvents(events)

        let sentItems = try CapturingURLProtocol.sentArray(from: "pushStatsEvents(_:)")
        try CapturingURLProtocol.assertSentToFixtureEndpoint("stats-events-request", from: "pushStatsEvents(_:)")
        XCTAssertEqual(sentItems.count, canonicalItems.count)
        for (sent, expected) in zip(sentItems, canonicalItems) {
            ServerFixtures.assertMatchesCanonical(sent, expected, instantKeys: ["timestamp"], allowedExtraKeys: ["actuallyPlayed"])
        }
        if sentItems.count == 2 {
            XCTAssertNil(sentItems[1]["episodeGuid"], "the second event has no episodeGuid: the key is absent, not null")
        }
    }

    /// The row above builds its events from the fixture's decoder and adds `actuallyPlayed` itself, which mirrors
    /// `ProStatsEvent.init`'s rule in the test. This one builds the events with production's own initializer, so the
    /// derivation under test is production's: `actuallyPlayed` is true for a listen and false for a skip. The initializer mints
    /// the dedup UUID and the timestamp itself, so those two are checked for shape rather than value; every other key is the
    /// fixture's, and the body has no key beyond the fixture's and `actuallyPlayed`.
    func test_statsEventsRequest_builtByTheProductionInitializer_matchesTheFixtureAndDerivesActuallyPlayed() async throws {
        let canonicalItems = try XCTUnwrap(ServerFixtures.object("stats-events-request")["canonical"] as? [[String: Any]],
                                           "stats-events-request.json has no canonical array")
        let events = try canonicalItems.map { item -> ProStatsEvent in
            let eventType = try XCTUnwrap((item["eventType"] as? String).flatMap(ProStatsEventType.init(rawValue:)),
                                          "the fixture's eventType is one this build knows")
            return ProStatsEvent(
                podcastUrl: item["podcastUrl"] as? String, episodeUrl: try string(item, "episodeUrl"),
                episodeGuid: item["episodeGuid"] as? String, eventType: eventType,
                fromPosSec: try XCTUnwrap((item["fromPosSec"] as? NSNumber)?.doubleValue),
                toPosSec: try XCTUnwrap((item["toPosSec"] as? NSNumber)?.doubleValue),
                durationSec: try XCTUnwrap((item["durationSec"] as? NSNumber)?.doubleValue),
                contentSec: try XCTUnwrap((item["contentSec"] as? NSNumber)?.doubleValue),
                speed: try XCTUnwrap((item["speed"] as? NSNumber)?.doubleValue), deviceId: try string(item, "deviceId"))
        }

        try await proClient.pushStatsEvents(events)

        let sentItems = try CapturingURLProtocol.sentArray(from: "pushStatsEvents(_:)")
        XCTAssertEqual(sentItems.count, canonicalItems.count)
        for (sent, expected) in zip(sentItems, canonicalItems) {
            var comparable = expected
            // Minted by the initializer: a fresh UUID and the current time. Their shape is checked, not their value.
            XCTAssertNotNil((sent["clientUuid"] as? String).flatMap(UUID.init(uuidString:)), "a UUID: \(String(describing: sent["clientUuid"]))")
            XCTAssertNotNil((sent["timestamp"] as? String).flatMap(fractionalInstant), "an RFC 3339 instant: \(String(describing: sent["timestamp"]))")
            comparable["clientUuid"] = sent["clientUuid"]
            comparable["timestamp"] = sent["timestamp"]
            // `actuallyPlayed` is production's rule, read back from the wire, not recomputed here.
            let eventType = try string(expected, "eventType")
            XCTAssertEqual(sent["actuallyPlayed"] as? Bool, eventType == "listen" ? true : false,
                           "\(eventType): a listen was really played, a skip was not")
            ServerFixtures.assertMatchesCanonical(sent, comparable, instantKeys: ["timestamp"], allowedExtraKeys: ["actuallyPlayed"])
        }
    }

    private func fractionalInstant(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }

    // MARK: - sync-conflicts-resolve-request

    /// Row `sync-conflicts-resolve-request`, `resolveConflict(episodeUrl:podcastUrl:position: 828, duration: 3600)`
    /// (the explicit-position shape). Everything sent is in `canonical` with the same value, and the one
    /// key the client may leave out is `episodeGuid`, which this call has no parameter for.
    func test_syncConflictsResolveRequest_sendsOnlyCanonicalKeysWithEqualValues() async throws {
        let body = try canonical("sync-conflicts-resolve-request")

        // `resolveConflict` is not a `SyncClient` requirement, so this row calls the concrete client.
        try await proClient.resolveConflict(episodeUrl: try string(body, "episodeUrl"), podcastUrl: try string(body, "podcastUrl"),
                                            position: 828, duration: 3600)

        let sent = try CapturingURLProtocol.sentObject(from: "resolveConflict(episodeUrl:podcastUrl:position:duration:)")
        try CapturingURLProtocol.assertSentToFixtureEndpoint("sync-conflicts-resolve-request", from: "resolveConflict(episodeUrl:podcastUrl:position:duration:)")
        ServerFixtures.assertMatchesCanonical(sent, body, allowedMissingKeys: ["episodeGuid"])
    }

    // MARK: - sync-conflicts-resolve-resolution-request

    /// Row `sync-conflicts-resolve-resolution-request`, `resolveConflict(episodeUrl:resolution: .local)` (the sync contract,
    /// the shape for a conflict the server recorded): `canonical` exactly.
    func test_syncConflictsResolveResolutionRequest_matchesCanonicalExactly() async throws {
        let body = try canonical("sync-conflicts-resolve-resolution-request")

        // `resolveConflict` is not a `SyncClient` requirement, so this row calls the concrete client.
        try await proClient.resolveConflict(episodeUrl: try string(body, "episodeUrl"), resolution: .local)

        let sent = try CapturingURLProtocol.sentObject(from: "resolveConflict(episodeUrl:resolution:)")
        try CapturingURLProtocol.assertSentToFixtureEndpoint("sync-conflicts-resolve-resolution-request", from: "resolveConflict(episodeUrl:resolution:)")
        ServerFixtures.assertMatchesCanonical(sent, body)
    }

    // MARK: - sync-conflicts-resolve-url-rewrite-request

    /// Row `sync-conflicts-resolve-url-rewrite-request`, `resolveUrlRewrite(oldUrl:newUrl:accept: true)` (the sync contract
    /// rule 11): `canonical` exactly.
    func test_syncConflictsResolveUrlRewriteRequest_matchesCanonicalExactly() async throws {
        let body = try canonical("sync-conflicts-resolve-url-rewrite-request")
        CapturingURLProtocol.reset(responseBody: Data(#"{"message":"url rewrite accepted","updated":1}"#.utf8))

        _ = try await client.resolveUrlRewrite(oldUrl: try string(body, "oldUrl"), newUrl: try string(body, "newUrl"), accept: true)

        let sent = try CapturingURLProtocol.sentObject(from: "resolveUrlRewrite(oldUrl:newUrl:accept:)")
        try CapturingURLProtocol.assertSentToFixtureEndpoint("sync-conflicts-resolve-url-rewrite-request", from: "resolveUrlRewrite(oldUrl:newUrl:accept:)")
        ServerFixtures.assertMatchesCanonical(sent, body)
    }

    // MARK: - episodes-hide-request

    /// Row `episodes-hide-request`, `hideEpisodes(_:)` (camelCase by reference). iOS always sends the array
    /// form, so the fixture's `canonicalSingle` (the object form) does not apply to a hide: the body is `canonical`, item for
    /// item, and the handler's `{episodeUrl, podcastUrl}` is every key of each.
    func test_episodesHideRequest_matchesCanonical_itemForItem() async throws {
        let expected = try canonicalArray("episodes-hide-request")
        XCTAssertEqual(expected.count, 2)
        let episodes = try expected.map {
            ProHideEpisodeRequest(episodeUrl: try string($0, "episodeUrl"), podcastUrl: try string($0, "podcastUrl"))
        }

        try await client.hideEpisodes(episodes)

        let sent = try CapturingURLProtocol.sentArray(from: "hideEpisodes(_:)")
        try CapturingURLProtocol.assertSentToFixtureEndpoint("episodes-hide-request", from: "hideEpisodes(_:)")
        XCTAssertEqual(sent.count, expected.count)
        for (sentItem, expectedItem) in zip(sent, expected) {
            ServerFixtures.assertMatchesCanonical(sentItem, expectedItem)
        }
    }

    // MARK: - episodes-unhide-request

    /// Row `episodes-unhide-request`, the single `unhideEpisode(episodeUrl:)`: the object form every shipped client sent before
    /// the array existed, so the body is the fixture's `canonicalSingle` exactly.
    func test_episodesUnhideRequest_theSingleUnhide_matchesCanonicalSingle() async throws {
        let expected = try fixtureObject("episodes-unhide-request", "canonicalSingle")

        try await client.unhideEpisode(episodeUrl: try string(expected, "episodeUrl"))

        let sent = try CapturingURLProtocol.sentObject(from: "unhideEpisode(episodeUrl:)")
        try CapturingURLProtocol.assertSentToFixtureEndpoint("episodes-unhide-request", from: "unhideEpisode(episodeUrl:)")
        ServerFixtures.assertMatchesCanonical(sent, expected)
    }

    /// Row `episodes-unhide-request`, the batch `unhideEpisodes(_:)`: the array form, so the body is
    /// `canonical`, item for item, in one request.
    func test_episodesUnhideRequest_theBatchUnhide_matchesCanonical_itemForItem() async throws {
        let expected = try canonicalArray("episodes-unhide-request")
        XCTAssertEqual(expected.count, 2)

        try await client.unhideEpisodes(try expected.map { try string($0, "episodeUrl") })

        XCTAssertEqual(CapturingURLProtocol.requests.count, 1, "two episodes go in one request")
        let sent = try CapturingURLProtocol.sentArray(from: "unhideEpisodes(_:)")
        try CapturingURLProtocol.assertSentToFixtureEndpoint("episodes-unhide-request", from: "unhideEpisodes(_:)")
        XCTAssertEqual(sent.count, expected.count)
        for (sentItem, expectedItem) in zip(sent, expected) {
            ServerFixtures.assertMatchesCanonical(sentItem, expectedItem)
        }
    }

    // MARK: - subscriptions-remove-request

    /// Row `subscriptions-remove-request`, `pushSubscriptions(add: [], remove:)`, which sends `removeSubscription`. The fixture's
    /// `canonical` is the documented `{podcastUrl}`, and `legacySnake` is the twin iOS sends (`{podcast_url}`, from the shared
    /// snake_case encoder), which the handler also reads. The client is held to the twin, so the wire does not change, and
    /// held away from `canonical`, so the gap stays visible instead of passing silently.
    func test_subscriptionsRemoveRequest_matchesLegacySnake_theTwinTheHandlerReads() async throws {
        let canonicalBody = try canonical("subscriptions-remove-request")
        let legacySnake = try fixtureObject("subscriptions-remove-request", "legacySnake")

        _ = try await client.pushSubscriptions(add: [], remove: [try string(legacySnake, "podcast_url")], deviceId: "fixture-device")

        let sent = try CapturingURLProtocol.sentObject(from: "pushSubscriptions(add:remove:deviceId:)")
        try CapturingURLProtocol.assertSentToFixtureEndpoint("subscriptions-remove-request", from: "pushSubscriptions(add:remove:deviceId:)")
        ServerFixtures.assertMatchesCanonical(sent, legacySnake)
        XCTAssertFalse(ServerFixtures.jsonValuesEqual(sent, canonicalBody),
                       "iOS keeps the snake twin; moving to camelCase {podcastUrl} is a wire change for the server side, not this client")
    }

    // MARK: - sync-conflicts-resolve-all-request

    /// Row `sync-conflicts-resolve-all-request`, `resolveAllConflicts(strategy:)`. The only key is
    /// the one word `strategy`, so there is no casing axis: `canonical` exactly. The client method has no production caller
    /// today; it is pinned because the method exists and the server documents its body.
    func test_syncConflictsResolveAllRequest_matchesCanonicalExactly() async throws {
        let body = try canonical("sync-conflicts-resolve-all-request")

        // `resolveAllConflicts` is not a `SyncClient` requirement, so this row calls the concrete client.
        try await proClient.resolveAllConflicts(strategy: try string(body, "strategy"))

        let sent = try CapturingURLProtocol.sentObject(from: "resolveAllConflicts(strategy:)")
        try CapturingURLProtocol.assertSentToFixtureEndpoint("sync-conflicts-resolve-all-request", from: "resolveAllConflicts(strategy:)")
        ServerFixtures.assertMatchesCanonical(sent, body)
    }

    func test_automaticSleepTimerSettingsPatchMatchesServerContract() async throws {
        let fixture = "settings-profile-sleep-timer-request"
        // The server's `canonical` is the full state with the timer off; `canonicalSparse` is the later
        // PATCH that turns it on and sends nothing else (the fixture's note explains why Enabled is false).
        let full: [(String, AnyCodableValue)] = [
            ("sleepTimerAutoEnabled", .bool(false)),
            ("sleepTimerAutoStartMinute", .int(1350)),
            ("sleepTimerAutoEndMinute", .int(390)),
            ("sleepTimerAutoMinutes", .int(45)),
            ("sleepTimerAutoMode", .string("endOfEpisode")),
        ]
        let sparse: [(String, AnyCodableValue)] = [("sleepTimerAutoEnabled", .bool(true))]
        for (example, keys) in [("canonicalSparse", sparse), ("canonical", full)] {
            let profileName = "yourpodspro"
            let suite = "SleepTimerFixture.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = SettingsManager(defaults: defaults)
            let server = ProProfileSettings(profileName: profileName, payload: settings.asProfilePayload(), updatedAt: nil)
            XCTAssertTrue(settings.applyFromProfile(server, profileName: profileName).isEmpty)
            for (key, value) in keys {
                switch value {
                case .bool(let flag): defaults.set(flag, forKey: key)
                case .int(let minutes): defaults.set(minutes, forKey: key)
                case .string(let mode): defaults.set(mode, forKey: key)
                default: XCTFail("Unexpected wire type for \(key)")
                }
            }

            let patch = settings.applyFromProfile(server, profileName: profileName)
            XCTAssertEqual(patch, Dictionary(uniqueKeysWithValues: keys))
            CapturingURLProtocol.reset(responseBody: Data(#"{"profileName":"yourpodspro","payload":{}}"#.utf8))
            try await client.patchProfileSettings(profileName: profileName, payload: patch)
            let call = "patchProfileSettings(profileName:payload:)"
            try CapturingURLProtocol.assertSentToFixtureEndpoint(fixture, from: call)
            let sent = try CapturingURLProtocol.sentObject(from: call)
            ServerFixtures.assertMatchesCanonical(sent, try fixtureObject(fixture, example))
        }
    }

    // MARK: - settings-profile-fork-request

    /// Row `settings-profile-fork-request`, `forkProfile(from:to:)` (the sync contract client rules 4 and 6): `canonical`
    /// exactly. Both names are real fork names ("home" to "commute"), so `canonicalProfileName` passes them unchanged and a
    /// lost `sourceProfile` would show.
    func test_settingsProfileForkRequest_matchesCanonicalExactly() async throws {
        let body = try canonical("settings-profile-fork-request")

        // `forkProfile` is not a `SyncClient` requirement, so this row calls the concrete client.
        try await proClient.forkProfile(from: try string(body, "sourceProfile"), to: try string(body, "newProfile"))

        let sent = try CapturingURLProtocol.sentObject(from: "forkProfile(from:to:)")
        try CapturingURLProtocol.assertSentToFixtureEndpoint("settings-profile-fork-request", from: "forkProfile(from:to:)")
        ServerFixtures.assertMatchesCanonical(sent, body)
    }

    // MARK: - migrate-request

    /// Row `migrate-request`, `migrate(subscriptions:episodeActions:)`: `canonical` exactly. The
    /// `EpisodeAction`s come from the fixture's own items, with the timestamp turned into the epoch seconds the model holds;
    /// `EpisodeAction.isoWithTZ` writes whole seconds with a `Z`, so the strings compare byte for byte. The second action has no
    /// `episodeGuid` and no `totalSec`, and both keys are absent on the wire, not `null`: the handler would read a `null`
    /// guid as an empty one.
    func test_migrateRequest_matchesCanonicalExactly() async throws {
        let body = try canonical("migrate-request")
        // The default body does not decode as `ProMigrateResponse`.
        CapturingURLProtocol.reset(responseBody: Data(#"{"message":"ok","subscriptionsCount":2,"episodeActionsCount":2}"#.utf8))
        let canonicalActions = try XCTUnwrap(body["episodeActions"] as? [[String: Any]], "migrate-request.json has no episodeActions")
        XCTAssertEqual(canonicalActions.count, 2)
        let actions = try canonicalActions.map { item -> EpisodeAction in
            let instant = try XCTUnwrap(ISO8601DateFormatter().date(from: try string(item, "timestamp")), "the fixture's timestamp is RFC 3339")
            return EpisodeAction(
                podcast: try string(item, "podcastUrl"), episode: try string(item, "episodeUrl"), guid: item["episodeGuid"] as? String,
                action: try string(item, "action"), timestamp: Int(instant.timeIntervalSince1970),
                position: (item["positionSec"] as? NSNumber)?.intValue, started: nil,
                total: (item["totalSec"] as? NSNumber)?.intValue, device: nil)
        }

        // `migrate` is not a `SyncClient` requirement, so this row calls the concrete client.
        _ = try await proClient.migrate(subscriptions: try XCTUnwrap(body["subscriptions"] as? [String], "migrate-request.json has no subscriptions"),
                                        episodeActions: actions)

        let sent = try CapturingURLProtocol.sentObject(from: "migrate(subscriptions:episodeActions:)")
        try CapturingURLProtocol.assertSentToFixtureEndpoint("migrate-request", from: "migrate(subscriptions:episodeActions:)")
        ServerFixtures.assertMatchesCanonical(sent, body)
        let sentActions = try XCTUnwrap(sent["episodeActions"] as? [[String: Any]], "the body has no episodeActions array")
        if sentActions.count == 2 {
            XCTAssertNil(sentActions[1]["episodeGuid"], "the second action has no episodeGuid: the key is absent, not null")
            XCTAssertNil(sentActions[1]["totalSec"], "the second action has no totalSec: the key is absent, not null")
        }
    }

    // MARK: - annotations-sync-request

    /// Row `annotations-sync-request`, `syncAnnotations(_:)` through `AnnotationSyncCapable`: the
    /// body is `{annotations: [...]}`, and each item is its fixture item. The items are the fixture's own, decoded into
    /// `SyncAnnotationItem` with a decoder that reads RFC 3339 with and without fractional seconds (item 2's `updatedAt` has
    /// `.250`, which `.iso8601` rejects). `JSONDecoder` ignores keys the model lacks, so the decode proves nothing about
    /// coverage: the per-item comparison is what proves the model carries every key, and it reports "the client left out keys
    /// the fixture has". `updatedAt` is compared as an instant, because the client writes fractional seconds and the fixture does
    /// not, and instants are compared at the top level only, so the items are compared one by one.
    func test_annotationsSyncRequest_matchesCanonical_itemForItem() async throws {
        let body = try canonical("annotations-sync-request")
        let canonicalItems = try XCTUnwrap(body["annotations"] as? [[String: Any]], "annotations-sync-request.json has no annotations")
        XCTAssertEqual(canonicalItems.count, 3)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard let date = fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "\(text) is not an RFC 3339 instant")
            }
            return date
        }
        let items = try decoder.decode([SyncAnnotationItem].self, from: JSONSerialization.data(withJSONObject: canonicalItems))
        // `annotations` is non-optional in `AnnotationSyncResponse`.
        CapturingURLProtocol.reset(responseBody: Data(#"{"synced":3,"annotations":[],"syncedAt":"2026-10-22T10:10:01Z"}"#.utf8))
        let annotations: any AnnotationSyncCapable = proClient

        _ = try await annotations.syncAnnotations(items)

        let sent = try CapturingURLProtocol.sentObject(from: "syncAnnotations(_:)")
        try CapturingURLProtocol.assertSentToFixtureEndpoint("annotations-sync-request", from: "syncAnnotations(_:)")
        XCTAssertEqual(Set(sent.keys), ["annotations"])
        let sentItems = try XCTUnwrap(sent["annotations"] as? [[String: Any]], "the body has no annotations array")
        XCTAssertEqual(sentItems.count, canonicalItems.count)
        for (sentItem, expectedItem) in zip(sentItems, canonicalItems) {
            ServerFixtures.assertMatchesCanonical(sentItem, expectedItem, instantKeys: ["updatedAt"])
        }
    }

    // MARK: - settings-profile-response

    /// Row `settings-profile-response`, `getProfileSettings(profileName:)` on the fixture body (served as the response). The
    /// client reads it with `try?`, so a body it cannot decode comes back `nil`: that is the failure to look for. The payload
    /// keeps `futureKey`, a key this build has never heard of.
    func test_settingsProfileResponse_decodesIntoTheProfileSettings() async throws {
        CapturingURLProtocol.reset(responseBody: try ServerFixtures.data("settings-profile-response"))

        let result = try await client.getProfileSettings(profileName: "yourpodspro")

        let settings = try XCTUnwrap(result, "getProfileSettings(profileName:) returned nil: the fixture body did not decode, or the call never reached the client")
        let payload = settings.resolvedPayload
        XCTAssertEqual(payload["playbackSpeed"], .double(1.5))
        XCTAssertEqual(payload["skipIntroSec"], .int(30))
        XCTAssertEqual(payload["skipOutroSec"], .int(15))
        XCTAssertEqual(payload["autopilot"], .string("addToQueue"))
        XCTAssertEqual(payload["futureKey"], .string("preserved"))
        XCTAssertEqual(settings.updatedAt, "2026-06-12T08:00:00Z")
    }
}
