import XCTest
@testable import YourPods

/// The translation routes against the SERVER'S fixtures, vendored byte for byte
/// from the server into `Fixtures/` (each with a `.provenance.json`).
///
/// A fixture is the server's own account of a body, never a capture of what this app emits: the request is
/// the REAL `YourPodsProClient.pushTranslations` encoding the fixture's `canonical` records, compared back against `canonical`; each response is the fixture's exact bytes, served
/// to the REAL `pullTranslations` / `episodeTranslations` over a stub `URLProtocol` and decoded by the production
/// decoders. `TranslationsClientWireTests` pins the routes, queries and failures; this class pins the bodies.
///
/// The push REPLY (`{synced, stale?, dropped?, errors?, syncedAt}`) is the server's own fixture too, `translations-sync-response`,
/// decoded by `test_pushReply_theServersFixture_decodesSyncedStaleDroppedErrorsAndSyncedAt`. The push-body test serves a
/// minimal reply, because it is about the body; the routes and the reply's other shapes stay pinned by `TranslationsClientWireTests`.
@MainActor
final class TranslationsFixtureWireTests: XCTestCase {

    // MARK: - Mock URLProtocol
    //
    // File-private copy of `TranslationsClientWireTests.MockURLProtocol` (its statics must not be shared across
    // classes). URLSession hands a URLProtocol the body as `httpBodyStream`, never as `httpBody`.

    private final class MockURLProtocol: URLProtocol {
        struct Recorded {
            let method: String
            let url: URL
            let body: Data?
        }

        struct Reply {
            var status = 200
            var headers: [String: String] = [:]
            var body = Data()
        }

        // Concurrency-safety: a test sets these before its call and reads them after it returns; the
        // URLProtocol loader thread touches them only in between, while the test is awaiting.
        nonisolated(unsafe) static var reply = Reply()
        // Concurrency-safety: as `reply`.
        nonisolated(unsafe) static var recorded: [Recorded] = []

        static func reset() {
            reply = Reply()
            recorded = []
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let body = request.httpBody ?? request.httpBodyStream.map(Self.drain)
            Self.recorded.append(Recorded(method: request.httpMethod ?? "", url: url, body: body))
            let reply = Self.reply
            guard let response = HTTPURLResponse(url: url, statusCode: reply.status,
                                                 httpVersion: nil, headerFields: reply.headers) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.body)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}

