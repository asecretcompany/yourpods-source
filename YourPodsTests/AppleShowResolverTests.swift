// YourPodsTests/AppleShowResolverTests.swift
import XCTest
@testable import YourPods

/// Apple's lookup only, 100 IDs a request, and nothing but show numbers leave the device.
final class AppleShowResolverTests: XCTestCase {

    /// Answers each lookup from `catalog` by the IDs in its query. Assertions stay in the tests, never in here
    /// (`ProWireCasingAuditTests` guard 3).
    private final class AppleStub: URLProtocol {
        // Concurrency-safety: written by the test before `resolve` and read by URLSession's loading thread while
        // that call is in flight; the resolver sends its chunks one after another, and tests in this class run serially.
        nonisolated(unsafe) static var catalog: [Int: [String: Any]] = [:]
        nonisolated(unsafe) static var failingRequestNumbers: Set<Int> = []
        nonisolated(unsafe) static var requests: [URLRequest] = []

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            Self.requests.append(request)
            if Self.failingRequestNumbers.contains(Self.requests.count) {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            let ids = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "id" }?.value?
                .split(separator: ",").compactMap { Int($0) } ?? []
            let results = ids.compactMap { Self.catalog[$0] }
            let body = (try? JSONSerialization.data(withJSONObject: ["resultCount": results.count, "results": results])) ?? Data()
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    /// Final review m20: `URLSession.shared` keeps cookies and a cache across requests, so anything Apple set could link one
    /// lookup to the next. The resolver's own session is ephemeral unless a test or caller hands it one.
    func test_theDefaultSession_isEphemeral_andAnInjectedOneIsUsed() {
        let session = AppleShowResolver().session
        XCTAssertFalse(session === URLSession.shared, "the shared session keeps cookies and a cache between lookups")
        XCTAssertFalse(session.configuration.httpCookieStorage === HTTPCookieStorage.shared)
        XCTAssertEqual(session.configuration.urlCache?.diskCapacity, 0, "an ephemeral session writes no cache to disk")

        let injected = URLSession(configuration: .ephemeral)
        XCTAssertTrue(AppleShowResolver(session: injected).session === injected)
    }

    private var resolver: AppleShowResolver!

    override func setUp() {
        super.setUp()
        AppleStub.catalog = [:]
        AppleStub.failingRequestNumbers = []
        AppleStub.requests = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppleStub.self]
        resolver = AppleShowResolver(session: URLSession(configuration: config))
    }

    override func tearDown() {
        AppleStub.catalog = [:]
        AppleStub.failingRequestNumbers = []
        AppleStub.requests = []
        resolver = nil
        super.tearDown()
    }

    private func entry(_ id: Int, feed: String? = nil) -> [String: Any] {
        var entry: [String: Any] = ["wrapperType": "track", "kind": "podcast", "collectionId": id,
                                    "collectionName": "Show \(id)", "artistName": "Maker \(id)",
                                    "artworkUrl600": "https://is1.mzstatic.com/\(id).jpg"]
        if let feed { entry["feedUrl"] = feed }
        return entry
    }

    func test_ids_areAskedInChunksOf100() async {
        for (count, expectedRequests) in [(1, 1), (100, 1), (101, 2), (250, 3)] {
            AppleStub.requests = []
            let ids = Array(1...count)
            for id in ids { AppleStub.catalog[id] = entry(id, feed: "https://feeds.example.com/\(id).xml") }
            let resolved = await resolver.resolve(ids)
            XCTAssertEqual(AppleStub.requests.count, expectedRequests, "\(count) IDs")
            XCTAssertEqual(resolved.count, count, "\(count) IDs")
        }
    }

    func test_found_keepsApplesNameAndArtwork() async {
        AppleStub.catalog[42] = entry(42, feed: "https://feeds.example.com/42.xml")
        let resolved = await resolver.resolve([42])
        XCTAssertEqual(resolved[42], .found(AppleShow(id: 42, feedUrl: "https://feeds.example.com/42.xml",
                                                      collectionName: "Show 42", artistName: "Maker 42",
                                                      artworkUrl600: "https://is1.mzstatic.com/42.jpg")))
    }

    /// Apple knows the show but has no feed address for it: not found, with its name, so Search can be prefilled.
    func test_noFeedURL_isNotFound_withApplesName() async {
        AppleStub.catalog[7] = entry(7)
        let resolved = await resolver.resolve([7])
        guard case .notFound(let show)? = resolved[7] else { return XCTFail("expected notFound, got \(String(describing: resolved[7]))") }
        XCTAssertEqual(show?.collectionName, "Show 7")
    }

    /// A feed address over `FeedURLLimit` can't be stored, so it is not found, but Apple's name still reaches Search.
    func test_EDGE_feedURLOverTheLimit_isNotFound_withApplesName() async {
        let tooLong = "https://feeds.example.com/" + String(repeating: "a", count: FeedURLLimit.maxBytes)
        AppleStub.catalog[8] = entry(8, feed: tooLong)
        let resolved = await resolver.resolve([8])
        guard case .notFound(let show)? = resolved[8] else { return XCTFail("expected notFound, got \(String(describing: resolved[8]))") }
        XCTAssertEqual(show?.collectionName, "Show 8")
    }

    func test_EDGE_idMissingFromAppleAnswer_isNotFoundWithNoName() async {
        let resolved = await resolver.resolve([999])
        XCTAssertEqual(resolved[999], .notFound(nil))
    }

    func test_aFailedRequest_makesOnlyItsChunkUnreachable() async {
        let ids = Array(1...150)
        for id in ids { AppleStub.catalog[id] = entry(id, feed: "https://feeds.example.com/\(id).xml") }
        AppleStub.failingRequestNumbers = [2]
        let resolved = await resolver.resolve(ids)
        XCTAssertTrue((1...100).allSatisfy { if case .found = resolved[$0] { return true } else { return false } })
        XCTAssertTrue((101...150).allSatisfy { resolved[$0] == .unreachable })
    }

    func test_duplicateIDs_areAskedOnce() async {
        AppleStub.catalog[5] = entry(5, feed: "https://feeds.example.com/5.xml")
        _ = await resolver.resolve([5, 5, 5])
        let query = AppleStub.requests.first.flatMap { URLComponents(url: $0.url!, resolvingAgainstBaseURL: false) }
        XCTAssertEqual(query?.queryItems?.first { $0.name == "id" }?.value, "5")
    }

    /// Privacy: only Apple, only `/lookup`, only show numbers. No feed address and no other host.
    func test_privacy_onlyShowNumbersGoToApple_andNothingGoesToPodcastIndex() async {
        for id in 1...120 { AppleStub.catalog[id] = entry(id) }      // every one unmatched: no fallback is tried
        _ = await resolver.resolve(Array(1...120))
        XCTAssertFalse(AppleStub.requests.isEmpty)
        for request in AppleStub.requests {
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            XCTAssertEqual(components?.host, "itunes.apple.com")
            XCTAssertEqual(components?.path, "/lookup")
            XCTAssertEqual(Set(components?.queryItems?.map(\.name) ?? []), ["id", "entity"])
            let ids = components?.queryItems?.first { $0.name == "id" }?.value ?? ""
            XCTAssertNotNil(ids.wholeMatch(of: /[0-9,]+/), ids)
            XCTAssertEqual(request.httpMethod ?? "GET", "GET")
            XCTAssertNil(request.httpBody)
            XCTAssertFalse(request.url!.absoluteString.contains("podcastindex"))
        }
    }
}
