import XCTest
import SwiftData
@testable import YourPods

/// Wire-format, timestamp-semantics and round-trip pin for
/// `POST /api/yourpods/migrate`.
///
/// ```go
/// var body struct {
///     Subscriptions  []string `json:"subscriptions"`
///     EpisodeActions []struct {
///         PodcastURL  string  `json:"podcastUrl"`
///         EpisodeURL  string  `json:"episodeUrl"`
///         EpisodeGUID *string `json:"episodeGuid"`
///         Action      string  `json:"action"`
///         PositionSec *int    `json:"positionSec"`
///         TotalSec    *int    `json:"totalSec"`
///         Timestamp   string  `json:"timestamp"`
///     } `json:"episodeActions"`
/// }
/// if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
///     writeJSON(w, http.StatusBadRequest, errResp("invalid body"))
///     return
/// }
/// ...
/// ts := time.Now()
/// if a.Timestamp != "" {
///     if t, err := time.Parse(time.RFC3339, a.Timestamp); err == nil { ts = t }
/// }
/// ...
/// writeJSON(w, http.StatusOK, map[string]any{
///     "message":             "migration complete",
///     "subscriptionsCount":  len(body.Subscriptions),
///     "episodeActionsCount": imported,
/// })
/// ```
///
/// Four defects, which had to land together:
///
/// 1. **The outer key was snake-cased away.** The client encoded
///    `ProMigrateRequest` with the shared `.convertToSnakeCase` encoder, so the
///    wire carried `episode_actions`. Go has no such field, so `EpisodeActions`
///    decoded as an empty slice — **zero** actions imported — while
///    `subscriptions`, a single lowercase word with no camel hump, survived the
///    strategy untouched and did import. Hence a 200 saying "migration
///    complete" for a migration that carried none of the listening history.
///
/// 2. **Every item field name was wrong**: `{podcast, episode, guid, action,
///    position, total, timestamp}` against the handler's `{podcastUrl,
///    episodeUrl, episodeGuid, action, positionSec, totalSec, timestamp}`. Only
///    `action` matched.
///
/// 3. **`timestamp` was a JSON number**, decoded into a Go `string`. This is why
///    fixing (1) alone would have been strictly WORSE than the silent partial:
///    `json.Decode` fails the *whole body* on a type mismatch, so the handler
///    answers 400 "invalid body" before the subscriptions loop — turning
///    "subscriptions import, history silently does not" into "nothing imports
///    at all". Verified against Go 1.26 with the handler's exact struct:
///    `json: cannot unmarshal number into Go struct field
///    .episodeActions.timestamp of type string`.
///
/// 4. **The response model could not decode.** `ProMigrateResponse` declared
///    non-optional `subscriptionsImported` / `episodeActionsImported` for keys
///    the handler sends as `subscriptionsCount` / `episodeActionsCount`, and
///    `.convertFromSnakeCase` leaves an underscore-free key unchanged — so a
///    perfectly successful 200 threw `keyNotFound`. That one DID fire in
///    production: defect (1) still produced a 200, so every migration ended in
///    a thrown decode error. Invisible to any request-only test, which is why
///    the round-trip is asserted here.
///
/// These tests drive the REAL client method (and the real `PodcastManager`
/// caller) through a stubbed `URLProtocol` and read the captured request body.
/// Re-encoding a model with a locally-built `JSONEncoder` can never see a
/// client-encoder bug — that anti-pattern is what let this ship.
@MainActor
final class ProMigrateWireFormatTests: XCTestCase {

    // MARK: - Mock URLProtocol (records URL/method/body before dispatching)

    private final class MockURLProtocol: URLProtocol {
        nonisolated(unsafe) static var requestURLs: [URL] = []
        nonisolated(unsafe) static var requestMethods: [String] = []
        nonisolated(unsafe) static var requestBodies: [Data] = []
        nonisolated(unsafe) static var responseStatusCode = 200
        /// Default is the handler's real 200 body shape, verbatim.
        nonisolated(unsafe) static var responseBody = Data(
            #"{"message":"migration complete","subscriptionsCount":1,"episodeActionsCount":1}"#.utf8
        )

