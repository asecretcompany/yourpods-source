import XCTest
@testable import YourPods

/// An `Authorization` header must never cross a redirect to a host the user did
/// not give credentials to.
///
/// This existed correctly in one place and not the other. `URLResolver`'s
/// `RedirectTracker` has always checked host parity and refused an HTTPS→HTTP
/// downgrade; `RSSService`'s `FeedAuthDelegate` — added later —
/// re-attached the header unconditionally, and its challenge handler answered a
/// Basic/Digest challenge from *any* host in the chain with the feed's
/// credentials. Every refresh of every password-protected feed went through it.
///
/// The guard is a policy object rather than a copy in each delegate precisely
/// because copying is what produced the gap: a third delegate is otherwise one
/// more chance to forget. `ATS is disabled app-wide (`NSAllowsArbitraryLoads`)
/// so the downgrade case is reachable, not theoretical.
final class RedirectAuthPolicyTests: XCTestCase {

    private func url(_ s: String) -> URL { URL(string: s)! }

    // MARK: - Host parity

    func test_allowsAuthHeader_whenHostIsUnchanged() {
        XCTAssertTrue(RedirectAuthPolicy.allowsAuthHeader(
            from: url("https://feeds.example.com/show.xml"),
            to: url("https://feeds.example.com/show/latest.xml")))
    }

    func test_deniesAuthHeader_whenRedirectedToADifferentHost() {
        XCTAssertFalse(RedirectAuthPolicy.allowsAuthHeader(
            from: url("https://feeds.example.com/show.xml"),
            to: url("https://cdn.tracker.net/show.xml")),
            "Credentials must not follow a redirect to a host the user never authenticated to")
    }

    /// EDGE: a subdomain is a different host. Cookie-style domain matching would
    /// hand the credential to anything under the registrable domain.
    func test_deniesAuthHeader_forASubdomainOfTheOriginalHost() {
        XCTAssertFalse(RedirectAuthPolicy.allowsAuthHeader(
            from: url("https://example.com/show.xml"),
            to: url("https://evil.example.com/show.xml")))
    }

    /// EDGE: host comparison is case-insensitive per RFC 3986, so an equivalent
    /// host must not be treated as a different one — that would break real feeds.
    func test_allowsAuthHeader_whenHostDiffersOnlyByCase() {
        XCTAssertTrue(RedirectAuthPolicy.allowsAuthHeader(
            from: url("https://Feeds.Example.com/show.xml"),
            to: url("https://feeds.example.com/show.xml")))
    }

    // MARK: - sameHost

    func test_sameHost_table() {
        let rows: [(String?, String?, Bool)] = [
            ("https://feeds.example.com/f.xml", "https://feeds.example.com/a.mp3", true),
            ("https://Feeds.Example.com/f.xml", "http://feeds.example.com:8080/a.mp3", true),
            ("https://example.com/f.xml", "https://media.example.com/a.mp3", false),
            ("https://example.com/f.xml", "https://evil-example.com/a.mp3", false),
            (nil, "https://example.com/a.mp3", false),
            ("https://example.com/f.xml", nil, false),
            ("file:///tmp/f.xml", "file:///tmp/a.mp3", false),   // no hosts: never a match
            ("http://:8080/f.xml", "http://:8080/a.mp3", false), // two empty hosts: never a match
        ]
        for (a, b, expected) in rows {
            XCTAssertEqual(RedirectAuthPolicy.sameHost(a.flatMap(URL.init(string:)), b.flatMap(URL.init(string:))),
                           expected, "\(a ?? "nil") vs \(b ?? "nil")")
        }
    }

    // MARK: - Transport downgrade

    func test_deniesAuthHeader_onHttpsToHttpDowngrade_evenOnTheSameHost() {
        XCTAssertFalse(RedirectAuthPolicy.allowsAuthHeader(
            from: url("https://feeds.example.com/show.xml"),
            to: url("http://feeds.example.com/show.xml")),
            "A downgrade puts the credential on the wire in cleartext")
    }

    /// An http→http feed is already cleartext by the user's own choice (the app
    /// permits plain-HTTP feeds for self-hosted servers). Refusing here would
    /// break those feeds without protecting anything new.
    func test_allowsAuthHeader_onHttpToHttp_sameHost() {
        XCTAssertTrue(RedirectAuthPolicy.allowsAuthHeader(
            from: url("http://nas.local/show.xml"),
            to: url("http://nas.local/show/latest.xml")))
    }

    func test_allowsAuthHeader_onHttpToHttpsUpgrade() {
        XCTAssertTrue(RedirectAuthPolicy.allowsAuthHeader(
            from: url("http://feeds.example.com/show.xml"),
            to: url("https://feeds.example.com/show.xml")),
            "An upgrade is strictly safer — this is the common HTTP→HTTPS feed redirect")
    }

    // MARK: - Missing inputs

