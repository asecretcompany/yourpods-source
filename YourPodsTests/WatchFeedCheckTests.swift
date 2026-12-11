import XCTest
@testable import YourPods

/// What a Watch feed check may fetch, what an HTTP status means for it, and when its reader has
/// read enough. The network part (`WatchFeedFetcher`) is Watch-only; everything it decides is here.
final class WatchFeedCheckTests: XCTestCase {

    /// `textOnly` items without audio, then `playable` items with audio, numbered from 1.
    private func feedBody(playable: Int, textOnly: Int = 0) -> Data {
        var body = #"<?xml version="1.0" encoding="UTF-8"?><rss version="2.0"><channel><title>Show</title>"#
        for n in 0..<textOnly {
            body += "<item><title>Text \(n)</title><guid>text\(n)</guid></item>"
        }
        if playable > 0 {
            for n in 1...playable {
                body += "<item><title>E\(n)</title><guid>g\(n)</guid>"
                    + "<enclosure url=\"https://example.com/\(n).mp3\" type=\"audio/mpeg\"/></item>"
            }
        }
        return Data((body + "</channel></rss>").utf8)
    }

    /// Hands `body` to a reader in `size`-byte chunks, as the fetcher does.
    private func read(_ body: Data, chunk size: Int) -> (outcome: WatchFeedCheck.Outcome, consumed: Int) {
        var reader = WatchFeedCheck.Reader()
        var offset = 0
        while offset < body.count {
            let end = min(offset + size, body.count)
            let step = reader.consume(body.subdata(in: offset..<end))
            offset = end
            if case .done(let outcome) = step { return (outcome, offset) }
        }
        return (reader.finish(), offset)
    }

    // MARK: - What may be fetched

    func test_fetchableURL_acceptsHTTPAndHTTPS() {
        let cases: [(raw: String, expected: String?)] = [
            ("https://example.com/feed.xml", "https://example.com/feed.xml"),
            ("HTTPS://Example.com/feed", "HTTPS://Example.com/feed"),
            (" https://example.com/feed \n", "https://example.com/feed"),
            ("example.com/feed.xml", "https://example.com/feed.xml"),
            ("https://example.com/feed/", "https://example.com/feed"),
            ("http://example.com/feed.xml", "http://example.com/feed.xml"),
            ("feed://example.com/feed.xml", nil),
            ("ftp://example.com/feed", nil),
            ("https://user:pw@example.com/feed", nil),
            ("http://user:pw@example.com/feed", nil),
            ("https://", nil),
            ("http://", nil),
            ("", nil),
            ("not a url", nil),
        ]
        for c in cases {
            XCTAssertEqual(WatchFeedCheck.fetchableURL(c.raw)?.absoluteString, c.expected, "'\(c.raw)'")
        }
    }

    /// A 401 or 403 means the iPhone can read the feed only when the Watch sent no login. A
    /// login the host refused is a failed check: the iPhone holds the same login (as for downloads).
    func test_outcomeForStatus() {
        let cases: [(status: Int, hadCredential: Bool, expected: WatchFeedCheck.Outcome?)] = [
            (200, false, nil), (203, false, nil),
            (401, false, .needsPhone), (403, false, .needsPhone),
            (404, false, .failed), (410, false, .failed), (429, false, .failed), (500, false, .failed), (503, false, .failed),
            (200, true, nil),
            (401, true, .failed), (403, true, .failed),
            (404, true, .failed),
        ]
        for c in cases {
            XCTAssertEqual(WatchFeedCheck.outcome(forStatus: c.status, hadCredential: c.hadCredential), c.expected,
                           "HTTP \(c.status), login sent: \(c.hadCredential)")
        }
    }

    /// EDGE: an App Transport Security refusal means the iPhone may still read the feed, so the check
    /// says so. The Watch now carries the iPhone's exception, so it is not expected.
    func test_outcomeForError() {
        let cases: [(name: String, error: Error, expected: WatchFeedCheck.Outcome)] = [
            ("redirect to http, refused by ATS", URLError(.appTransportSecurityRequiresSecureConnection), .needsPhone),
            ("idle timeout", URLError(.timedOut), .failed),
            ("offline", URLError(.notConnectedToInternet), .failed),
            ("transfer cancelled", URLError(.cancelled), .failed),
            ("task cancelled", CancellationError(), .failed),
        ]
        for c in cases {
            XCTAssertEqual(WatchFeedCheck.outcome(forError: c.error), c.expected, c.name)
        }
    }

    // MARK: - When an empty episode screen offers a check

