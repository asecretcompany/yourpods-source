import XCTest
@testable import YourPods

/// The import feed check and its problem table, against a scripted fetcher.
final class ImportFeedCheckTests: XCTestCase {

    /// Answers by URL. Records every call so the tests can see order and headers.
    actor ScriptedFetcher: ImportFeedFetching {
        enum Answer: Sendable {
            case feed(ParsedPodcast, [ParsedEpisode])
            case notModified
            case failure(any Error)
        }
        private let feeds: [String: Answer]
        private let pages: [String: Data]
        private(set) var calls: [String] = []
        private(set) var authHeaders: [String: String?] = [:]

        private let pageError: (any Error)?

        init(feeds: [String: Answer], pages: [String: Data] = [:], pageError: (any Error)? = nil) {
            self.feeds = feeds
            self.pages = pages
            self.pageError = pageError
        }

        func invalidateValidators(for urls: [String]) async {
            calls.append(contentsOf: urls.map { "invalidate \($0)" })
        }

        func fetchFeed(url feedUrl: String, authHeader: String?) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
            calls.append("feed \(feedUrl)")
            authHeaders[feedUrl] = authHeader
            switch feeds[feedUrl] ?? .failure(RSSError.httpError(404)) {
            case .feed(let podcast, let episodes): return (podcast, episodes)
            case .notModified: return nil
            case .failure(let error): throw error
            }
        }

