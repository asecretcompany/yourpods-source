import XCTest
@testable import YourPods

// MARK: - Enclosure Login Probe Tests

/// `EnclosureLoginProbe` over `ResolverStubProtocol`: what one unauthenticated ranged GET makes of an audio URL's chain.
final class EnclosureLoginProbeTests: XCTestCase {

    override func setUp() {
        super.setUp()
        ResolverStubProtocol.reset()
    }

    func test_probe_readsTheChain_table() async {
        let rows: [(String, [String: ResolverStubProtocol.Answer], String, StreamLoginPolicy.ProbeResult)] = [
            ("206 in place", ["https://p1.example.com/a.mp3": .status(206)],
             "https://p1.example.com/a.mp3", .open("https://p1.example.com/a.mp3")),
            ("302 to a CDN, then 200",
             ["https://p2.example.com/a.mp3": .redirect("https://cdn.p2.example.net/a.mp3"),
              "https://cdn.p2.example.net/a.mp3": .status(200)],
             "https://p2.example.com/a.mp3", .open("https://cdn.p2.example.net/a.mp3")),
            ("401 in place", ["https://p3.example.com/a.mp3": .status(401)],
             "https://p3.example.com/a.mp3", .wantsLogin),
            ("302 to a foreign host that answers 401",
             ["https://p4.example.com/a.mp3": .redirect("https://other.p4.example.net/a.mp3"),
              "https://other.p4.example.net/a.mp3": .status(401)],
             "https://p4.example.com/a.mp3", .unknown),
            ("403", ["https://p5.example.com/a.mp3": .status(403)], "https://p5.example.com/a.mp3", .unknown),
            ("503", ["https://p6.example.com/a.mp3": .status(503)], "https://p6.example.com/a.mp3", .unknown),
            ("no route: the transport fails", [:], "https://p7.example.com/a.mp3", .unknown),
            ("EDGE: not a URL", [:], "", .unknown),
            ("EDGE: a local path", [:], "/var/tmp/a.mp3", .unknown),
        ]
        for (name, routes, url, expected) in rows {
            ResolverStubProtocol.route(routes)
            let result = await EnclosureLoginProbe(configuration: ResolverStubProtocol.configuration).probe(url)
            XCTAssertEqual(result, expected, name)
        }
    }

    func test_probe_sendsARangedGet_withNoLogin() async {
        ResolverStubProtocol.route(["https://p8.example.com/a.mp3": .status(206)])
        _ = await EnclosureLoginProbe(configuration: ResolverStubProtocol.configuration).probe("https://p8.example.com/a.mp3")
        let request = ResolverStubProtocol.recordedRequests.last
        XCTAssertEqual(request?.httpMethod, "GET")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "Range"), "bytes=0-1")
        XCTAssertNil(request?.value(forHTTPHeaderField: "Authorization"))
    }

    /// Review Focus 1: a server that ignores Range. The stub sends 200 and headers, then never finishes the body.
    func test_probe_returnsAtTheHeaders_whenTheBodyNeverEnds() async {
        ResolverStubProtocol.route(["https://p9.example.com/a.mp3": .headersThenStall(200)])
        let done = expectation(description: "probe returned")
        Task {
            let result = await EnclosureLoginProbe(configuration: ResolverStubProtocol.configuration)
                .probe("https://p9.example.com/a.mp3")
            XCTAssertEqual(result, .open("https://p9.example.com/a.mp3"))
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 2)
    }

    /// The injected `timeout`: a host that never answers is `.unknown` once it passes, not a hang on the playback-start path.
    func test_probe_givesUp_whenTheHostNeverAnswers() async {
        ResolverStubProtocol.route(["https://p10.example.com/a.mp3": .neverAnswers])
        let done = expectation(description: "probe returned")
        Task {
            let result = await EnclosureLoginProbe(configuration: ResolverStubProtocol.configuration, timeout: 0.5)
                .probe("https://p10.example.com/a.mp3")
            XCTAssertEqual(result, .unknown)
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 3)
    }
}