    /// Check Feed only where the iPhone did not answer. A started check keeps its row, so its
    /// result is never hidden behind "Loading episodes..." when the iPhone comes back into reach
    /// without answering. Once the iPhone has answered, never, whatever stale flags remain.
    func test_showsCheckRow_onlyWhereTheIPhoneDidNotAnswer() {
        let cases: [(name: String, replyArrived: Bool, requestFailed: Bool, reachable: Bool,
                     checkStarted: Bool, expected: Bool)] = [
            ("waiting on a reachable iPhone", false, false, true, false, false),
            ("iPhone out of reach", false, false, false, false, true),
            ("iPhone's request failed", false, true, true, false, true),
            ("check started, iPhone back in reach without answering", false, false, true, true, true),
            ("iPhone answered with an empty list", true, false, true, false, false),
            ("iPhone answered empty, now out of reach", true, false, false, false, false),
            ("iPhone answered empty, stale failure flag", true, true, false, false, false),
            ("iPhone answered empty, stale check state", true, false, false, true, false),
        ]
        for c in cases {
            XCTAssertEqual(WatchFeedCheck.showsCheckRow(replyArrived: c.replyArrived,
                                                        requestFailed: c.requestFailed,
                                                        phoneReachable: c.reachable,
                                                        checkStarted: c.checkStarted),
                           c.expected, c.name)
        }
    }

    // MARK: - Reading

    func test_reader_stopsOnceThreePlayableEpisodesAreIn() {
        let body = feedBody(playable: 20)
        let result = read(body, chunk: 256)
        guard case .episodes(let items) = result.outcome else {
            return XCTFail("expected episodes, got \(result.outcome)")
        }
        XCTAssertEqual(items.map(\.guid), ["g1", "g2", "g3"])
        XCTAssertLessThan(result.consumed, body.count, "the rest of the feed is never read")
    }

    /// An oldest-first feed's first three are its oldest, so the reader reads the whole body and shows the newest three.
    func test_reader_oldestFirstFeed_readsToTheEnd_andShowsTheNewest() {
        var text = #"<?xml version="1.0" encoding="UTF-8"?><rss version="2.0"><channel><title>Show</title>"#
        for n in 1...20 {
            text += "<item><title>E\(n)</title><guid>g\(n)</guid>"
                + "<pubDate>\(String(format: "%02d", n)) Oct 2026 10:00:00 GMT</pubDate>"
                + "<enclosure url=\"https://example.com/\(n).mp3\" type=\"audio/mpeg\"/></item>"
        }
        let body = Data((text + "</channel></rss>").utf8)
        let result = read(body, chunk: 256)
        guard case .episodes(let items) = result.outcome else {
            return XCTFail("expected episodes, got \(result.outcome)")
        }
        XCTAssertEqual(items.map(\.guid), ["g20", "g19", "g18"])
        XCTAssertEqual(result.consumed, body.count, "the whole body")
    }

    func test_reader_readsPastItemsWithoutAudio() {
        let result = read(feedBody(playable: 3, textOnly: 5), chunk: 128)
        guard case .episodes(let items) = result.outcome else {
            return XCTFail("expected episodes, got \(result.outcome)")
        }
        XCTAssertEqual(items.map(\.guid), ["g1", "g2", "g3"])
    }

    func test_reader_finish_usesWhatTheBodyHad() {
        let two = read(feedBody(playable: 2), chunk: 4096).outcome
        guard case .episodes(let items) = two else {
            return XCTFail("expected episodes, got \(two)")
        }
        XCTAssertEqual(items.map(\.guid), ["g1", "g2"])
        XCTAssertEqual(read(feedBody(playable: 0, textOnly: 2), chunk: 4096).outcome, .noneFound,
                       "a feed with nothing playable at its head")

        // The 30 s cap: what was read is a feed, but nothing playable yet.
        var timedOut = WatchFeedCheck.Reader()
        XCTAssertEqual(timedOut.consume(feedBody(playable: 0, textOnly: 2)), .needMore)
        XCTAssertEqual(timedOut.finish(capped: true), .failed, "past a cap with nothing playable")
        var timedOutWithTwo = WatchFeedCheck.Reader()
        _ = timedOutWithTwo.consume(feedBody(playable: 2))
        guard case .episodes(let partial) = timedOutWithTwo.finish(capped: true) else {
            return XCTFail("a capped read keeps the episodes it has")
        }
        XCTAssertEqual(partial.map(\.guid), ["g1", "g2"])
    }

    /// EDGE: A captive Wi-Fi portal answers 200 with a sign-in page. That is a failure to reach the feed,
    /// not a feed without episodes.
    func test_reader_htmlPage_isAFailure_notAnEmptyFeed() {
        let page = Data("<!DOCTYPE html><html><head><title>Wi-Fi</title></head><body><form>Sign in</form></body></html>".utf8)
        XCTAssertEqual(read(page, chunk: 4096).outcome, .failed)
    }

