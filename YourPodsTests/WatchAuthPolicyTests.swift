import XCTest
import os
@testable import YourPods

/// How a Watch download answers an auth challenge with a copied feed login, and how a failed download is
/// classified for the listener.
final class WatchAuthPolicyTests: XCTestCase {

    // MARK: - Challenge answers

    func test_challengeAnswer_table() throws {
        let https = try XCTUnwrap(URL(string: "https://feeds.example.com/ep.mp3"))
        let http = try XCTUnwrap(URL(string: "http://feeds.example.com/ep.mp3"))
        let basic = NSURLAuthenticationMethodHTTPBasic
        let digest = NSURLAuthenticationMethodHTTPDigest

        // name, method, host, protocol, originalURL, previousFailureCount, failed login, hasCredential, expected
        let rows: [(String, String, String, String?, URL?, Int, WatchAuthPolicy.FailedLogin, Bool,
                    WatchAuthPolicy.ChallengeAnswer)] = [
            ("Basic from the enclosure's host", basic, "feeds.example.com", "https", https, 0, .unknown, true, .useCredential),
            ("Digest from the enclosure's host", digest, "feeds.example.com", "https", https, 0, .unknown, true, .useCredential),
            ("a plain-http feed's own host", basic, "feeds.example.com", "http", http, 0, .unknown, true, .useCredential),
            ("a host differing only in case", basic, "Feeds.Example.COM", "https", https, 0, .unknown, true, .useCredential),
            ("ServerTrust is not a login challenge", NSURLAuthenticationMethodServerTrust,
             "feeds.example.com", "https", https, 0, .unknown, true, .defaultHandling),
            ("a foreign host (a CDN the enclosure redirected to)", basic, "cdn.other.net", "https", https, 0, .unknown,
             true, .defaultHandling),
            ("a subdomain is a different host", basic, "evil.feeds.example.com", "https", https, 0, .unknown, true,
             .defaultHandling),
            ("an https original challenged over http", basic, "feeds.example.com", "http", https, 0, .unknown, true,
             .defaultHandling),
            ("an https original challenged over an unknown protocol", basic, "feeds.example.com", nil, https, 0, .unknown,
             true, .defaultHandling),
            ("the host refused the Watch's current login", basic, "feeds.example.com", "https", https, 1, .current, true,
             .rejectLogin),
            // URLSession may present a login it cached for the session (an older password, or another feed's login on
            // the same host) before asking. Its refusal says nothing about the current login, which is then offered.
            ("an older cached login failed: the current one is offered", basic, "feeds.example.com", "https", https, 1,
             .other, true, .useCredential),
            ("then the current login failed too", basic, "feeds.example.com", "https", https, 2, .current, true,
             .rejectLogin),
            ("EDGE: a repeat challenge naming no failed login fails closed", basic, "feeds.example.com", "https", https,
             1, .unknown, true, .rejectLogin),
            ("EDGE: an older login failed, but to a foreign host", basic, "cdn.other.net", "https", https, 1, .other, true,
             .defaultHandling),
            ("EDGE: a first challenge ignores a proposed login", basic, "feeds.example.com", "https", https, 0, .current,
             true, .useCredential),
            ("EDGE: no login on the Watch", basic, "feeds.example.com", "https", https, 0, .unknown, false, .defaultHandling),
            ("EDGE: no login, repeat challenge", basic, "feeds.example.com", "https", https, 1, .other, false,
             .defaultHandling),
            ("EDGE: no original URL", basic, "feeds.example.com", "https", nil, 0, .unknown, true, .defaultHandling),
        ]
        for (name, method, host, challengeProtocol, originalURL, failures, failedLogin, hasCredential, expected) in rows {
            XCTAssertEqual(WatchAuthPolicy.answer(method: method, host: host, challengeProtocol: challengeProtocol,
                                                  originalURL: originalURL, previousFailureCount: failures,
                                                  failedLogin: failedLogin, hasCredential: hasCredential),
                           expected, name)
        }
    }

    /// Which login a repeat challenge says failed. Only the Watch's current user and password together are the
    /// current login; a challenge that names no login is unknown, which `answer` reads as the current one.
    func test_failedLogin_table() {
        let current = WatchWireFormat.FeedCredential(feedUrl: "https://feeds.example.com/feed.xml",
                                                     username: "listener", password: "new")
        let rows: [(name: String, user: String?, password: String?, current: WatchWireFormat.FeedCredential?,
                    expected: WatchAuthPolicy.FailedLogin)] = [
            ("the current user and password", "listener", "new", current, .current),
            ("the old password", "listener", "old", current, .other),
            ("another feed's login on the same host", "someone", "new", current, .other),
            ("a user with no password readable", "listener", nil, current, .other),
            ("no login proposed", nil, nil, current, .unknown),
            ("EDGE: a password with no user", nil, "new", current, .unknown),
            ("EDGE: the Watch holds no login", "listener", "new", nil, .other),
            ("EDGE: neither", nil, nil, nil, .unknown),
        ]
        for row in rows {
            XCTAssertEqual(WatchAuthPolicy.failedLogin(proposedUser: row.user, proposedPassword: row.password,
                                                       current: row.current),
                           row.expected, row.name)
        }
    }