        func fetchPage(url: String) async throws -> Data {
            calls.append("page \(url)")
            if let pageError { throw pageError }
            guard let page = pages[url] else { throw RSSError.httpError(404) }
            return page
        }
    }

    private let episode = ParsedEpisode(guid: "g1", title: "E1", audioUrl: "https://cdn.example.com/1.mp3")

    private func show(_ title: String = "Show", newFeedUrl: String? = nil) -> ParsedPodcast {
        ParsedPodcast(title: title, newFeedUrl: newFeedUrl)
    }

    func test_aFeed_isInvalidatedThenFetched_andReady() async throws {
        let fetcher = ScriptedFetcher(feeds: ["https://a.example.com/feed": .feed(show(), [episode])])
        let result = await ImportFeedCheck.check(feedURL: "https://a.example.com/feed", credentials: nil, fetcher: fetcher)
        XCTAssertEqual(try result.get().feedURL, "https://a.example.com/feed")
        let calls = await fetcher.calls
        XCTAssertEqual(calls, ["invalidate https://a.example.com/feed", "feed https://a.example.com/feed"])
    }

    func test_failures_mapToTheirProblems() async {
        let url = "https://a.example.com/feed"
        let cases: [(name: String, answer: ScriptedFetcher.Answer, expected: ImportProblem)] = [
            ("401", .failure(RSSError.authRequired), .needsPassword),
            ("404", .failure(RSSError.httpError(404)), .notFound),
            ("500", .failure(RSSError.httpError(500)), .unreachable),
            ("offline", .failure(URLError(.notConnectedToInternet)), .unreachable),
            ("a 304 after invalidating is a dead end", .notModified, .unreachable),
            ("items but no audio", .feed(show(), [ParsedEpisode(guid: "g", title: "Post")]), .notAPodcast),
            ("not a feed and no page to discover", .failure(RSSError.parseFailed("html")), .notAPodcast),
        ]
        for c in cases {
            let result = await ImportFeedCheck.check(feedURL: url, credentials: nil,
                                                     fetcher: ScriptedFetcher(feeds: [url: c.answer]))
            XCTAssertEqual(result.failure, c.expected, c.name)
        }
    }

    func test_zeroItems_isAValidNewShow() async {
        let fetcher = ScriptedFetcher(feeds: ["https://a.example.com/feed": .feed(show(), [])])
        let result = await ImportFeedCheck.check(feedURL: "https://a.example.com/feed", credentials: nil, fetcher: fetcher)
        XCTAssertNil(result.failure)
    }

    func test_credentials_sendTheBasicHeader() async {
        let url = "https://private.example.com/feed"
        let fetcher = ScriptedFetcher(feeds: [url: .feed(show(), [episode])])
        _ = await ImportFeedCheck.check(feedURL: url, credentials: FeedCredentials(username: "alice", password: "pw"), fetcher: fetcher)
        let headers = await fetcher.authHeaders
        XCTAssertEqual(headers[url], .some("Basic YWxpY2U6cHc="))
    }

    func test_aWebPage_isFollowedToTheFeedItNames_withoutCredentials() async throws {
        let page = "https://show.example.com/"
        let feed = "https://show.example.com/feed.xml"
        let html = Data(#"<!doctype html><html><head><link rel="alternate" type="application/rss+xml" href="/feed.xml"></head></html>"#.utf8)
        let fetcher = ScriptedFetcher(feeds: [page: .failure(RSSError.parseFailed("html")), feed: .feed(show(), [episode])],
                                      pages: [page: html])
        let result = await ImportFeedCheck.check(feedURL: page, credentials: FeedCredentials(username: "a", password: "b"), fetcher: fetcher)
        XCTAssertEqual(try result.get().feedURL, feed)
        let headers = await fetcher.authHeaders
        XCTAssertEqual(headers[feed], .some(nil), "credentials typed for a page are never sent to the address it names")
    }

    func test_aMovedFeed_isFollowed_whenTheNewAddressLoads() async throws {
        let old = "https://old.example.com/feed"
        let new = "https://new.example.com/feed"
        let fetcher = ScriptedFetcher(feeds: [old: .feed(show(newFeedUrl: new), [episode]), new: .feed(show("New"), [episode])])
        let result = await ImportFeedCheck.check(feedURL: old, credentials: FeedCredentials(username: "a", password: "b"), fetcher: fetcher)
        let imported = try result.get()
        XCTAssertEqual(imported.feedURL, new)
        XCTAssertEqual(imported.podcast.title, "New")
        let headers = await fetcher.authHeaders
        XCTAssertEqual(headers[new], .some(nil), "credentials go only to the same host")
    }

    func test_aDiscoveredFeed_thatMoves_neverGetsTheCredentialsTypedForThePage() async throws {
        let page = "https://a.example.com/"
        let discovered = "https://b.example.com/f"
        let movedOnB = "https://b.example.com/g"
        let html = Data(#"<!doctype html><html><head><link rel="alternate" type="application/rss+xml" href="https://b.example.com/f"></head></html>"#.utf8)
        let fetcher = ScriptedFetcher(feeds: [page: .failure(RSSError.parseFailed("html")),
                                              discovered: .feed(show(newFeedUrl: movedOnB), [episode]),
                                              movedOnB: .feed(show("Moved"), [episode])],
                                      pages: [page: html])
        let result = await ImportFeedCheck.check(feedURL: page, credentials: FeedCredentials(username: "a", password: "b"), fetcher: fetcher)
        XCTAssertEqual(try result.get().feedURL, movedOnB)
        let headers = await fetcher.authHeaders
        XCTAssertEqual(headers[discovered], .some(nil))
        XCTAssertEqual(headers[movedOnB], .some(nil), "page credentials never reach a feed the page named, or where that feed moved")
    }

    func test_aMovedFeed_sendsCredentialsOnlyWhereARedirectWould() async throws {
        let credentials = FeedCredentials(username: "alice", password: "pw")
        let header = credentials.basicAuthHeader
        let cases: [(name: String, old: String, new: String, expected: String?)] = [
            ("same host, https", "https://h.example.com/a", "https://h.example.com/b", header),
            ("same host, http to https", "http://h.example.com/a", "https://h.example.com/b", header),
            ("same host, https down to http", "https://h.example.com/a", "http://h.example.com/b", nil),
            ("other host", "https://h.example.com/a", "https://x.example.com/b", nil),
        ]
        for c in cases {
            let fetcher = ScriptedFetcher(feeds: [c.old: .feed(show(newFeedUrl: c.new), [episode]), c.new: .feed(show("New"), [episode])])
            let result = await ImportFeedCheck.check(feedURL: c.old, credentials: credentials, fetcher: fetcher)
            XCTAssertEqual(result.success?.feedURL, c.new, c.name)
            let headers = await fetcher.authHeaders
            XCTAssertEqual(headers[c.new], .some(c.expected), c.name)
        }
    }

    func test_cancellation_isNeverReportedAsASuccess() async {
        let old = "https://old.example.com/feed"
        let new = "https://new.example.com/feed"
        let moved = ScriptedFetcher(feeds: [old: .feed(show(newFeedUrl: new), [episode]), new: .failure(CancellationError())])
        let movedResult = await ImportFeedCheck.check(feedURL: old, credentials: nil, fetcher: moved)
        XCTAssertEqual(movedResult.failure, .unreachable, "cancelled while following a move")

        let page = "https://show.example.com/"
        let discovery = ScriptedFetcher(feeds: [page: .failure(RSSError.parseFailed("html"))], pages: [:], pageError: CancellationError())
        let discoveryResult = await ImportFeedCheck.check(feedURL: page, credentials: nil, fetcher: discovery)
        XCTAssertEqual(discoveryResult.failure, .unreachable, "cancelled while reading a page")
    }

    func test_aMovedFeed_keepsTheOriginal_whenTheNewAddressFails_orIsTheSame() async throws {
        let old = "https://old.example.com/feed"
        let cases: [(String, String?)] = [("fails", "https://new.example.com/feed"), ("same", old), ("not http", "ftp://x/feed")]
        for (name, newFeedUrl) in cases {
            let fetcher = ScriptedFetcher(feeds: [old: .feed(show(newFeedUrl: newFeedUrl), [episode])])
            let result = await ImportFeedCheck.check(feedURL: old, credentials: nil, fetcher: fetcher)
            XCTAssertEqual(try result.get().feedURL, old, name)
        }
    }
}

private extension Result {
    var success: Success? {
        if case .success(let value) = self { return value }
        return nil
    }
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
