import XCTest
@testable import YourPods

/// Byte-shape pins for the three Pro endpoints that used to build a bare
/// `JSONEncoder()` inline and now share `YourPodsProClient.camelCaseEncoder()`:
/// `POST /queue/add`, `POST /playback/uncomplete`, `POST /annotations/sync`.
///
/// Their **keys** were never wrong — a plain `JSONEncoder` emits Swift property
/// names verbatim, which is what all three handlers decode. What a bare encoder
/// lacks is a `dateEncodingStrategy`, so any `Date` it is ever handed ships as a
/// JSON **number**. That is the exact shape of a defect that shipped: the
/// server's `parseTime` takes strings only, dropped the value to `nil`, and a
/// rich-client write became indistinguishable from a gPodder-origin one — which
/// made it eligible for the position>=duration auto-complete that false-completed
/// paused episodes.
///
/// Consolidating is therefore a refactor with a latent-defect motive, not a bug
/// fix, and these tests are a **safety pin**: they were written to pass before
/// and after the change, and their job is to fail if the consolidation moved a
/// byte. Two of the three carry a real `Date` today, so the strategy is
/// exercised, not merely configured.
///
/// Every case drives the REAL client method through a stubbed `URLProtocol` and
/// reads the captured request body.
@MainActor
final class ProCamelCaseEncoderTests: XCTestCase {

    // MARK: - Mock URLProtocol

    private final class MockURLProtocol: URLProtocol {
        nonisolated(unsafe) static var requestBodies: [Data] = []
        nonisolated(unsafe) static var responseBody = Data("{}".utf8)

        static func reset() {
            requestBodies = []
            responseBody = Data("{}".utf8)
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            if let body = request.httpBody {
                Self.requestBodies.append(body)
            } else if let stream = request.httpBodyStream {
                stream.open()
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buffer, maxLength: buffer.count)
                    if read > 0 { data.append(buffer, count: read) } else { break }
                }
                stream.close()
                Self.requestBodies.append(data)
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.responseBody)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private var session: URLSession!
    private var client: YourPodsProClient!

    /// 2026-07-24T11:00:00.500Z — a whole-millisecond instant, so the expected
    /// fractional-RFC3339 rendering is exact rather than float-rounded.
    private static let eventTime = Date(timeIntervalSince1970: 1_784_890_800.5)
    private static let expectedEventTime = "2026-07-24T11:00:00.500Z"

    override func setUp() async throws {
        try await super.setUp()
        MockURLProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        session = URLSession(configuration: config)
        client = YourPodsProClient(
            baseUrl: "https://api.yourpods.app",
            authProvider: StubAuthProvider(),
            session: session
        )
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
        session = nil
        client = nil
        try await super.tearDown()
    }

