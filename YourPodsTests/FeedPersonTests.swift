import SwiftUI
import XCTest
@testable import YourPods

/// `FeedPerson` follows the YourPods server's persons extraction: name trimmed and an empty name dropped, role trimmed and lowercased with an empty
/// role meaning "host", group trimmed and lowercased, `img` and `href` kept as written.
final class FeedPersonTests: XCTestCase {

    func test_init_followsTheServersRules() {
        let rows: [(name: String, input: (name: String, role: String?, group: String?),
                    expected: (name: String, role: String, group: String?)?)] = [
            ("trims the name, defaults the role to host", (" Ada ", nil, nil), ("Ada", "host", nil)),
            ("lowercases and trims role and group", ("Bob", " Guest ", " Cast "), ("Bob", "guest", "cast")),
            ("a blank name is dropped", ("  ", "host", nil), nil),
            ("EDGE: a blank role means host", ("Cy", "  ", nil), ("Cy", "host", nil)),
            ("EDGE: a blank group is no group", ("Di", "host", "  "), ("Di", "host", nil)),
        ]
        for row in rows {
            let person = FeedPerson(name: row.input.name, role: row.input.role, group: row.input.group,
                                    img: nil, href: nil)
            if let expected = row.expected {
                XCTAssertEqual(person?.name, expected.name, row.name)
                XCTAssertEqual(person?.role, expected.role, row.name)
                XCTAssertEqual(person?.group, expected.group, row.name)
            } else {
                XCTAssertNil(person, row.name)
            }
        }
    }

    func test_init_keepsImgAndHrefExactlyAsWritten() throws {
        let person = try XCTUnwrap(FeedPerson(name: "Ada", role: "host", group: nil,
                                              img: " HTTPS://Example.com/A.JPG ", href: "http://Example.com/Ada"))
        XCTAssertEqual(person.img, " HTTPS://Example.com/A.JPG ")
        XCTAssertEqual(person.href, "http://Example.com/Ada")
    }

    func test_encodeDecode_roundTrips_andGarbageDecodesEmpty() throws {
        let ada = try XCTUnwrap(FeedPerson(name: "Ada", role: "host", group: "cast", img: "i", href: "h"))
        let bob = try XCTUnwrap(FeedPerson(name: "Bob", role: "guest", group: nil, img: nil, href: nil))
        let json = try XCTUnwrap(FeedPerson.encode([ada, bob]))
        XCTAssertEqual(FeedPerson.decode(json), [ada, bob])
        XCTAssertEqual(FeedPerson.encode([ada, bob]), json, "sortedKeys: the same input is the same string")
        XCTAssertNil(FeedPerson.encode([]))
        XCTAssertEqual(FeedPerson.decode("not json"), [])
        XCTAssertEqual(FeedPerson.decode(nil), [])
        XCTAssertEqual(FeedPerson.decode("[{\"name\":\"x\"}]"), [], "a row missing a required key is undecodable")
    }

    func test_maxPerOwner_isFifty() {
        XCTAssertEqual(FeedPerson.maxPerOwner, 50)
    }

    // MARK: - Display

    private func person(_ name: String, role: String? = nil, group: String? = nil,
                        img: String? = nil, href: String? = nil) throws -> FeedPerson {
        try XCTUnwrap(FeedPerson(name: name, role: role, group: group, img: img, href: href))
    }

    func test_display_headingAndFilter_followTheWeb() throws {
        let host = try person("Ada")
        let hostCast = try person("Ada", role: "host", group: "cast")
        let guest = try person("Bob", role: "guest")
        let producerCrew = try person("Cy", role: "producer", group: "crew")
        let guestCrew = try person("Di", role: "guest", group: "crew")
        let rows: [(name: String, input: [FeedPerson], heading: FeedPersonsDisplay.Heading?, shown: [FeedPerson])] = [
            ("a host alone", [host], .hostedBy, [host]),
            ("a guest makes it Hosts & Guests", [host, guest], .hostsAndGuests, [host, guest]),
            ("crew is not shown, and a crew producer is not a guest", [hostCast, producerCrew], .hostedBy, [hostCast]),
            ("only crew shows nothing", [guestCrew], nil, []),
            ("EDGE: the heading looks at ALL persons, so a crew guest still says Hosts & Guests",
             [host, guestCrew], .hostsAndGuests, [host]),
            ("EDGE: no persons", [], nil, []),
        ]
        for row in rows {
            let made = FeedPersonsDisplay.make(row.input)
            XCTAssertEqual(made?.heading, row.heading, row.name)
            XCTAssertEqual(made?.shown ?? [], row.shown, row.name)
        }
    }

