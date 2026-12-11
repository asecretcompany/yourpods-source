import XCTest
@testable import YourPods

final class MacAgentVisibilityTests: XCTestCase {
    func testOnlyUniqueCredentialFreePublicShowsAreEligible() {
        func show(_ feed: String, withheld: Bool = false) -> PodcastSnapshot {
            PodcastSnapshot(feedUrl: feed, title: "Title", author: nil, artworkUrl: nil, withholdFromSystem: withheld)
        }
        let visible = show("https://wood.example/feed")
        let duplicate = show("https://two.example/feed")
        let rows = [show("https://feed.example/path?token=fixture-secret"), visible, duplicate,
                    show("https://private.supercast.com/feed"), duplicate, show("https://unknown.example/rss", withheld: true)]
        XCTAssertEqual(MacAgentVisibility.publicShows(rows), [visible])
    }

    func testSignedEnclosuresAndPublisherSuppliedAddressesStayInsideTheApp() {
        for address in [nil, "file:///Users/fixture/private", "https://a.example/a.mp3?token=fixture-secret",
                        "https://audio.supercast.com/a.mp3", "https://u:p@audio.example/a.mp3", "relative.mp3"] {
            XCTAssertFalse(MacAgentVisibility.publicEnclosure(address))
        }
        XCTAssertTrue(MacAgentVisibility.publicEnclosure("https://audio.example/public.mp3"))
        XCTAssertFalse(MacAgentVisibility.publicEnclosure("https://cdn.example/4F576E30-1FAA-4E5C-92E2-000000000006.mp3?format=audio"),
                       "Withhold token-shaped media addresses when the app cannot establish that they are public")
        for title in ["Source https://a.example/file?token=fixture-secret", "File /Users/fixture/private",
                      "Publisher https%3A%2F%2Fa.example%2Fsecret", "Publisher https%253A%252F%252Fa.example%252Fsecret",
                      "See (/Users/fixture/private)", "Episode with fixture-guid"] {
            XCTAssertNil(MacAgentVisibility.display(title, identifiers: ["fixture-guid"]))
        }
        XCTAssertEqual(MacAgentVisibility.display("Woodworking lathe", identifiers: ["lathe"]), "Woodworking lathe")
        XCTAssertEqual(MacAgentVisibility.display("Woodworking – joints"), "Woodworking – joints")
    }
    func testDisplayBoundsMultibyteTitlesSoAFullPageFitsOneResponse() throws {
        let grapheme = "a" + String(repeating: "\u{0301}", count: 12)
        let field = try XCTUnwrap(MacAgentVisibility.display(String(repeating: grapheme, count: 100)))
        XCTAssertLessThanOrEqual(field.utf8.count, 768)
        XCTAssertEqual(field, String(repeating: grapheme, count: field.count))
    }

    func testVerifiedMediaDoesNotAuthorizeAnotherEnclosureWithTheSameGUID() {
        let feed = "https://wood.example/feed"
        let original = MacAgentVerifiedSource(feed: feed, guid: "shared", audioURL: "https://wood.example/first.mp3")
        let replacement = MacAgentVerifiedSource(feed: feed, guid: "shared", audioURL: "https://wood.example/replacement.mp3")
        let verified = Set([replacement])
        XCTAssertTrue(verified.contains(replacement))
        XCTAssertFalse(verified.contains(original))
    }
}
