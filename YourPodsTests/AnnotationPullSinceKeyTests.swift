/// Wire-format tests for `GET /annotations?since=`.
///
/// The server dispatches on the PRESENCE of the `since` query key, not on
/// whether its value is non-empty:
/// - key absent            → the cursorless 50-item paginated branch (no
///                            cursor, no tombstones — the device sticks on
///                            page 1 forever).
/// - key present, even ""  → the sanctioned full-pull branch. The server
///                            parses an empty cursor as the zero time plus a
///                            cursor, and its own tests call the endpoint
///                            with `""` expecting exactly this.
///
/// `pullAnnotations(since:)` used to append `?since=` only when the cursor
/// was non-nil, so a first pull (or any pull after `lastAnnotationSyncedAt`
/// was reset) omitted the key entirely and fell into the paginated branch
/// with no way back short of authoring a note on-device.
///
/// These drive the real `YourPodsProClient` through a stubbed session — the
/// same `MockURLProtocol` pattern as `PlaybackDeltaCursorTests` — because the
/// bug is in the literal bytes of the request path, not in anything a
/// protocol mock could observe.
import SwiftData
import XCTest
@testable import YourPods

final class AnnotationPullSinceKeyTests: XCTestCase {

    // MARK: - Mock URLProtocol

    private final class MockURLProtocol: URLProtocol {
        nonisolated(unsafe) static var requestedURLs: [URL] = []
        nonisolated(unsafe) static var body = Data("""
        {"annotations": [], "syncedAt": null}
        """.utf8)

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            if let url = request.url { Self.requestedURLs.append(url) }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200,
                httpVersion: nil, headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.body)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private var client: YourPodsProClient!

