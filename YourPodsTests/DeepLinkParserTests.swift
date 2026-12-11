import XCTest
@testable import YourPods

final class DeepLinkParserTests: XCTestCase {
    func test_episode_withTimestamp() {
        let url = URL(string: "yourpods://episode?feed=https%3A%2F%2Ff%2Fshow.xml&guid=g1&url=https%3A%2F%2Fcdn%2Fep.mp3&t=342")!
        XCTAssertEqual(DeepLinkParser.parse(url),
            .episode(feed: "https://f/show.xml", guid: "g1", audioUrl: "https://cdn/ep.mp3", startSec: 342))
    }

    func test_episode_withoutTimestamp() {
        let url = URL(string: "yourpods://episode?feed=https%3A%2F%2Ff%2Fshow.xml&guid=g1&url=https%3A%2F%2Fcdn%2Fep.mp3")!
        XCTAssertEqual(DeepLinkParser.parse(url),
            .episode(feed: "https://f/show.xml", guid: "g1", audioUrl: "https://cdn/ep.mp3", startSec: nil))
    }

    func test_podcast() {
        let url = URL(string: "yourpods://podcast?feed=https%3A%2F%2Ff%2Fshow.xml")!
        XCTAssertEqual(DeepLinkParser.parse(url), .podcast(feed: "https://f/show.xml"))
    }

    func test_actionHost_isIgnored() {
        XCTAssertNil(DeepLinkParser.parse(URL(string: "yourpods://action/togglePlay")!))
    }

    func test_episode_missingFeed_isNil() {
        XCTAssertNil(DeepLinkParser.parse(URL(string: "yourpods://episode?guid=g1&url=u")!))
    }

    // MARK: - Clip shares (`tEnd`)

    /// `tEnd` is honored only when it names a real end AFTER the start. Every other
    /// shape must parse exactly as the link did before clips existed — `endSec: nil`,
    /// `startSec` untouched — because older links, and links from a landing page that
    /// emits a bad value, must keep today's open-ended behavior.
    func test_episode_clipEnd_isHonoredOnlyWhenItIsAfterTheStart() {
        let base = "yourpods://episode?feed=https%3A%2F%2Ff%2Fshow.xml&guid=g1&url=https%3A%2F%2Fcdn%2Fep.mp3"
        let cases: [(query: String, startSec: Int?, endSec: Int?, why: String)] = [
            ("&t=83&tEnd=165", 83, 165, "a well-formed clip"),
            ("&tEnd=165&t=83", 83, 165, "parameter order does not matter"),
            ("&tEnd=90", nil, 90, "no t means the clip starts at 0; the start stays unset"),
            ("&t=0&tEnd=90", 0, 90, "an explicit zero start"),
            ("&t=83", 83, nil, "EDGE: no tEnd — today's timestamp link"),
            ("&t=83&tEnd=0", 83, nil, "EDGE: tEnd=0 is the documented 'open-ended' value"),
            ("&t=83&tEnd=", 83, nil, "EDGE: an empty tEnd"),
            ("&t=83&tEnd=abc", 83, nil, "EDGE: not a number"),
            ("&t=83&tEnd=165.5", 83, nil, "EDGE: not an integer — the contract is whole seconds"),
            ("&t=83&tEnd=-5", 83, nil, "EDGE: negative"),
            ("&t=83&tEnd=83", 83, nil, "EDGE: tEnd == t is an empty clip"),
            ("&t=83&tEnd=40", 83, nil, "EDGE: tEnd before t"),
            ("&tEnd=0", nil, nil, "EDGE: tEnd=0 with no start"),
        ]

        for c in cases {
            let parsed = DeepLinkParser.parse(URL(string: base + c.query)!)
            XCTAssertEqual(
                parsed,
                .episode(feed: "https://f/show.xml", guid: "g1", audioUrl: "https://cdn/ep.mp3",
                         startSec: c.startSec, endSec: c.endSec),
                "\(c.query): \(c.why)"
            )
        }
    }

    /// `tEnd` belongs to the episode kind only; a podcast link that happens to carry one
    /// is still a podcast link.
    func test_podcast_ignoresATEnd() {
        let url = URL(string: "yourpods://podcast?feed=https%3A%2F%2Ff%2Fshow.xml&t=5&tEnd=90")!
        XCTAssertEqual(DeepLinkParser.parse(url), .podcast(feed: "https://f/show.xml"))
    }
}
