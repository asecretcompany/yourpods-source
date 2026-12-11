import XCTest
@testable import YourPods

/// A feed's login must reach an episode's audio host only when that host is the feed's own host, or has
/// answered 401 itself. These are the pure decisions; the probe that feeds them lives elsewhere.
final class StreamLoginPolicyTests: XCTestCase {

    func test_route_table() {
        let rows: [(String?, String, StreamLoginPolicy.Route)] = [
            ("https://pod.example.com/feed", "https://pod.example.com/ep.mp3", .feedHost),
            ("https://pod.example.com/feed", "https://media.blubrry.example/ep.mp3", .otherHost),
            ("https://medien.zeit.example/feed", "https://media-delivery.zeit.example/ep.mp3", .otherHost),
            (nil, "https://pod.example.com/ep.mp3", .otherHost),
            ("", "https://pod.example.com/ep.mp3", .otherHost),
            ("not a url", "https://pod.example.com/ep.mp3", .otherHost),
            ("https://pod.example.com/feed", "", .otherHost),
        ]
        for (feed, audio, expected) in rows {
            XCTAssertEqual(StreamLoginPolicy.route(feedURL: feed, audioURL: audio), expected, "\(feed ?? "nil") | \(audio)")
        }
    }

    func test_probeResult_table() {
        let a = URL(string: "https://media.example.com/ep.mp3")!
        let sameHostHop = URL(string: "https://media.example.com/v2/ep.mp3")!
        let cdn = URL(string: "https://cdn.example.net/ep.mp3")!
        let downgraded = URL(string: "http://media.example.com/ep.mp3")!
        let rows: [(String, Int?, URL?, StreamLoginPolicy.ProbeResult)] = [
            ("206 in place", 206, a, .open(a.absoluteString)),
            ("200 at a CDN", 200, cdn, .open(cdn.absoluteString)),
            ("401 in place", 401, a, .wantsLogin),
            ("401 after a same-host hop", 401, sameHostHop, .wantsLogin),
            ("401 at a foreign host", 401, cdn, .unknown),
            ("401 after an https→http downgrade", 401, downgraded, .unknown),
            ("403", 403, a, .unknown),
            ("400", 400, a, .unknown),
            ("503", 503, a, .unknown),
            ("no response", nil, nil, .unknown),
            ("EDGE: 200 with no final URL", 200, nil, .unknown),
        ]
        for (name, status, final, expected) in rows {
            XCTAssertEqual(StreamLoginPolicy.probeResult(status: status, requested: a, final: final), expected, name)
        }
    }

    func test_target_table() {
        let audio = "https://media.example.com/ep.mp3"
        XCTAssertEqual(StreamLoginPolicy.target(after: .open("https://cdn.example.net/x.mp3"), audioURL: audio),
                       .init(url: "https://cdn.example.net/x.mp3", sendsLogin: false, isResolved: true))
        XCTAssertEqual(StreamLoginPolicy.target(after: .wantsLogin, audioURL: audio),
                       .init(url: audio, sendsLogin: true, isResolved: false))
        XCTAssertEqual(StreamLoginPolicy.target(after: .unknown, audioURL: audio),
                       .init(url: audio, sendsLogin: false, isResolved: false))
    }
}