    override func setUp() {
        super.setUp()
        MockURLProtocol.requestedURLs = []
        MockURLProtocol.body = Data("""
        {"annotations": [], "syncedAt": null}
        """.utf8)

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockURLProtocol.self]
        client = YourPodsProClient(
            baseUrl: "https://api.yourpods.app",
            authProvider: StubAuthProvider(),
            session: URLSession(configuration: sessionConfig)
        )
    }

    override func tearDown() {
        MockURLProtocol.requestedURLs = []
        client = nil
        super.tearDown()
    }

    private func sinceValue(_ url: URL) -> String?? {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return nil
        }
        guard let item = items.first(where: { $0.name == "since" }) else { return nil }
        return .some(item.value)
    }

    // MARK: - THE REGRESSION

    /// A first pull (no stored cursor) must still send the `since` KEY —
    /// empty — because the server dispatches on presence, not value.
    func test_pullAnnotations_sendsSinceKey_evenWithNoCursor() async throws {
        _ = try await client.pullAnnotations(since: nil)

        XCTAssertEqual(MockURLProtocol.requestedURLs.count, 1)
        let url = try XCTUnwrap(MockURLProtocol.requestedURLs.first)

        guard let outer = sinceValue(url) else {
            XCTFail("the since key must always be present in the request path — the server keys its branch on presence, not on the value; its absence drops the device onto the cursorless 50-item paginated branch with no cursor and no tombstones")
            return
        }
        XCTAssertEqual(outer, "", "with no stored cursor, since must be present but EMPTY — the server's own sanctioned full-pull form (its own tests send an empty since)")
    }

    // MARK: - Non-regression

    func test_pullAnnotations_sendsEncodedCursorValue_whenPresent() async throws {
        _ = try await client.pullAnnotations(since: "2026-07-24T12:00:00.674Z")

        let url = try XCTUnwrap(MockURLProtocol.requestedURLs.first)
        XCTAssertEqual(sinceValue(url) ?? nil, "2026-07-24T12:00:00.674Z",
                       "a stored cursor must round-trip verbatim through the query string")
    }

    // MARK: - Notes paging: hasMore + a verbatim cursor

    /// The real client's decoder: `hasMore` is absent on older servers and
    /// reads as "no more"; `syncedAt` stays the server's own string, fractional seconds
    /// and all — a floored cursor on an inclusive `>=` re-serves the same page forever.
    func test_pullAnnotations_decodesHasMore_andKeepsTheCursorVerbatim() async throws {
        let cursor = "2026-09-25T10:00:00.123456789Z"
        let rows: [(body: String, hasMore: Bool?)] = [
            (#"{"annotations": [], "syncedAt": "\#(cursor)", "hasMore": true}"#, true),
            (#"{"annotations": [], "syncedAt": "\#(cursor)", "hasMore": false}"#, false),
            (#"{"annotations": [], "syncedAt": "\#(cursor)"}"#, nil),
        ]
        for row in rows {
            MockURLProtocol.body = Data(row.body.utf8)
            let response = try await client.pullAnnotations(since: nil)
            XCTAssertEqual(response.hasMore, row.hasMore, row.body)
            XCTAssertEqual(response.syncedAt, cursor, "\(row.body): the cursor must be the server's string, verbatim")
        }
    }

    // MARK: - A cleared clip is absent on the wire

    /// The server's fixture (`annotations-delta-response.json`): a note whose clip was
    /// cleared elsewhere comes back with `transcriptStartSec` / `transcriptEndSec` absent (omitempty). The real client
    /// decodes that as no clip, and `applyDelta` lands it on a clean local note that held one. A contract pin: the
    /// decode and the apply already treat absent as nil, and this keeps them from reading it as "no change".
    @MainActor
    func test_aClipTheServerNoLongerHolds_landsAsNoClip() async throws {
        MockURLProtocol.body = try ServerFixtures.data("annotations-delta-response")
        let response = try await client.pullAnnotations(since: nil)

        let first = try XCTUnwrap(response.annotations.first?.annotation, "the fixture's first item is a live note")
        XCTAssertNil(first.transcriptStartSec)
        XCTAssertNil(first.transcriptEndSec)

        let container = try ModelContainer(for: Annotation.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let service = AnnotationService(modelContext: container.mainContext)
        let local = Annotation(
            annotationId: "11111111-1111-1111-1111-111111111111",
            episodeUrl: "https://cdn.example.com/ep1.mp3", podcastUrl: "https://feeds.example.com/rss",
            timestampSec: 100, noteText: "Old text",
            transcriptText: "The quoted line", transcriptStartSec: 100, transcriptEndSec: 130,
            isDirty: false
        )
        container.mainContext.insert(local)

        service.applyDelta(response.annotations)

        let landed = try XCTUnwrap(try container.mainContext.fetch(FetchDescriptor<Annotation>(
            predicate: #Predicate { $0.annotationId == "11111111-1111-1111-1111-111111111111" })).first)
        XCTAssertNil(landed.transcriptStartSec, "the server no longer holds the clip")
        XCTAssertNil(landed.transcriptEndSec)
        XCTAssertEqual(landed.timestampSec, 125.5)
        XCTAssertEqual(landed.noteText, "Great point about retention.")
        XCTAssertFalse(landed.isDirty)
    }

    /// Both delta endpoints nest the body under `annotation` and omit it for a tombstone (the server's fixture, item 2). The flat
    /// fallback used to run on the tombstone itself and invent an empty note.
    func test_aTombstone_decodesWithNoBody() async throws {
        MockURLProtocol.body = try ServerFixtures.data("annotations-delta-response")
        let response = try await client.pullAnnotations(since: nil)
        XCTAssertEqual(response.annotations.count, 2, "precondition: the fixture's two items")
        XCTAssertNotNil(response.annotations[0].annotation, "the live note keeps its nested body")
        XCTAssertTrue(response.annotations[1].deleted)
        XCTAssertNil(response.annotations[1].annotation, "a tombstone has no body")
    }

    /// The flat fallback still reads a live item that carries its body fields at the top level.
    func test_aFlatLiveItem_stillDecodesABody() throws {
        let json = Data(#"{"id":"x","deleted":false,"noteText":"n","timestampSec":3}"#.utf8)
        let item = try JSONDecoder().decode(AnnotationDeltaItem.self, from: json)
        XCTAssertEqual(item.annotation?.noteText, "n")
        XCTAssertEqual(item.annotation?.timestampSec, 3)
    }
}