        static func reset() {
            requestURLs = []
            requestMethods = []
            requestBodies = []
            responseStatusCode = 200
            responseBody = Data(
                #"{"message":"migration complete","subscriptionsCount":1,"episodeActionsCount":1}"#.utf8
            )
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            if let url = request.url { Self.requestURLs.append(url) }
            Self.requestMethods.append(request.httpMethod ?? "")
            // URLSession hands URLProtocol the body as a stream, not as
            // `httpBody`. Read both so the capture cannot silently come up empty.
            if let body = request.httpBody {
                Self.requestBodies.append(body)
            } else if let stream = request.httpBodyStream {
                stream.open()
                Self.requestBodies.append(Data(readingMigrateStream: stream))
                stream.close()
            }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: Self.responseStatusCode,
                httpVersion: nil,
                headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.responseBody)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private var session: URLSession!
    private var client: YourPodsProClient!
    private var container: ModelContainer!
    private var context: ModelContext!
    private let testProfileId = "test-profile-migrate"

    // MARK: - Fixtures

    // `nonisolated` so they can be default arguments of the nonisolated helpers
    // below; all are `Sendable` value types.
    nonisolated private static let path = "/api/yourpods/migrate"
    nonisolated private static let feedUrl = "https://feeds.test/show.xml"
    nonisolated private static let episodeUrl = "https://cdn.test/ep-1.mp3"
    nonisolated private static let episodeGuid = "guid-ep-1"
    /// 2025-06-15T15:06:40Z — a real historical instant, deliberately far from
    /// "now" so a server-side `time.Now()` fallback would be obvious.
    /// (Verified: `date -u -r 1750000000` / `datetime.fromtimestamp(1750000000, utc)`.
    /// The assertion pins the epoch itself, so this comment is documentation, not
    /// the check — which is exactly why it has to be right.)
    nonisolated private static let epoch = 1_750_000_000
    nonisolated private static let position = 42
    nonisolated private static let total = 1800

    nonisolated private static func action(
        podcast: String = feedUrl,
        episode: String = episodeUrl,
        guid: String? = episodeGuid,
        action: String = "play",
        timestamp: Int = epoch,
        position: Int? = position,
        total: Int? = total
    ) -> EpisodeAction {
        EpisodeAction(
            podcast: podcast,
            episode: episode,
            guid: guid,
            action: action,
            timestamp: timestamp,
            position: position,
            started: nil,
            total: total,
            device: "yourpods-ios"
        )
    }

    override func setUp() async throws {
        try await super.setUp()
        MockURLProtocol.reset()
        clearTestDefaults()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        session = URLSession(configuration: config)
        client = YourPodsProClient(
            baseUrl: "https://sync.yourpods.app",
            authProvider: StubAuthProvider(),
            session: session
        )

        let storeConfig = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: storeConfig)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
        clearTestDefaults()
        session = nil
        client = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        let keys = [
            "activeProfileId",
            "subscriptionUrls_\(testProfileId)",
        ]
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
    }

    // MARK: - Helpers

    /// The single captured request body, as raw bytes.
    ///
    /// Count-checked and hard-unwrapped on purpose: a request that was never
    /// sent must FAIL here, not silently skip every assertion after it. Never
    /// wrap the assertions below in `if let body { … }`.
    private func capturedBody(file: StaticString = #filePath, line: UInt = #line) throws -> Data {
        XCTAssertEqual(
            MockURLProtocol.requestBodies.count, 1,
            "expected exactly one request body to have been sent",
            file: file, line: line
        )
        return try XCTUnwrap(
            MockURLProtocol.requestBodies.first, "No request body captured",
            file: file, line: line
        )
    }