    /// Hard-unwrapped and count-checked: a request that was never sent must fail
    /// here rather than skip every assertion after it.
    private func capturedObject(
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> [String: Any] {
        XCTAssertEqual(
            MockURLProtocol.requestBodies.count, 1,
            "expected exactly one request body", file: file, line: line
        )
        let data = try XCTUnwrap(MockURLProtocol.requestBodies.first, "no body captured", file: file, line: line)
        return try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any],
            "body was not a JSON object: \(String(data: data, encoding: .utf8) ?? "<non-UTF8>")",
            file: file, line: line
        )
    }

    // MARK: - The encoder itself

    /// The one property that distinguishes `camelCaseEncoder()` from a bare
    /// `JSONEncoder()`. Setting a `keyEncodingStrategy` here would be the
    /// original bug in reverse, so both halves are asserted.
    func test_camelCaseEncoder_emitsPropertyNamesVerbatim_andDatesAsFractionalRfc3339Strings() throws {
        struct Probe: Encodable {
            let episodeUrl: String
            let clientUpdatedAt: Date
        }
        let data = try YourPodsProClient.camelCaseEncoder()
            .encode(Probe(episodeUrl: "https://e.test/ep.mp3", clientUpdatedAt: Self.eventTime))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(
            Set(object.keys), ["episodeUrl", "clientUpdatedAt"],
            "no keyEncodingStrategy: multi-word property names must survive unchanged"
        )
        XCTAssertEqual(
            object["clientUpdatedAt"] as? String, Self.expectedEventTime,
            """
            A Date must be a fractional-RFC3339 STRING. Foundation's default \
            .deferredToDate emits a number, which the server's string-only \
            parseTime drops to nil — a defect that has shipped before.
            """
        )
        XCTAssertNil(
            object["clientUpdatedAt"] as? NSNumber,
            "a numeric clientUpdatedAt is the defect itself, not a variant of it"
        )
    }

    // MARK: - POST /queue/add

    func test_addToQueue_emitsTheKeysTheHandlerDecodes() async throws {
        let item = QueueSyncItem(
            podcastUrl: "https://f.test/feed.xml",
            episodeUrl: "https://e.test/ep.mp3",
            episodeGuid: "guid-1",
            sortOrder: 0,
            positionSec: nil,
            title: "Episode One",
            podcastTitle: "The Feed",
            artworkUrl: "https://f.test/art.jpg",
            durationSec: nil
        )
        try await client.addToQueue(item: item, addToTop: true)

        let object = try capturedObject()
        XCTAssertEqual(
            Set(object.keys),
            ["podcastUrl", "episodeUrl", "episodeGuid", "title", "podcastTitle", "artUrl", "addToTop"],
            """
            Exactly the seven fields AddToQueue decodes. Note \
            'artUrl' — the local property is artworkUrl, and the handler has no \
            artworkUrl field, so the mapping at the call site is load-bearing.
            """
        )
        XCTAssertEqual(object["episodeUrl"] as? String, "https://e.test/ep.mp3")
        XCTAssertEqual(object["artUrl"] as? String, "https://f.test/art.jpg")
        XCTAssertEqual(
            object["addToTop"] as? Bool, true,
            "addToTop selects the head-insert path in store.AddToQueue; absent, Go reads false"
        )
        for stale in ["episode_url", "podcast_url", "add_to_top", "art_url", "artworkUrl"] {
            XCTAssertNil(object[stale], "'\(stale)' must not be on the wire — the handler has no such field")
        }
    }

    // MARK: - POST /playback/uncomplete

    func test_uncompletePlayback_sendsTheEventTimeAsAnRfc3339String() async throws {
        try await client.uncompletePlayback(
            podcastUrl: "https://f.test/feed.xml",
            episodeUrl: "https://e.test/ep.mp3",
            episodeGuid: "guid-1",
            clientUpdatedAt: Self.eventTime
        )

        let object = try capturedObject()
        XCTAssertEqual(object["episodeUrl"] as? String, "https://e.test/ep.mp3")
        XCTAssertEqual(
            object["clientUpdatedAt"] as? String, Self.expectedEventTime,
            """
            The handler parses this with time.Parse(time.RFC3339, …) and falls back \
            to server `now` on anything unreadable. `now` would let a stale \
            mark-unplayed beat a newer completion instead of being rejected by \
            MarkPlaybackUncompleted's client_updated_at guard. A number here is \
            unreadable — that is the whole reason this call site no longer builds \
            its own encoder.
            """
        )
        for stale in ["episode_url", "client_updated_at", "podcast_url", "episode_guid"] {
            XCTAssertNil(object[stale], "'\(stale)' must not be on the wire")
        }
    }

    /// `nil` must be omitted, not sent as `null` or as an empty string: the
    /// handler branches on `body.ClientUpdatedAt != ""` before parsing.
    func test_uncompletePlayback_omitsTheEventTimeEntirely_whenThereIsNone() async throws {
        try await client.uncompletePlayback(
            podcastUrl: "https://f.test/feed.xml",
            episodeUrl: "https://e.test/ep.mp3",
            episodeGuid: nil,
            clientUpdatedAt: nil
        )

        let object = try capturedObject()
        XCTAssertEqual(
            Set(object.keys), ["podcastUrl", "episodeUrl"],
            "nil fields are omitted, so the handler sees the legacy no-timestamp shape"
        )
    }

    // MARK: - POST /annotations/sync

    func test_syncAnnotations_emitsCamelCaseItemKeysUnderAnnotations() async throws {
        MockURLProtocol.responseBody = Data(#"{"synced":1,"annotations":[],"syncedAt":"2026-07-24T10:00:00Z"}"#.utf8)

        let item = SyncAnnotationItem(
            id: "annotation-1",
            episodeUrl: "https://e.test/ep.mp3",
            podcastUrl: "https://f.test/feed.xml",
            episodeGuid: "guid-1",
            timestampSec: 42.5,
            noteText: "note",
            chapterTitle: nil,
            chapterStartSec: nil,
            transcriptText: nil,
            transcriptStartSec: nil,
            transcriptEndSec: nil,
            color: nil,
            tags: ["a"],
            deleted: false,
            updatedAt: Date(timeIntervalSince1970: 1_790_330_400),
            snapshot: nil
        )
        _ = try await client.syncAnnotations([item])

        let object = try capturedObject()
        let annotations = try XCTUnwrap(object["annotations"] as? [[String: Any]])
        XCTAssertEqual(annotations.count, 1)
        let sent = annotations[0]

        XCTAssertEqual(sent["episodeUrl"] as? String, "https://e.test/ep.mp3")
        XCTAssertEqual(sent["podcastUrl"] as? String, "https://f.test/feed.xml")
        XCTAssertEqual(
            sent["timestampSec"] as? Double, 42.5,
            "the position is a number here — timestampSec is seconds-into-episode, not a wall clock"
        )
        XCTAssertEqual(sent["noteText"] as? String, "note")
        XCTAssertEqual(
            sent["updatedAt"] as? String, "2026-09-25T10:00:00.000Z",
            "per the sync contract, the edit time is an RFC 3339 string — a number reads as no stamp, i.e. an unconditional write"
        )
        for stale in ["episode_url", "podcast_url", "note_text", "timestamp_sec"] {
            XCTAssertNil(
                sent[stale],
                """
                '\(stale)' must not be on the wire — snake_case keys made the \
                handler's episodeUrl/podcastUrl guard drop every item and the \
                push silently reported synced: 0.
                """
            )
        }
    }

    /// Per the sync contract, the push response counts refused items in `stale`, present
    /// only when > 0 (like `dropped`). Absent reads as none.
    func test_syncAnnotations_decodesStale_absentAsNil() async throws {
        let item = SyncAnnotationItem(
            id: "annotation-1", episodeUrl: "https://e.test/ep.mp3", podcastUrl: "https://f.test/feed.xml",
            timestampSec: 1, noteText: "note", tags: [], deleted: false,
            updatedAt: Date(timeIntervalSince1970: 1_790_330_400)
        )
        let rows: [(name: String, body: String, stale: Int?)] = [
            ("refused items counted", #"{"synced":1,"stale":2,"annotations":[],"syncedAt":"2026-09-25T10:00:00Z"}"#, 2),
            ("nothing refused — the key is omitted", #"{"synced":3,"annotations":[],"syncedAt":"2026-09-25T10:00:00Z"}"#, nil),
        ]
        for row in rows {
            MockURLProtocol.responseBody = Data(row.body.utf8)
            let response = try await client.syncAnnotations([item])
            XCTAssertEqual(response.stale, row.stale, row.name)
        }
    }
}