    /// Fail closed: an absent or unparseable URL must deny, never default to
    /// sending the credential.
    func test_deniesAuthHeader_whenEitherURLIsMissing() {
        XCTAssertFalse(RedirectAuthPolicy.allowsAuthHeader(from: nil, to: url("https://a.example.com")))
        XCTAssertFalse(RedirectAuthPolicy.allowsAuthHeader(from: url("https://a.example.com"), to: nil))
        XCTAssertFalse(RedirectAuthPolicy.allowsAuthHeader(from: nil, to: nil))
    }

    /// EDGE: a URL with no host (e.g. a `data:` or malformed target) must deny
    /// rather than compare two nils and call them equal.
    func test_deniesAuthHeader_whenAHostIsAbsent() {
        XCTAssertFalse(RedirectAuthPolicy.allowsAuthHeader(
            from: url("https://feeds.example.com/show.xml"),
            to: url("data:text/xml,<rss/>")))
        XCTAssertFalse(RedirectAuthPolicy.allowsAuthHeader(
            from: url("data:text/xml,<rss/>"),
            to: url("data:text/xml,<rss/>")),
            "Two absent hosts are not a match — that would be nil == nil passing as parity")
    }

    // MARK: - Auth challenges

    /// The challenge handler is the second way credentials escape: a redirect
    /// chain ending at a foreign host that issues a 401 would otherwise be
    /// answered with the feed's username and password.
    func test_allowsCredentials_onlyForTheOriginallyAuthenticatedHost() {
        XCTAssertTrue(RedirectAuthPolicy.allowsCredentials(
            forChallengeHost: "feeds.example.com", challengeProtocol: "https",
            originalURL: url("https://feeds.example.com/show.xml")))

        XCTAssertFalse(RedirectAuthPolicy.allowsCredentials(
            forChallengeHost: "cdn.tracker.net", challengeProtocol: "https",
            originalURL: url("https://feeds.example.com/show.xml")),
            "A 401 from a redirected-to host must not be answered with the feed's credentials")
    }

    func test_deniesCredentials_whenTheOriginalURLIsMissing() {
        XCTAssertFalse(RedirectAuthPolicy.allowsCredentials(
            forChallengeHost: "feeds.example.com", challengeProtocol: "https", originalURL: nil))
    }

    func test_challengeCredentials_refusedAfterAnHttpsToHttpDowngrade_table() {
        let cases: [(original: String, challengeProtocol: String?, allowed: Bool)] = [
            ("https://feeds.example.com/show.xml", "http", false),
            ("https://feeds.example.com/show.xml", nil, false),
            ("https://feeds.example.com/show.xml", "https", true),
            ("http://feeds.example.com/show.xml", "http", true),
            ("http://feeds.example.com/show.xml", "https", true),
        ]
        for c in cases {
            XCTAssertEqual(RedirectAuthPolicy.allowsCredentials(forChallengeHost: "feeds.example.com",
                                                                challengeProtocol: c.challengeProtocol,
                                                                originalURL: url(c.original)),
                           c.allowed, "\(c.original) challenged over \(c.challengeProtocol ?? "nil")")
        }
    }

    func test_allowsCredentials_whenChallengeHostDiffersOnlyByCase() {
        XCTAssertTrue(RedirectAuthPolicy.allowsCredentials(
            forChallengeHost: "Feeds.Example.COM", challengeProtocol: "https",
            originalURL: url("https://feeds.example.com/show.xml")))
    }

    // MARK: - Deny branches drop the header

    func test_redirectDenyBranches_removeAuthorizationFromTheForwardedRequest() {
        let original = url("https://feeds.example.com/show.xml")
        let task = URLSession.shared.dataTask(with: original)   // never resumed: only its originalRequest is read
        defer { task.cancel() }
        // swiftlint:disable:next force_unwrapping
        let response = HTTPURLResponse(url: original, statusCode: 302, httpVersion: nil, headerFields: nil)!
        for target in ["https://cdn.tracker.net/show.xml", "http://feeds.example.com/show.xml"] {
            var newRequest = URLRequest(url: url(target))
            newRequest.setValue("Basic dTpw", forHTTPHeaderField: "Authorization")
            var fromFeed: URLRequest?
            FeedAuthDelegate(authHeader: "Basic dTpw").urlSession(.shared, task: task,
                willPerformHTTPRedirection: response, newRequest: newRequest) { fromFeed = $0 }
            var fromResolver: URLRequest?
            RedirectTracker(authHeader: "Basic dTpw").urlSession(.shared, task: task,
                willPerformHTTPRedirection: response, newRequest: newRequest) { fromResolver = $0 }
            XCTAssertNotNil(fromFeed?.url); XCTAssertNotNil(fromResolver?.url)
            XCTAssertNil(fromFeed?.value(forHTTPHeaderField: "Authorization"), "FeedAuthDelegate → \(target)")
            XCTAssertNil(fromResolver?.value(forHTTPHeaderField: "Authorization"), "RedirectTracker → \(target)")
        }
    }
}
