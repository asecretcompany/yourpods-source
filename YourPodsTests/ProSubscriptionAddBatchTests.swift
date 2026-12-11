// YourPodsTests/ProSubscriptionAddBatchTests.swift
import XCTest
@testable import YourPods

/// Two or more adds go as JSON arrays of at most 100 URLs. The array body
/// is proven against the server's fixture `subscriptions-add-request.json`, vendored byte for byte from the server,
/// through the REAL `pushSubscriptions`.
@MainActor
final class ProSubscriptionAddBatchTests: XCTestCase {

    private final class CapturingProtocol: URLProtocol {
        // Concurrency-safety: written on the main actor in setUp and in the test body before a push starts; written
        // by URLSession's loading thread only while that push is in flight, one request at a time (the client awaits
        // each POST). Tests in this class run serially.
        nonisolated(unsafe) static var requests: [(path: String, body: Data)] = []
        nonisolated(unsafe) static var failingRequestNumber: Int?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            Self.requests.append((request.url?.path ?? "", Self.bodyData(of: request)))
            let status = Self.requests.count == Self.failingRequestNumber ? 500 : 201
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"message":"subscribed","count":1}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}

        /// `URLSession` moves `httpBody` into a stream before the protocol sees the request.
        private static func bodyData(of request: URLRequest) -> Data {
            if let body = request.httpBody { return body }
            guard let stream = request.httpBodyStream else { return Data() }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            return data
        }
    }

    private var client: YourPodsProClient!

    override func setUp() async throws {
        try await super.setUp()
        CapturingProtocol.requests = []
        CapturingProtocol.failingRequestNumber = nil
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CapturingProtocol.self]
        client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: StubAuthProvider(),
                                   session: URLSession(configuration: config))
    }

    override func tearDown() async throws {
        CapturingProtocol.requests = []
        CapturingProtocol.failingRequestNumber = nil
        client = nil
        try await super.tearDown()
    }

    private func urls(_ count: Int) -> [String] {
        (0..<count).map { "https://feeds.example.com/\($0).xml" }
    }

    /// Every URL the captured adds carried, in order: arrays as sent, the object form by its `podcast_url`.
    private func sentAdds() throws -> [String] {
        try CapturingProtocol.requests.filter { $0.path == "/api/yourpods/subscriptions/add" }.flatMap { request -> [String] in
            let json = try JSONSerialization.jsonObject(with: request.body)
            if let array = json as? [String] { return array }
            let object = try XCTUnwrap(json as? [String: String])
            return [try XCTUnwrap(object["podcast_url"])]
        }
    }

    func test_adds_goInChunksOfAtMost100() async throws {
        let cases: [(adds: Int, requests: Int)] = [(0, 0), (1, 1), (2, 1), (100, 1), (101, 2), (250, 3)]
        for c in cases {
            CapturingProtocol.requests = []
            let sent = urls(c.adds)
            _ = try await client.pushSubscriptions(add: sent, remove: [], deviceId: "d")
            XCTAssertEqual(CapturingProtocol.requests.count, c.requests, "\(c.adds) adds")
            XCTAssertEqual(try sentAdds(), sent, "\(c.adds) adds: every URL once, in order")
        }
    }

    func test_oneAdd_keepsTheObjectBody() async throws {
        _ = try await client.pushSubscriptions(add: ["https://feeds.example.com/only.xml"], remove: [], deviceId: "d")
        let body = try JSONSerialization.jsonObject(with: try XCTUnwrap(CapturingProtocol.requests.first).body)
        XCTAssertEqual(body as? [String: String], ["podcast_url": "https://feeds.example.com/only.xml"])
    }

    func test_arrayBody_isTheServerFixturesCanonicalBody() async throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPodsTests/ContractFixtures/subscriptions-add-request.json")
        let fixture = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let canonical = try XCTUnwrap(fixture["canonical"] as? [String])

        _ = try await client.pushSubscriptions(add: canonical, remove: [], deviceId: "d")

        let request = try XCTUnwrap(CapturingProtocol.requests.first)
        XCTAssertEqual(request.path, "/api/yourpods/subscriptions/add")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: request.body) as? [String], canonical, "same URLs, same order, no keys")
    }

    func test_aFailedChunk_throws_soEveryAddStaysPending() async {
        CapturingProtocol.failingRequestNumber = 2
        do {
            _ = try await client.pushSubscriptions(add: urls(150), remove: [], deviceId: "d")
            XCTFail("a 5xx on chunk 2 must throw")
        } catch {
            XCTAssertEqual(CapturingProtocol.requests.count, 2, "nothing is sent after the failed chunk")
        }
    }

    func test_anOverLimitAdd_isLeftOut_andTheRestGoTogether() async throws {
        let over = "https://e.com/" + String(repeating: "a", count: FeedURLLimit.maxBytes - 13)    // 2,049 bytes
        var adds = urls(100)
        adds.insert(over, at: 50)
        _ = try await client.pushSubscriptions(add: adds, remove: [], deviceId: "d")
        XCTAssertEqual(CapturingProtocol.requests.count, 1)
        XCTAssertEqual(try sentAdds(), urls(100))
    }

    /// A pending add that can't be stored is left out (over the byte limit, or blank by Go's `strings.TrimSpace`), so
    /// the chunk is never a 400 that every later sync resends. What is left goes by the one-add or the array rule.
    func test_unusableAdds_areFilteredBeforeTheOneOrManyRule() async throws {
        let over = "https://e.com/" + String(repeating: "a", count: FeedURLLimit.maxBytes - 13)       // 2,049 bytes
        let exact = "https://e.com/" + String(repeating: "a", count: FeedURLLimit.maxBytes - 14)      // 2,048 bytes
        XCTAssertEqual(over.utf8.count, FeedURLLimit.maxBytes + 1, "precondition")
        XCTAssertEqual(exact.utf8.count, FeedURLLimit.maxBytes, "precondition")
        let ok = "https://feeds.example.com/ok.xml"
        let ok2 = "https://feeds.example.com/ok2.xml"

        let cases: [(name: String, adds: [String], requestBodies: [String])] = [
            ("[over, ok]: one add, object body", [over, ok], [#"{"podcast_url":"\#(ok)"}"#]),
            ("[over]: nothing to send", [over], []),
            ("exactly 2,048 bytes is sent", [exact], [#"{"podcast_url":"\#(exact)"}"#]),
            ("[blank, ok]: one add, object body", ["   \n\t ", ok], [#"{"podcast_url":"\#(ok)"}"#]),
            ("[blank]: nothing to send", ["  "], []),
            ("[empty, ok]: one add, object body", ["", ok], [#"{"podcast_url":"\#(ok)"}"#]),
            ("[blank, ok, ok2]: one array of the two", [" ", ok, ok2], [#"["\#(ok)","\#(ok2)"]"#]),
        ]
        for c in cases {
            CapturingProtocol.requests = []
            _ = try await client.pushSubscriptions(add: c.adds, remove: [], deviceId: "d")
            let bodies = try CapturingProtocol.requests.map { request -> String in
                let json = try JSONSerialization.jsonObject(with: request.body)
                return String(decoding: try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
            }
            XCTAssertEqual(bodies, c.requestBodies, c.name)
        }
    }

    func test_removals_areUnchanged_oneRequestEach() async throws {
        _ = try await client.pushSubscriptions(add: [], remove: ["https://a.example.com/feed", "https://b.example.com/feed"], deviceId: "d")
        XCTAssertEqual(CapturingProtocol.requests.map(\.path), ["/api/yourpods/subscriptions/remove", "/api/yourpods/subscriptions/remove"])
    }
}