    func test_safeLink_allowsOnlyWebAndMail() {
        let allowed: [(String, String)] = [
            ("https://a.b/x", "https://a.b/x"),
            ("HTTP://a.b", "HTTP://a.b"),
            (" mailto:x@y.z", "mailto:x@y.z"),
            ("  https://a.b/y\n", "https://a.b/y"),
        ]
        for (input, expected) in allowed {
            XCTAssertEqual(FeedPersonsDisplay.safeLink(input)?.absoluteString, expected, input)
        }
        let refused: [String?] = ["javascript:alert(1)", "data:text/html,x", "ftp://a.b", "file:///etc/passwd", "", "   ", "a.b/x", nil]
        for input in refused {
            XCTAssertNil(FeedPersonsDisplay.safeLink(input), String(describing: input))
        }
    }

    /// `img` is stored as the feed wrote it and `CachedAsyncImage` hands the URL to `URLSession`, which
    /// would read a `file:` or `data:` URL. So the view asks `imageURL`, and only http and https pass.
    func test_imageURL_allowsOnlyHttpAndHttps() {
        let allowed: [(String, String)] = [
            ("https://a.b/x.jpg", "https://a.b/x.jpg"),
            ("HTTP://a.b/x.png", "HTTP://a.b/x.png"),
            (" https://a.b/y.jpg\n", "https://a.b/y.jpg"),
        ]
        for (input, expected) in allowed {
            XCTAssertEqual(FeedPersonsDisplay.imageURL(input)?.absoluteString, expected, input)
        }
        let refused: [String?] = [
            "file:///etc/passwd", "javascript:alert(1)", "data:image/png;base64,AAAA", "mailto:x@y.z", "ftp://a.b/x.jpg",
            "//a.b/x.jpg", "not a url", "https://", "", "   ", nil,
        ]
        for input in refused {
            XCTAssertNil(FeedPersonsDisplay.imageURL(input), String(describing: input))
        }
    }

    func test_roleLabel_hidesHost() throws {
        XCTAssertNil(FeedPersonsDisplay.roleLabel(try person("Ada")), "no role means host")
        XCTAssertNil(FeedPersonsDisplay.roleLabel(try person("Ada", role: "host")))
        XCTAssertEqual(FeedPersonsDisplay.roleLabel(try person("Bob", role: "guest")), "Guest", "capitalised like the web")
        XCTAssertEqual(FeedPersonsDisplay.roleLabel(try person("Cy", role: "Co-Host ")), "Co-host", "a hyphenated role is one word")
        XCTAssertEqual(FeedPersonsDisplay.roleLabel(try person("Di", role: "sound designer")), "Sound Designer", "each word")
    }

    func test_accessibilityLabel_nameOrNameAndRole() throws {
        XCTAssertEqual(FeedPersonsDisplay.accessibilityLabel(try person("Ada")), "Ada")
        XCTAssertEqual(FeedPersonsDisplay.accessibilityLabel(try person("Bob", role: "guest")), "Bob, Guest")
    }