    private func capturedObject(
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> [String: Any] {
        let data = try capturedBody(file: file, line: line)
        return try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any],
            """
            body was not a JSON object: \
            \(String(data: data, encoding: .utf8) ?? "<non-UTF8>")
            """,
            file: file, line: line
        )
    }

    /// The single episode-action item, read out of whichever outer key the
    /// client actually used, so the item assertions report their own failure
    /// instead of collapsing into the outer-key failure.
    private func capturedItem(
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> [String: Any] {
        let object = try capturedObject(file: file, line: line)
        let list = (object["episodeActions"] ?? object["episode_actions"]) as? [[String: Any]]
        let items = try XCTUnwrap(
            list,
            "no episode-action array on the wire under either spelling. Body keys: \(object.keys.sorted())",
            file: file, line: line
        )
        XCTAssertEqual(items.count, 1, "expected exactly one migrated action", file: file, line: line)
        return try XCTUnwrap(items.first, "no episode-action item", file: file, line: line)
    }

    private func rawBody() throws -> String {
        let data = try capturedBody()
        return String(data: data, encoding: .utf8) ?? "<non-UTF8>"
    }

    /// Fires the endpoint for its request bytes alone.
    ///
    /// The `try?` is deliberate: the request is on the wire whether or not the
    /// *response* decodes, so the response-model defect (4) must not mask a
    /// request-encoding defect. `capturedBody()` still hard-fails if nothing was
    /// sent, and `test_migrate_decodesTheServersActualResponseBody` carries the
    /// no-throw assertion on its own.
    private func fireForRequestBytes(
        subscriptions: [String] = [feedUrl],
        actions: [EpisodeAction] = [action()]
    ) async {
        _ = try? await client.migrate(subscriptions: subscriptions, episodeActions: actions)
    }

    // MARK: - Request: the outer keys the handler decodes

    func test_migrate_emitsTheOuterKeysTheHandlerDecodes() async throws {
        await fireForRequestBytes()

        let object = try capturedObject()
        let keys = object.keys.sorted().joined(separator: ", ")

        XCTAssertEqual(
            object["subscriptions"] as? [String], [Self.feedUrl],
            """
            'subscriptions' must stay on the wire and unchanged — it is the one \
            field that has always worked ("subscriptions" has no camel hump, so \
            .convertToSnakeCase left it alone). Body keys: \(keys)
            """
        )
        let actions = object["episodeActions"] as? [[String: Any]]
        XCTAssertEqual(
            actions?.count, 1,
            """
            'episodeActions' must be on the wire. The handler decodes \
            json:"episodeActions"; under 'episode_actions' Go finds no field, \
            leaves the slice empty and imports ZERO listening history while still \
            answering 200 "migration complete". Body keys: \(keys)
            """
        )
    }

    /// The load-bearing absence check: an encoder that emits BOTH spellings
    /// passes every presence assertion above.
    func test_migrate_omitsTheSnakeCasedOuterKey() async throws {
        await fireForRequestBytes()

        let object = try capturedObject()
        let keys = object.keys.sorted().joined(separator: ", ")

        XCTAssertNil(
            object["episode_actions"],
            """
            'episode_actions' must NOT be on the wire — the handler has no \
            snake_case field for it, so the actions are silently dropped. \
            Body keys: \(keys)
            """
        )
        XCTAssertEqual(
            Set(object.keys), ["subscriptions", "episodeActions"],
            "the migrate body carries exactly the two fields the handler decodes. Body keys: \(keys)"
        )
    }

    // MARK: - Request: the item schema the handler decodes

    func test_migrate_emitsTheItemFieldsTheHandlerDecodes() async throws {
        await fireForRequestBytes()

        let item = try capturedItem()
        let keys = item.keys.sorted().joined(separator: ", ")

        XCTAssertEqual(
            item["podcastUrl"] as? String, Self.feedUrl,
            "'podcastUrl' is the handler's PodcastURL — a row written with an empty podcast URL is unattributable. Item keys: \(keys)"
        )
        XCTAssertEqual(
            item["episodeUrl"] as? String, Self.episodeUrl,
            "'episodeUrl' is the handler's EpisodeURL and the key UpsertPlaybackState restores position against. Item keys: \(keys)"
        )
        XCTAssertEqual(
            item["episodeGuid"] as? String, Self.episodeGuid,
            "'episodeGuid' is the handler's EpisodeGUID — the only stable identifier when a CDN rewrites episode URLs. Item keys: \(keys)"
        )
        XCTAssertEqual(
            item["action"] as? String, "play",
            "'action' was the ONLY field name that already matched, and the handler gates its position restore on == \"play\". Item keys: \(keys)"
        )
        XCTAssertEqual(
            item["positionSec"] as? Int, Self.position,
            """
            'positionSec' is the handler's PositionSec. It gates the restore \
            twice: `a.Action == "play" && a.PositionSec != nil`, and it is the \
            value UpsertPlaybackState writes. Absent, every migrated episode \
            resumes from zero. Item keys: \(keys)
            """
        )
        XCTAssertEqual(
            item["totalSec"] as? Int, Self.total,
            "'totalSec' is the handler's TotalSec — it is the only source of DurationSec on the restored playback state. Item keys: \(keys)"
        )
    }

    /// The item-level absence check. The pre-fix names are not merely different
    /// spellings — `position`/`total` are the shapes the shared snake_case
    /// encoder would emit as `position_sec`/`total_sec` if someone "fixed" the
    /// schema while reverting the encoder, so both families are pinned absent.
    func test_migrate_omitsTheLegacyAndSnakeCasedItemFields() async throws {
        await fireForRequestBytes()

        let item = try capturedItem()
        let keys = item.keys.sorted().joined(separator: ", ")

        let stale = [
            "podcast", "episode", "guid", "position", "total",
            "podcast_url", "episode_url", "episode_guid", "position_sec", "total_sec",
        ]
        for field in stale {
            XCTAssertNil(
                item[field],
                """
                '\(field)' must NOT be on the wire — the handler has no such field, \
                so Go zero-fills the one it does want and writes an episode action \
                with empty URLs and no position. Item keys: \(keys)
                """
            )
        }
        XCTAssertEqual(
            Set(item.keys),
            ["podcastUrl", "episodeUrl", "episodeGuid", "action", "positionSec", "totalSec", "timestamp"],
            """
            a migrated action carries exactly the seven fields the handler decodes. \
            (`startedSec` is deliberately absent: the handler's body struct has no \
            slot for it, so sending it would be ignored — adding one is a server \
            change.) Item keys: \(keys)
            """
        )
    }

    // MARK: - Request: the timestamp's JSON TYPE, not just its value

    /// **The mutation that matters most**, in two halves.
    ///
    /// A JSON *number* here fails `json.Decode` on the WHOLE body — the handler
    /// 400s before the subscriptions loop, so a number-typed timestamp does not
    /// merely lose the history, it loses the subscriptions too. And an
    /// empty-or-unparseable *string* decodes fine but trips the handler's
    /// `ts := time.Now()` fallback, re-dating a user's entire listening history
    /// to the moment of migration — every episode "listened to" the same second.
    /// Both mutations leave all seven key names perfect, so only asserting the
    /// timestamp's type AND its parsed instant catches them.
    func test_migrate_sendsTimestampAsAParsableRfc3339String_notANumber() async throws {
        await fireForRequestBytes()

        let item = try capturedItem()
        let wire = try rawBody()
        let raw = try XCTUnwrap(item["timestamp"], "no 'timestamp' on the item. Item keys: \(item.keys.sorted())")

        XCTAssertFalse(
            raw is NSNumber,
            """
            'timestamp' must not be a JSON number. Go decodes it into a `string`, \
            and a type mismatch fails the ENTIRE request body: 400 "invalid body", \
            aborting before a single subscription is upserted. Wire: \(wire)
            """
        )
        let string = try XCTUnwrap(
            raw as? String,
            "'timestamp' must be a JSON string. Wire: \(wire)"
        )
        XCTAssertFalse(
            string.isEmpty,
            """
            an empty 'timestamp' decodes but takes the handler's `ts := time.Now()` \
            branch, stamping every migrated action with the migration moment.
            """
        )

        // Accept either sub-second spelling Go's `time.Parse(time.RFC3339, …)`
        // accepts, and pin the INSTANT rather than the exact text — a later
        // switch to the fractional encoder must not read as a regression.
        // `EpisodeAction.isoNoTZ` is deliberately NOT in this chain: it accepts
        // timezone-less strings, which Go's RFC3339 layout rejects outright
        // (verified: `cannot parse "" as "Z07:00"`), so accepting them here
        // would green-light a string the server silently replaces with now().
        let parsed = EpisodeAction.isoWithTZFractional.date(from: string)
            ?? EpisodeAction.isoWithTZ.date(from: string)
        let date = try XCTUnwrap(
            parsed,
            """
            'timestamp' must be RFC 3339 WITH a timezone designator — that is the \
            only shape `time.Parse(time.RFC3339, …)` accepts. Anything else falls \
            back to time.Now(). Got: \(string)
            """
        )
        XCTAssertEqual(
            Int(date.timeIntervalSince1970), Self.epoch,
            """
            the timestamp must carry the action's real instant. \(string) parses to \
            \(date), but the action happened at epoch \(Self.epoch). A migration that \
            re-dates history destroys the ordering the server sorts and reconciles on.
            """
        )
    }

    /// EDGE: an action with no guid / position / total still has to produce a
    /// decodable body — the handler's `*string` / `*int` fields are pointers and
    /// tolerate absence, but `timestamp` is a plain `string` and never may be a
    /// number, whatever else is missing.
    func test_migrate_encodesAnActionWithNoGuidOrPositionOrTotal() async throws {
        await fireForRequestBytes(
            actions: [Self.action(guid: nil, action: "download", position: nil, total: nil)]
        )

        let item = try capturedItem()
        let keys = item.keys.sorted().joined(separator: ", ")
        let wire = try rawBody()

        XCTAssertEqual(item["podcastUrl"] as? String, Self.feedUrl, "item keys: \(keys)")
        XCTAssertEqual(item["action"] as? String, "download", "item keys: \(keys)")
        XCTAssertTrue(
            item["timestamp"] is String,
            "'timestamp' stays a string even for an action with no position. Wire: \(wire)"
        )
        XCTAssertNil(item["positionSec"] as? Int, "a nil position must not become 0 — the handler skips the restore only when PositionSec is nil. Item keys: \(keys)")
    }

    func test_migrate_postsToTheMigrateEndpoint() async throws {
        await fireForRequestBytes()

        XCTAssertEqual(MockURLProtocol.requestURLs.count, 1, "expected exactly one request")
        let url = try XCTUnwrap(MockURLProtocol.requestURLs.first, "No request URL captured")
        XCTAssertEqual(url.path, Self.path, "wrong endpoint")
        XCTAssertEqual(MockURLProtocol.requestMethods.first, "POST", "the migrate endpoint is POST")
    }

    // MARK: - Response: the body the handler actually returns

    /// Defect (4), invisible to a request-only test. The handler's 200 body is
    /// `{"message","subscriptionsCount","episodeActionsCount"}` and has never
    /// carried `subscriptionsImported` / `episodeActionsImported`. With those
    /// non-optional on the response model, every 200 threw `keyNotFound` — the
    /// user saw "Migration failed: …" for work the server had completed, and on
    /// the vault-promotion path the throw skipped the subscription pull and the
    /// episode-action sync that follow it.
    func test_migrate_decodesTheServersActualResponseBody() async throws {
        let cases: [(body: String, subs: Int, actions: Int, why: String)] = [
            (
                #"{"message":"migration complete","subscriptionsCount":1,"episodeActionsCount":1}"#,
                1, 1,
                "the handler's literal 200 body for a one-and-one migration"
            ),
            (
                #"{"message":"migration complete","subscriptionsCount":12,"episodeActionsCount":0}"#,
                12, 0,
                "a zero-action import — a real outcome (every InsertEpisodeAction can fail) that must decode, not throw"
            ),
        ]

        for testCase in cases {
            MockURLProtocol.reset()
            MockURLProtocol.responseBody = Data(testCase.body.utf8)

            let response = try await client.migrate(
                subscriptions: [Self.feedUrl], episodeActions: [Self.action()]
            )

            XCTAssertEqual(
                response.subscriptionsImported, testCase.subs,
                "\(testCase.body) must decode — \(testCase.why). Any non-optional field the handler does not send makes a perfect 200 throw keyNotFound."
            )
            XCTAssertEqual(response.episodeActionsImported, testCase.actions, testCase.why)
            XCTAssertEqual(response.message, "migration complete", testCase.why)
        }
    }

    func test_migrate_throws_whenTheServerRejectsTheBody() async {
        MockURLProtocol.responseStatusCode = 400
        MockURLProtocol.responseBody = Data(#"{"error":"invalid body"}"#.utf8)

        do {
            _ = try await client.migrate(subscriptions: [Self.feedUrl], episodeActions: [Self.action()])
            XCTFail("a 400 must not be reported as success")
        } catch {
            XCTAssertEqual(MockURLProtocol.requestBodies.count, 1, "the request must actually have been sent")
        }
    }

    // MARK: - Scope pin: the shared snake_case encoder still serves subscriptions

    /// `migrate` moves to the camelCase encoder; `/subscriptions/*` must not.
    /// A sweep that repointed the shared `encoder` — or every call site — at
    /// camelCase would pass every assertion above while breaking subscribe.
    /// This is a positive assertion on a different endpoint, so it can genuinely
    /// fail.
    func test_addSubscription_stillSendsSnakeCase() async throws {
        try await client.addSubscription(podcastUrl: Self.feedUrl)

        let object = try capturedObject()
        let keys = object.keys.sorted().joined(separator: ", ")

        XCTAssertEqual(
            object["podcast_url"] as? String, Self.feedUrl,
            "/subscriptions/add decodes snake_case and must keep using the shared encoder. Body keys: \(keys)"
        )
    }

    // MARK: - Caller: PodcastManager.migrateLocalDataToPro

    /// A `PodcastManager` holding one subscription and one recorded episode
    /// action — the state the "Migrate Local Data?" alert acts on.
    private func makeManagerWithLocalData() -> PodcastManager {
        let podcast = Podcast(url: Self.feedUrl, title: "Show")
        context.insert(podcast)
        try! context.save()

        let manager = PodcastManager(modelContext: context)
        manager.associateWithCurrentProfile(url: Self.feedUrl)
        manager.loadSubscriptions()
        manager.setSyncClient(client, deviceId: "yourpodssync")
        manager.episodeActionSync.sendActionLocally(Self.action())

        XCTAssertEqual(
            manager.subscriptions.map(\.url), [Self.feedUrl],
            "precondition: the subscription must be loaded, or migrate() is handed an empty list"
        )
        XCTAssertEqual(
            manager.allEpisodeActions().count, 1,
            "precondition: the device must hold one episode action, or there is nothing to migrate"
        )
        return manager
    }

    /// End-to-end through the production path the profile-connect sheet uses.
    /// The client-level tests above cannot see the `EpisodeAction` →
    /// `ProMigrateAction` field mapping being wired to the wrong source
    /// properties (podcast↔episode transposed, say); this one can, because it
    /// starts from a real device-recorded action.
    func test_migrateLocalDataToPro_putsTheDevicesRealActionOnTheWire_andReturnsTheServersCounts() async throws {
        let manager = makeManagerWithLocalData()

        let result = try await manager.migrateLocalDataToPro()

        let item = try capturedItem()
        let keys = item.keys.sorted().joined(separator: ", ")
        let wire = try rawBody()

        XCTAssertEqual(
            item["podcastUrl"] as? String, Self.feedUrl,
            "the device's feed URL must arrive as podcastUrl, not transposed with the episode URL. Item keys: \(keys)"
        )
        XCTAssertEqual(
            item["episodeUrl"] as? String, Self.episodeUrl,
            "the device's episode URL must arrive as episodeUrl. Item keys: \(keys)"
        )
        XCTAssertEqual(
            item["positionSec"] as? Int, Self.position,
            "the device's saved position must arrive as positionSec, or the migrated episode resumes from zero. Item keys: \(keys)"
        )
        XCTAssertTrue(
            item["timestamp"] is String,
            "the device's action timestamp must reach the server as a string. Wire: \(wire)"
        )

        // Defect (4) at the caller: this tuple was unreachable, because the
        // decode threw first and the sheet showed "Migration failed: …".
        XCTAssertEqual(
            result.subscriptions, 1,
            "migrateLocalDataToPro must return the server's subscriptionsCount — the sheet prints it verbatim"
        )
        XCTAssertEqual(
            result.actions, 1,
            "migrateLocalDataToPro must return the server's episodeActionsCount — a 0 here is what tells the user their history did not arrive"
        )
    }
}

// MARK: - Data helper for reading InputStream

private extension Data {
    init(readingMigrateStream stream: InputStream) {
        self.init()
        let bufferSize = 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let bytesRead = stream.read(buffer, maxLength: bufferSize)
            if bytesRead > 0 {
                self.append(buffer, count: bytesRead)
            } else {
                break
            }
        }
    }
}