    /// EDGE: a feed with an XML error before its first playable episode could not be read. That is
    /// a failed check, not a feed without episodes (a parse failure is Couldn't Check Feed).
    func test_reader_feedThatDoesNotParse_isAFailure_notAnEmptyFeed() {
        let body = Data((#"<?xml version="1.0" encoding="UTF-8"?><rss version="2.0"><channel><title>Show</title>"#
            + "<item><title>E1</wrong><guid>g1</guid>"
            + "<enclosure url=\"https://example.com/1.mp3\" type=\"audio/mpeg\"/></item></channel></rss>").utf8)
        XCTAssertEqual(read(body, chunk: 4096).outcome, .failed)
    }

    /// EDGE: A feed whose first playable episode lies past 512 KB stops at the cap instead of reading on,
    /// and the check fails.
    func test_reader_stopsAtTheByteCap() {
        var body = Data(#"<?xml version="1.0" encoding="UTF-8"?><rss version="2.0"><channel><title>Show</title><description>"#.utf8)
        body.append(Data(String(repeating: "x", count: WatchFeedCheck.maxBytes).utf8))
        body.append(Data(("</description><item><title>E1</title><guid>g1</guid>"
            + "<enclosure url=\"https://example.com/1.mp3\" type=\"audio/mpeg\"/></item></channel></rss>").utf8))
        let result = read(body, chunk: 16 * 1024)
        XCTAssertEqual(result.outcome, .failed, "past the cap with nothing playable is a failed check")
        XCTAssertLessThan(result.consumed, body.count)

        // One oversized chunk: the reader keeps only the first 512 KB, so the third episode, which
        // closes past the cap, is never seen.
        var big = Data(#"<?xml version="1.0" encoding="UTF-8"?><rss version="2.0"><channel><title>Show</title>"#.utf8)
        for n in 1...2 {
            big.append(Data(("<item><title>E\(n)</title><guid>g\(n)</guid>"
                + "<enclosure url=\"https://example.com/\(n).mp3\" type=\"audio/mpeg\"/></item>").utf8))
        }
        big.append(Data("<item><title>E3</title><guid>g3</guid><description>".utf8))
        big.append(Data(String(repeating: "x", count: WatchFeedCheck.maxBytes).utf8))
        big.append(Data(("</description><enclosure url=\"https://example.com/3.mp3\" type=\"audio/mpeg\"/>"
            + "</item></channel></rss>").utf8))
        let capped = read(big, chunk: big.count).outcome
        guard case .episodes(let kept) = capped else { return XCTFail("expected episodes, got \(capped)") }
        XCTAssertEqual(kept.map(\.guid), ["g1", "g2"], "nothing past 512 KB is read")
    }

    // MARK: - The episode screen asks the iPhone again

    /// The body of the `{ ... }` that follows `marker` in the episode screen's source, or nil when
    /// the marker is absent. Watch-target views cannot be loaded here, so the wiring is read as text.
    private func episodeScreenClosure(after marker: String) -> String? {
        var url = URL(fileURLWithPath: #filePath)
        url.deleteLastPathComponent()   // …/YourPodsTests
        url.deleteLastPathComponent()   // repo root
        url.appendPathComponent("YourPodsWatch/WatchPodcastEpisodesView.swift")
        guard let source = try? String(contentsOf: url, encoding: .utf8),
              let markerRange = source.range(of: marker),
              let open = source[markerRange.upperBound...].firstIndex(of: "{") else { return nil }
        var depth = 0
        var index = open
        while index < source.endIndex {
            if source[index] == "{" { depth += 1 }
            if source[index] == "}" {
                depth -= 1
                if depth == 0 { return String(source[source.index(after: open)..<index]) }
            }
            index = source.index(after: index)
        }
        return nil
    }

    /// "When the phone becomes reachable again the screen asks it, and the phone's list
    /// replaces the three rows." `.onAppear` asks only while the phone is in reach, so a screen
    /// opened out of reach (an empty one waiting on "Loading episodes...", or one showing rows read
    /// from the feed) has to ask when reachability comes back. A feed check fills `libraryEpisodes`,
    /// so "a list exists" does not mean the iPhone answered: the condition needs `feedCheck != nil`.
    /// Only the iPhone request may run there: a check is manual only.
    func test_episodeScreen_asksTheIPhone_whenItComesBackIntoReach() {
        let marker = ".onChange(of: sessionManager.isPhoneReachable)"
        guard let closure = episodeScreenClosure(after: marker) else {
            return XCTFail("WatchPodcastEpisodesView.swift has no \(marker) closure")
        }
        XCTAssertTrue(closure.contains("requestEpisodes(feedUrl:"),
                      "coming into reach must ask the iPhone for the episode list")
        XCTAssertTrue(closure.contains("!replyArrived") && closure.contains("feedCheck != nil"),
                      "ask while the iPhone has not replied: no list yet, or a list a feed check filled")
        XCTAssertFalse(closure.contains("checkFeed("),
                       "a feed check is manual only: reachability must never start one")
    }
}