    func test_bothPages_showPersons() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) -> String {
            (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
        }
        XCTAssertTrue(source("YourPods/YourPods/Views/PodcastDetailView.swift")
            .contains("FeedPersonsView(json: podcast.personsJSON"), "the show's page passes the show's credits")

        let sheet = source("YourPods/YourPods/Views/EpisodeDetailSheet.swift")
        let start = try XCTUnwrap(sheet.range(of: "private var metadataSection"), "metadataSection exists")
        let tail = sheet[start.upperBound...]
        let section = tail[..<(tail.range(of: "\n    private var ")?.lowerBound ?? tail.endIndex)]
        XCTAssertTrue(section.contains("FeedPersonsView(json: episode.personsJSON"),
                      "the episode page passes the episode's credits inside metadataSection")

        let view = source("YourPods/YourPods/Views/Components/FeedPersonsView.swift")
        let marker = try XCTUnwrap(view.range(of: "\n        .onChange(of: json, initial: true)"), "the decode hangs off onChange")
        XCTAssertEqual(view.components(separatedBy: "FeedPerson.decode(").count - 1, 1, "decode appears exactly once")
        let afterMarker = view[marker.upperBound...]
        let block = afterMarker[..<(afterMarker.range(of: "\n        }")?.upperBound ?? afterMarker.endIndex)]
        XCTAssertTrue(block.contains("FeedPerson.decode("), "and that once is inside the onChange block, not init or body")
    }

    // MARK: - The view draws after its first render

    /// The view decodes in `.onChange(of: json, initial: true)`, and its `Group` holds a conditional that is empty
    /// until that decode lands. A modifier on an empty conditional could never fire, so this hosts the real view in
    /// a window and lays it out until its height exceeds `exceeding` (an empty view still reports a nonzero height
    /// from the hosting controller, so the empty height is measured, not assumed to be 0).
    ///
    /// The wait is an expectation, not a sleep: `growthExpected` waits for the height to pass `exceeding` and ends
    /// the moment it does. When no growth is expected the expectation is inverted, so the test passes only if the
    /// height never passes it within the window.
    @MainActor
    private func renderedHeight(json: String?, style: FeedPersonsView.Style, exceeding: CGFloat,
                                growthExpected: Bool) async -> CGFloat {
        let host = UIHostingController(rootView: FeedPersonsView(json: json, style: style))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        func measure() -> CGFloat {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            return host.sizeThatFits(in: CGSize(width: 390, height: CGFloat.greatestFiniteMagnitude)).height
        }
        let grew = expectation(description: "the credits are drawn")
        grew.isInverted = !growthExpected
        let poll = Task { @MainActor in
            while !Task.isCancelled {
                if measure() > exceeding { grew.fulfill(); return }
                await Task.yield()
            }
        }
        await fulfillment(of: [grew], timeout: growthExpected ? 10 : 0.25)
        poll.cancel()
        return measure()
    }

    @MainActor
    func test_view_drawsTheCredits_afterTheFirstRender_andNothingWithoutThem() async throws {
        let empty = await renderedHeight(json: nil, style: .podcast, exceeding: .infinity, growthExpected: false)
        let json = try XCTUnwrap(FeedPerson.encode([try person("Ada"), try person("Bob", role: "guest")]))
        for style in [FeedPersonsView.Style.podcast, .episode] {
            let drawn = await renderedHeight(json: json, style: style, exceeding: empty, growthExpected: true)
            XCTAssertGreaterThan(drawn, empty, "\(style): credits appear once decoded")
        }
        let crewOnly = try XCTUnwrap(FeedPerson.encode([try person("Di", role: "guest", group: "crew")]))
        let crewHeight = await renderedHeight(json: crewOnly, style: .episode, exceeding: .infinity, growthExpected: false)
        XCTAssertEqual(crewHeight, empty, accuracy: 0.5, "negative control: crew only draws what no credits draw")
    }

    /// The chip is not clipped to a capsule: at accessibility sizes a name wraps to several lines and a capsule's
    /// round ends would cut it.
    func test_chip_isNotClippedToACapsule() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let view = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/Components/FeedPersonsView.swift"),
                              encoding: .utf8)
        XCTAssertFalse(view.contains("Capsule()"), "a wrapped name needs a rounded rectangle")
        XCTAssertTrue(view.contains("RoundedRectangle("))
        XCTAssertTrue(view.contains("$0.isFinite ? $0 : nil"), "an infinite width proposal reports the width the chips need")
    }
}
