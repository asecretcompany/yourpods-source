import XCTest
@testable import YourPods

/// Which links in What's New and News may open: https on yourpods.app itself, or a
/// `yourpods://screen?name=<id>` link whose name is on the allow-list. Anything else renders the item read-only.
final class AnnouncementLinkPolicyTests: XCTestCase {

    func test_allows() {
        let table: [(url: String, expected: Bool)] = [
            // The site's own pages.
            ("https://yourpods.app/", true),
            ("https://yourpods.app/de-de/whats-new/#v26-9-0", true),
            ("https://yourpods.app/news/?ref=x", true),
            ("https://yourpods.app", true),
            // EDGE: 443 is the default port for https, so naming it is the same address.
            ("https://yourpods.app:443/news/", true),
            // EDGE: scheme and host compare case-insensitively (both are, in URLs and DNS).
            ("HTTPS://YourPods.App/news/", true),
            // Not https.
            ("http://yourpods.app/news/", false),
            ("ftp://yourpods.app/", false),
            ("file:///yourpods.app/", false),
            // Not exactly yourpods.app.
            ("https://www.yourpods.app/", false),
            ("https://news.yourpods.app/", false),
            ("https://yourpods.app.evil.com/", false),
            ("https://evilyourpods.app/", false),
            ("https://yourpods.ap/", false),
            ("https://evil.com/yourpods.app/", false),
            ("https://evil.com/?u=https://yourpods.app/", false),
            // EDGE: a trailing-dot host is a different spelling the policy does not accept.
            ("https://yourpods.app./", false),
            // User info, whichever side of the @ names yourpods.app.
            ("https://yourpods.app@evil.com/", false),
            ("https://user@yourpods.app/", false),
            ("https://user:pass@yourpods.app/", false),
            ("https://@yourpods.app/", false),
            // A port other than the default.
            ("https://yourpods.app:8443/", false),
            ("https://yourpods.app:80/", false),
            // App links: only an allow-listed screen.
            ("yourpods://screen?name=downloads", true),
            ("yourpods://screen?name=ultra", true),
            ("yourpods://screen?name=nope", false),
            ("yourpods://screen", false),
            ("yourpods://podcast?feed=https%3A%2F%2Ff%2Fshow.xml", false),
            ("yourpods://episode?feed=https%3A%2F%2Ff%2Fshow.xml&guid=g1", false),
            ("yourpods://action/togglePlay", false),
            // Other schemes.
            ("javascript:alert(1)", false),
            ("mailto:hello@yourpods.app", false),
            ("data:text/html,hi", false),
        ]
        for row in table {
            guard let url = URL(string: row.url) else { return XCTFail("fixture is not a URL: \(row.url)") }
            XCTAssertEqual(AnnouncementLinkPolicy.allows(url), row.expected, row.url)
        }
    }
}

/// The policy is asked on every render, so it must not log: an older build reading a feed that names a later screen would log on
/// every frame. It reads the allow-list through the pure `DeepLinkScreen(screenLink:)`, never through the logging
/// `DeepLinkParser.parse`, and the parser's own log of an ignored screen name (an externally supplied string) is private.
final class AnnouncementLinkPolicyLoggingTests: XCTestCase {

    func test_screenLinkLookup_isTheParsersAllowList() {
        let table: [(url: String, expected: DeepLinkScreen?)] = [
            ("yourpods://screen?name=downloads", .downloads),
            ("yourpods://screen?name=ultra", .ultra),
            ("yourpods://screen?name=downloads&x=1", .downloads),
            ("yourpods://screen?name=nope", nil),
            ("yourpods://screen?name=", nil),
            ("yourpods://screen", nil),
            ("yourpods://podcast?name=downloads", nil),
            ("https://yourpods.app/screen?name=downloads", nil),
            ("other://screen?name=downloads", nil),
        ]
        for row in table {
            guard let url = URL(string: row.url) else { return XCTFail("fixture is not a URL: \(row.url)") }
            XCTAssertEqual(DeepLinkScreen(screenLink: url), row.expected, row.url)
            // The parser answers the same screen for every link the lookup reads, so the policy and the router never disagree.
            if let expected = row.expected { XCTAssertEqual(DeepLinkParser.parse(url), .screen(expected), row.url) }
        }
    }

    func test_policySource_neverCallsTheLoggingParser_orLogs() throws {
        let source = try String(contentsOf: SourceScanning.repoRoot()
            .appendingPathComponent("YourPods/YourPods/Models/WhatsNew/AnnouncementLinkPolicy.swift"), encoding: .utf8)
        let code = String(SourceScanning.masked(source))
        XCTAssertFalse(code.contains("DeepLinkParser.parse"), "AnnouncementLinkPolicy calls DeepLinkParser.parse, which logs")
        XCTAssertFalse(code.contains("Logger") || code.contains("logger") || code.contains("os_log"), "AnnouncementLinkPolicy logs")
        XCTAssertTrue(code.contains("DeepLinkScreen(screenLink:"), "the policy no longer reads the allow-list through the pure lookup")
    }

    func test_parsersIgnoredScreenLog_keepsTheNamePrivate() throws {
        let source = try String(contentsOf: SourceScanning.repoRoot()
            .appendingPathComponent("YourPods/YourPods/Services/DeepLinkParser.swift"), encoding: .utf8)
        let lines = source.components(separatedBy: "\n").filter { $0.contains("screen link ignored") }
        XCTAssertEqual(lines.count, 1, "the parser's ignored-screen log line moved: \(lines)")
        for line in lines {
            XCTAssertFalse(line.contains("privacy: .public"), "the ignored screen name is logged publicly: \(line)")
        }
    }
}