    // MARK: - Failure classification (Review Focus 3)

    func test_failureClassification_table() {
        // name, httpStatus, errorCode, hadCredential, expected
        let rows: [(String, Int?, URLError.Code?, Bool, WatchAuthPolicy.DownloadFailure)] = [
            ("401 with no login on the Watch", 401, nil, false, .needsPhone),
            ("403 with no login on the Watch", 403, nil, false, .needsPhone),
            ("401 with a login: the host rejected it", 401, nil, true, .failed),
            ("403 with a login", 403, nil, true, .failed),
            ("a cancelled login challenge", nil, .userCancelledAuthentication, true, .failed),
            ("404 is not about a login", 404, nil, false, .failed),
            ("a timeout", nil, .timedOut, false, .failed),
            ("EDGE: no status and no error code", nil, nil, false, .failed),
        ]
        for (name, status, code, hadCredential, expected) in rows {
            XCTAssertEqual(WatchAuthPolicy.failure(httpStatus: status, errorCode: code, hadCredential: hadCredential),
                           expected, name)
        }
    }

    // MARK: - Streaming headers

    private let login = WatchWireFormat.FeedCredential(feedUrl: "https://feeds.example.com/feed.xml",
                                                       username: "listener", password: "s3cret")

    /// The header rides on the stream only to where `RedirectAuthPolicy` lets it follow the resolved chain: a stream's
    /// tracking hops cross hosts by design, and handing them the login was the August 2026 bug.
    func test_streamingHeaders_table() throws {
        let header = ["Authorization": login.basicAuthHeader]
        let https = try XCTUnwrap(URL(string: "https://feeds.example.com/ep.mp3"))
        let http = try XCTUnwrap(URL(string: "http://feeds.example.com/ep.mp3"))

        // name, credential, requested, resolved, expected
        let rows: [(String, WatchWireFormat.FeedCredential?, URL?, URL?, [String: String]?)] = [
            ("same host", login, https, URL(string: "https://feeds.example.com/media/ep.mp3?token=1"), header),
            ("cross host (a tracking hop or a CDN)", login, https, URL(string: "https://cdn.other.net/ep.mp3"), nil),
            ("https → http on the same host", login, https, http, nil),
            ("http → https on the same host", login, http, https, header),
            ("no login on the Watch", nil, https, https, nil),
            ("resolved with no redirect: the chain ends where it started", login, https, https, header),
            ("EDGE: a subdomain is a different host", login, https, URL(string: "https://evil.feeds.example.com/ep.mp3"),
             nil),
            ("unresolved: the resolve failed, timed out or was skipped", login, https, nil, nil),
        ]
        for (name, credential, requested, resolved, expected) in rows {
            XCTAssertEqual(WatchAuthPolicy.streamingHeaders(credential: credential, requested: requested,
                                                            resolved: resolved),
                           expected, name)
        }
    }

    // MARK: - The feed check's task delegate

