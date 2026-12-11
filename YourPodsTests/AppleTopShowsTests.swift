import os
import XCTest
@testable import YourPods

final class AppleTopShowsTests: XCTestCase {
    private final class AppleStub: URLProtocol {
        struct Reply: Sendable {
            let status: Int
            let json: String
        }

        struct State {
            var replies: [String: [Reply]] = [:]
            var requests: [URLRequest] = []
            var suspendedRequest: (started: XCTestExpectation, stopped: XCTestExpectation)?
        }

        static let state = OSAllocatedUnfairLock(initialState: State())

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let request = self.request
            guard let url = request.url else { return }
            let (reply, started) = AppleStub.state.withLock { state -> (Reply?, XCTestExpectation?) in
                state.requests.append(request)
                if let suspendedRequest = state.suspendedRequest { return (nil, suspendedRequest.started) }
                guard state.replies[url.path]?.isEmpty == false else { return (nil, nil) }
                return (state.replies[url.path]?.removeFirst(), nil)
            }
            if let started {
                started.fulfill()
                return
            }
            guard let reply else {
                client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
                return
            }
            let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(reply.json.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {
            let stopped = AppleStub.state.withLock { $0.suspendedRequest?.stopped }
            stopped?.fulfill()
        }
    }

    func test_chartResolvesUniqueAddableFeedsInChartOrder() async throws {
        let client = makeClient([
            "/api/v2/ca/podcasts/top/25/podcasts.json": [.init(status: 200, json: """
                {"feed":{"title":"Top Podcasts","country":"ca","results":[
                  {"id":"17","name":"First","artistName":"First publisher","kind":"podcasts"},
                  {"id":"bogus","name":"Malformed"}, null,
                  {"id":"21","name":"Unavailable"},
                  {"id":"17","name":"Repeat ID"},
                  {"id":"33","name":"Repeat Feed"},
                  {"id":"29","name":"  ","artistName":"Last publisher"}
                ]}}
                """)],
            "/lookup": [.init(status: 200, json: """
                {"resultCount":5,"results":[null,
                  {"collectionId":29,"feedUrl":"https://feeds.example.com/last.xml","collectionName":"Last","artistName":5},
                  {"collectionId":33,"feedUrl":"https://feeds.example.com/first.xml"},
                  {"collectionId":21,"feedUrl":"javascript:void(0)"},
                  {"collectionId":17,"feedUrl":"https://feeds.example.com/first.xml"}
                ]}
                """)]
        ])

        let chart = try await client.load(region: "CA")

        XCTAssertEqual(chart.market, "ca")
        XCTAssertEqual(chart.shows.map(\.title), ["First", "Last"])
        XCTAssertEqual(chart.shows.map(\.feedUrl), ["https://feeds.example.com/first.xml", "https://feeds.example.com/last.xml"])
        let requests = AppleStub.state.withLock { $0.requests }
        XCTAssertEqual(requests.compactMap { $0.url?.host }, ["rss.marketingtools.apple.com", "itunes.apple.com"])
        XCTAssertTrue(requests.allSatisfy { $0.httpMethod == "GET" && $0.httpBody == nil && $0.value(forHTTPHeaderField: "Authorization") == nil })
        XCTAssertNil(requests.first?.url?.query)
        let lookup = try XCTUnwrap(requests.last?.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
        XCTAssertEqual(lookup.queryItems, [.init(name: "id", value: "17,21,33,29"),
                                           .init(name: "entity", value: "podcast"),
                                           .init(name: "country", value: "ca")])
    }

    func test_failedRegionalChartSharesTheUSFallbackBetweenSurfaces() async throws {
        let client = makeClient([
            "/api/v2/fr/podcasts/top/25/podcasts.json": [.init(status: 503, json: "")],
            "/api/v2/us/podcasts/top/25/podcasts.json": [Self.chartReply],
            "/lookup": [.init(status: 200, json: #"{"resultCount":0,"results":[]}"#)]
        ])

        async let homeChart = client.load(region: "FR")
        async let searchChart = client.load(region: "FR")
        let charts = try await [homeChart, searchChart]
        let cached = try await client.load(region: "FR")

        XCTAssertEqual(charts.map(\.market), ["us", "us"])
        XCTAssertTrue(charts.allSatisfy { $0.shows.isEmpty }, "An available lookup with no public feeds is an empty chart")
        XCTAssertEqual(cached.market, "us")
        let requests = AppleStub.state.withLock { $0.requests }
        XCTAssertEqual(requests.compactMap { $0.url?.path }, ["/api/v2/fr/podcasts/top/25/podcasts.json", "/api/v2/us/podcasts/top/25/podcasts.json", "/lookup"])
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "User-Agent") },
                       Array(repeating: "YourPods/1.0 (+https://yourpods.app/; iOS podcast app)", count: 3))
        let lookup = try XCTUnwrap(requests.last?.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
        XCTAssertEqual(lookup.queryItems?.first { $0.name == "country" }?.value, "us")
    }

    func test_unavailableLookupCanBeRetried() async throws {
        let client = makeClient([
            "/api/v2/us/podcasts/top/25/podcasts.json": [Self.chartReply, Self.chartReply],
            "/lookup": [.init(status: 503, json: ""),
                        .init(status: 200, json: #"{"resultCount":1,"results":[{"collectionId":17,"feedUrl":"https://feeds.example.com/first.xml"}]}"#)]
        ])

        do {
            _ = try await client.load(region: nil)
            XCTFail("An unreachable lookup must give the section a retryable failure")
        } catch is CancellationError {
            XCTFail("A server failure is not a cancellation")
        } catch {
            let chart = try await client.load(region: nil)
            XCTAssertEqual(chart.shows.map(\.title), ["First"])
        }
    }

    func test_hidingTheOnlySurfaceCancelsItsNetworkRequest() async {
        let started = expectation(description: "Chart request started")
        let stopped = expectation(description: "Chart request cancelled")
        AppleStub.state.withLock { $0 = .init(suspendedRequest: (started, stopped)) }
        let session = makeSession()
        let client = AppleTopShows(session: session)
        let visibleSection = Task { try await client.load(region: "us") }
        await fulfillment(of: [started], timeout: 2)

        visibleSection.cancel()
        await fulfillment(of: [stopped], timeout: 2)

        session.invalidateAndCancel()
        switch await visibleSection.result {
        case .failure(is CancellationError): break
        default: XCTFail("The view should receive a cancellation after it hides")
        }
    }

    private static let chartReply = AppleStub.Reply(status: 200, json: """
        {"feed":{"title":"Top Podcasts","country":"us","results":[{"id":"17","name":"First","artistName":"First publisher"}]}}
        """)

    private func makeClient(_ replies: [String: [AppleStub.Reply]]) -> AppleTopShows {
        AppleStub.state.withLock { $0 = .init(replies: replies) }
        return AppleTopShows(session: makeSession())
    }

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppleStub.self]
        return URLSession(configuration: config)
    }
}