        private static func drain(_ stream: InputStream) -> Data {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                guard n > 0 else { break }
                data.append(buffer, count: n)
            }
            return data
        }
    }

    private let feed = "https://feeds.example.com/show.xml"
    private var client: YourPodsProClient!
    private var directory: URL!

    override func setUp() async throws {
        try await super.setUp()
        MockURLProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        client = YourPodsProClient(
            baseUrl: "https://api.yourpods.app",
            authProvider: StubAuthProvider(),
            session: URLSession(configuration: config)
        )
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranslationsFixtureWireTests-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        MockURLProtocol.reset()
        client = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func respond(_ status: Int = 200, headers: [String: String] = [:], body: Data = Data()) {
        MockURLProtocol.reply = .init(status: status, headers: headers, body: body)
    }

    private func sentObject(_ recorded: MockURLProtocol.Recorded,
                            file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        let body = try XCTUnwrap(recorded.body, "the request carried no body", file: file, line: line)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any],
                             "the request body was not a JSON object", file: file, line: line)
    }

    // MARK: - POST /translations/sync (translations-sync-request.json)

    func test_pushBody_isTheFixturesCanonical_throughTheRealClient() async throws {
        let fixture = try ServerFixtures.object("translations-sync-request")
        let canonical = try XCTUnwrap(fixture["canonical"] as? [String: Any])
        // The fixture's records, as this app holds them: if `TranslationRecord` did not know one of its keys, the
        // body below would be missing it and the comparison would fail on `items` (`jsonValuesEqual` compares each item's key
        // set, so it does fail; its message prints both sides rather than naming the key).
        struct Body: Decodable { let items: [TranslationRecord] }
        let items = try JSONDecoder().decode(Body.self, from: JSONSerialization.data(withJSONObject: canonical)).items
        XCTAssertEqual(items.map(\.kind), [.translation, .transcript], "the fixture's two records")

        respond(body: Data(#"{"synced":2,"syncedAt":"2026-10-16T18:05:40Z"}"#.utf8))   // a minimal reply: this test is about the body; the server's reply fixture is decoded by test_pushReply_theServersFixture_…
        let reply = try await client.pushTranslations(items)                            // the real method
        XCTAssertEqual(reply.synced, 2)

        let sent = try XCTUnwrap(MockURLProtocol.recorded.first)
        let body = try sentObject(sent)
        ServerFixtures.assertMatchesCanonical(body, canonical, instantKeys: [], allowedExtraKeys: [], allowedMissingKeys: [])
        // The fixture also holds the spelling the server merely tolerates. The client must never send it.
        let legacySnake = try XCTUnwrap(fixture["legacySnake"] as? [String: Any])
        XCTAssertFalse(ServerFixtures.jsonValuesEqual(body, legacySnake), "the body is the camelCase canonical, not the legacySnake twin")
        // A body that matched on the wrong route would pass the comparison above.
        XCTAssertNil(ServerFixtures.endpointMismatch(fixture: "translations-sync-request", method: sent.method,
                                                     path: sent.url.path, query: sent.url.query))
    }

    // MARK: - POST /translations/sync reply (translations-sync-response.json)

    /// The push reply, from the server's own fixture (driven through the server's handler by its own contract test),
    /// decoded by the real method. `syncedAt` is kept verbatim: it is not a cursor.
    func test_pushReply_theServersFixture_decodesSyncedStaleDroppedErrorsAndSyncedAt() async throws {
        let fixture = try ServerFixtures.object("translations-sync-request")
        struct Body: Decodable { let items: [TranslationRecord] }
        let items = try JSONDecoder().decode(Body.self, from: JSONSerialization.data(withJSONObject: try XCTUnwrap(fixture["canonical"]))).items
        respond(body: try ServerFixtures.data("translations-sync-response"))

        let reply = try await client.pushTranslations(items)

        XCTAssertEqual(reply, TranslationsPushResponse(synced: 2, stale: 1, dropped: 1,
                                                       errors: [.init(index: 3, code: "bad_identity")],
                                                       syncedAt: "2026-10-26T17:41:08.224511Z"))
    }

    // MARK: - GET /translations (translations-delta-response.json)

    func test_deltaResponse_decodes_aRecordAnEnclosureOnlyTranscriptAndAStampedTombstone_withNoCues() async throws {
        respond(body: try ServerFixtures.data("translations-delta-response"))
        let page = try await client.pullTranslations(since: nil)
        XCTAssertEqual(page.skipped, 0); XCTAssertEqual(page.items.count, 3)

        let translation = try XCTUnwrap(page.items.first { $0.kind == .translation && $0.deleted != true })
        XCTAssertEqual(translation.guid, "ep-412")
        XCTAssertEqual(translation.text?.title, "Stop met het uitbesteden van risico")
        XCTAssertEqual(translation.serverUpdatedAt, "2026-10-16T18:02:12.104831Z", "the server's cursor for the row, verbatim")

        let tombstone = try XCTUnwrap(page.items.first { $0.deleted == true })
        XCTAssertEqual(tombstone.guid, "ep-399")
        XCTAssertNotNil(tombstone.updatedAt, "a delta tombstone carries updatedAt")

        let transcript = try XCTUnwrap(page.items.first { $0.kind == .transcript })
        XCTAssertTrue(transcript.deleted != true && transcript.guid == nil && transcript.enclosureUrl != nil,
                      "an enclosure-only live transcript")
        XCTAssertEqual(transcript.cueCount, 644); XCTAssertEqual(transcript.durationSec, 2980)
        XCTAssertTrue(page.items.allSatisfy { $0.cues == nil }, "the delta never carries cues")

        XCTAssertEqual(page.syncedAt, "2026-10-16T18:09:03.517204Z"); XCTAssertEqual(page.hasMore, false)
        let sent = try XCTUnwrap(MockURLProtocol.recorded.first)
        XCTAssertEqual(sent.method, "GET")
        XCTAssertEqual(sent.url.absoluteString, "https://api.yourpods.app/api/yourpods/translations?since=")
    }

    // MARK: - GET /translations/episode (translations-episode-response.json)

    func test_episodeResponse_decodes_aFullTranslation_andATranscriptWithItsCues() async throws {
        respond(body: try ServerFixtures.data("translations-episode-response"))
        let list = try await client.episodeTranslations(feedUrl: feed, guid: "ep-412", enclosureUrl: nil)
        XCTAssertEqual(list.skipped, 0); XCTAssertEqual(list.items.count, 2)

        let translation = try XCTUnwrap(list.items.first { $0.kind == .translation })
        XCTAssertNotNil(translation.text?.title); XCTAssertNotNil(translation.text?.descriptionHtml)
        XCTAssertEqual(translation.text?.chapters?.map(\.startSec), [0, 754])
        XCTAssertEqual(translation.text?.ultra?.moments?.first?.id, "ultra-moment:0f4c1c2e-7f6b-4c2a-9c3e-2b7d1f0a9e11", "verbatim")
        XCTAssertEqual(translation.text?.ultra?.topics?.first?.id, "ultra-topic:6d2f1b4e-0c3a-4f7e-9a1b-5e8c2d7f3a10")

        let transcript = try XCTUnwrap(list.items.first { $0.kind == .transcript })
        XCTAssertEqual(transcript.cueCount, 3)
        XCTAssertEqual(transcript.cues?.count, transcript.cueCount); XCTAssertFalse(transcript.cues?.isEmpty ?? true)
        XCTAssertEqual(transcript.cues?.last, TranslationCue(start: 7.3, duration: 2.8, text: "Let's get into it."))
        XCTAssertEqual(transcript.origin, "device")
    }

    // MARK: - The delta, applied

    func test_Scenario_theDeltaFixture_appliedToTheLibrary() async throws {
        respond(body: try ServerFixtures.data("translations-delta-response"))
        let page = try await client.pullTranslations(since: nil)                        // the real method, the fixture's bytes
        let library = TranslationLibrary(store: TranslationRecordStore(directory: directory), activeBinding: { "p" })

        // A live ep-399 row, saved before the apply with an older updatedAt than the stamped tombstone's (18:09:03.4Z).
        let audio399 = "https://cdn.example.com/399.mp3"
        await library.save(TranslationRecord(feedUrl: feed, guid: "ep-399", enclosureUrl: audio399, kind: .translation, lang: "nl",
                                             updatedAt: "2026-10-16T18:00:00.000Z", text: TranslationText(title: "Oud")))
        let ref399 = try XCTUnwrap(TranslationEpisodeRef(feedUrl: feed, guid: "ep-399", audioUrl: audio399))
        let liveBefore = await library.record(for: ref399, kind: .translation, lang: "nl")
        XCTAssertEqual(liveBefore?.record.text?.title, "Oud", "precondition: the live row is there before the apply")

        await library.applyPulled(page.items, binding: "p")

        // The guid translation is found by the ref its own fields make.
        let translation = try XCTUnwrap(page.items.first { $0.kind == .translation && $0.deleted != true })
        let ref412 = try XCTUnwrap(TranslationEpisodeRef(feedUrl: translation.feedUrl, guid: "ep-412", audioUrl: translation.enclosureUrl))
        let foundTranslation = await library.record(for: ref412, kind: .translation, lang: "nl")
        let storedTranslation = try XCTUnwrap(foundTranslation)
        XCTAssertEqual(storedTranslation.record.text?.title, "Stop met het uitbesteden van risico")
        XCTAssertEqual(storedTranslation.binding, "p"); XCTAssertFalse(storedTranslation.dirty, "a pulled row is clean")

        // The enclosure-only transcript is found by a ref with no guid, and keeps its count without cues.
        let transcript = try XCTUnwrap(page.items.first { $0.kind == .transcript })
        let ref411 = try XCTUnwrap(TranslationEpisodeRef(feedUrl: transcript.feedUrl, guid: nil, audioUrl: transcript.enclosureUrl))
        let foundTranscript = await library.record(for: ref411, kind: .transcript, lang: "en")
        let storedTranscript = try XCTUnwrap(foundTranscript)
        XCTAssertEqual(storedTranscript.record.cueCount, 644); XCTAssertNil(storedTranscript.record.cues)

        // The stamped tombstone beat the older live row (a strictly newer stamp wins), and nothing of it stays on disk.
        let liveAfter = await library.record(for: ref399, kind: .translation, lang: "nl")
        XCTAssertNil(liveAfter, "the tombstone removed the older ep-399 row")
        let onDisk = await TranslationRecordStore(directory: directory).all()
        XCTAssertEqual(onDisk.count, 2, "the translation and the transcript; the deleted row's file is gone")
        XCTAssertFalse(onDisk.contains { $0.record.guid == "ep-399" })
    }
}