    /// Each row's redirect already carries a stale header where it matters, so a delegate that passes the request
    /// through unchanged fails: the strip must be explicit, never left to CFNetwork.
    func test_feedAuthDelegate_redirectKeepsHeaderOnlyOnSameHost_table() throws {
        let delegate = WatchFeedAuthDelegate(credential: login)
        let feed = try XCTUnwrap(URL(string: "https://feeds.example.com/feed.xml"))
        let task = URLSession.shared.dataTask(with: feed)  // never resumed: only its originalRequest is read
        defer { task.cancel() }
        let response = try XCTUnwrap(HTTPURLResponse(url: feed, statusCode: 302, httpVersion: "HTTP/1.1",
                                                     headerFields: nil))

        // name, redirect target, header the redirected request already carries, expected header
        let rows: [(String, String, String?, String?)] = [
            ("same host, header dropped on the way: re-attached", "https://feeds.example.com/v2/feed.xml", nil,
             login.basicAuthHeader),
            ("same host, stale header: replaced with the login", "https://feeds.example.com/v2/feed.xml",
             "Basic stale", login.basicAuthHeader),
            ("a host differing only in case", "https://Feeds.Example.COM/feed.xml", nil, login.basicAuthHeader),
            ("cross host: stripped", "https://cdn.other.net/feed.xml", "Basic stale", nil),
            ("https → http on the same host: stripped", "http://feeds.example.com/feed.xml", "Basic stale", nil),
            ("a subdomain is a different host: stripped", "https://evil.feeds.example.com/feed.xml", "Basic stale",
             nil),
        ]
        for (name, target, carried, expected) in rows {
            var newRequest = URLRequest(url: try XCTUnwrap(URL(string: target), name))
            newRequest.setValue(carried, forHTTPHeaderField: "Authorization")
            let delivered = OSAllocatedUnfairLock<URLRequest?>(initialState: nil)
            delegate.urlSession(URLSession.shared, task: task, willPerformHTTPRedirection: response,
                                newRequest: newRequest) { request in delivered.withLock { $0 = request } }
            let request = try XCTUnwrap(delivered.withLock { $0 }, "\(name): the redirect must be followed, not cancelled")
            XCTAssertEqual(request.url, newRequest.url, name)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), expected, name)
        }
    }

    func test_feedAuthDelegate_answersChallengesThroughThePolicy_table() throws {
        let delegate = WatchFeedAuthDelegate(credential: login)
        let task = URLSession.shared.dataTask(with: try XCTUnwrap(URL(string: "https://feeds.example.com/feed.xml")))
        defer { task.cancel() }
        let basic = NSURLAuthenticationMethodHTTPBasic

        let older = URLCredential(user: login.username, password: "older", persistence: .forSession)
        let same = URLCredential(user: login.username, password: login.password, persistence: .forSession)

        // name, method, host, protocol, previousFailureCount, the failed login, expected disposition, answered with it
        let rows: [(String, String, String, String, Int, URLCredential?, URLSession.AuthChallengeDisposition, Bool)] = [
            ("Basic from the feed host", basic, "feeds.example.com", "https", 0, nil, .useCredential, true),
            ("Digest from the feed host", NSURLAuthenticationMethodHTTPDigest, "feeds.example.com", "https", 0, nil,
             .useCredential, true),
            ("a foreign host the feed redirected to", basic, "cdn.other.net", "https", 0, nil, .performDefaultHandling,
             false),
            ("the https feed challenged over http", basic, "feeds.example.com", "http", 0, nil, .performDefaultHandling,
             false),
            ("the host refused the login: default handling, never a cancel (spike E)", basic, "feeds.example.com",
             "https", 1, same, .performDefaultHandling, false),
            ("EDGE: a repeat challenge naming no login fails closed", basic, "feeds.example.com", "https", 1, nil,
             .performDefaultHandling, false),
            ("an older login failed: the current one is offered", basic, "feeds.example.com", "https", 1, older,
             .useCredential, true),
            ("server trust is not a login challenge", NSURLAuthenticationMethodServerTrust, "feeds.example.com",
             "https", 0, nil, .performDefaultHandling, false),
        ]
        for (name, method, host, challengeProtocol, failures, proposed, expected, answeredWithLogin) in rows {
            let space = URLProtectionSpace(host: host, port: 443, protocol: challengeProtocol, realm: "feed",
                                           authenticationMethod: method)
            let challenge = URLAuthenticationChallenge(protectionSpace: space, proposedCredential: proposed,
                                                       previousFailureCount: failures, failureResponse: nil, error: nil,
                                                       sender: NoopChallengeSender())
            let answer = OSAllocatedUnfairLock<(URLSession.AuthChallengeDisposition, String?, String?,
                                                URLCredential.Persistence?)?>(initialState: nil)
            delegate.urlSession(URLSession.shared, task: task, didReceive: challenge) { disposition, credential in
                answer.withLock { $0 = (disposition, credential?.user, credential?.password, credential?.persistence) }
            }
            let (disposition, user, password, persistence) = try XCTUnwrap(answer.withLock { $0 }, "\(name): no answer")
            XCTAssertEqual(disposition, expected, name)
            XCTAssertEqual(user, answeredWithLogin ? login.username : nil, name)
            XCTAssertEqual(password, answeredWithLogin ? login.password : nil, name)
            // `.none`, so URLSession.shared's credential storage never keeps the login past this request, nor past
            // Sync to Apple Watch being turned off.
            XCTAssertEqual(persistence, answeredWithLogin ? URLCredential.Persistence.none : nil,
                           "\(name): a feed check's login is never stored")
        }
    }
}

/// A challenge's sender, which the delegate under test never calls: it answers through the completion handler.
private final class NoopChallengeSender: NSObject, URLAuthenticationChallengeSender {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
}
