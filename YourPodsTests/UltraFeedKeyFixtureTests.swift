import XCTest
@testable import YourPods

/// The Ultra feed key, the episode key and the subject.
///
/// `UltraFeedKey.key(_:)` is a string-only port of the server's feed-key function; the vendored
/// `ultra-feed-keys.json` is its only tie to the server's function, so the table below runs every
/// case and every invalid input of that file. The rows after it are this port's own edge cases, each traced
/// by hand against the server's function.
///
/// This file is compiled into `YourPodsMacTests`, which runs inside the Mac app: it reads, and
/// builds value types and unsaved model objects, and nothing else. `MacHostedTestsReadOnlyGuardTests`
/// rejects the writer tokens it lists, so none appears here, in code or in a comment.
final class UltraFeedKeyFixtureTests: XCTestCase {

    // MARK: - The fixture

    private struct KeyCase {
        let url: String
        let key: String
    }

    private func loadFixture() throws -> (cases: [KeyCase], invalid: [String]) {
        let fixture = try UltraFixtures.object("ultra-feed-keys")
        let rawCases = try XCTUnwrap(fixture["cases"] as? [[String: String]], "ultra-feed-keys.json has no `cases`")
        let cases = try rawCases.map { row in
            KeyCase(url: try XCTUnwrap(row["url"], "a case has no `url`"), key: try XCTUnwrap(row["key"], "a case has no `key`"))
        }
        let invalid = try XCTUnwrap(fixture["invalid"] as? [String], "ultra-feed-keys.json has no `invalid`")
        return (cases, invalid)
    }

    // MARK: - UltraFeedKey.key

    func test_key_matchesTheFixture_forEveryCase_andRejectsEveryInvalidInput() throws {
        let (cases, invalid) = try loadFixture()
        // The Go test guards the same way: a fixture that lost its rows would pass every assertion below.
        XCTAssertGreaterThanOrEqual(cases.count, 23, "the fixture has 23 cases; it has been emptied")
        XCTAssertGreaterThanOrEqual(invalid.count, 7, "the fixture has 7 invalid inputs; it has been emptied")

        for row in cases {
            XCTAssertEqual(UltraFeedKey.key(row.url), row.key, "key(\(row.url.debugDescription))")
        }
        for input in invalid {
            XCTAssertNil(UltraFeedKey.key(input), "key(\(input.debugDescription)) must be nil")
        }
    }

    /// Rows beyond the fixture, each traced by hand against the server's feed-key function: the raw
    /// string trimmed of space, tab, CR and LF, then the regexp
    /// `(?i)^(https?)://([^/?#]*)([^?#]*)(\?[^#]*)?`, userinfo up to the LAST `@` of the authority, a port
    /// dropped only when empty or the scheme's default, every trailing `/` of the path dropped, a bare `?`
    /// dropped, the fragment dropped.
    func test_EDGE_key_followsTheGoFunctionBeyondTheFixture() {
        let rows: [(url: String, key: String?, why: String)] = [
            // Swift treats "\r\n" as ONE Character: the trim must work on bytes, not Characters.
            ("\r\nhttps://example.com/feed\r\n", "example.com/feed", "CRLF at both ends"),
            ("\r\n\t https://example.com/feed \t\r\n", "example.com/feed", "mixed edge whitespace"),
            // The feed key's step 1 trims space, tab, CR and LF only.
            ("\u{00A0}https://example.com/feed", nil, "a no-break space is not trimmed, so there is no scheme"),
            ("https://A@b@Example.com/x", "A@b@example.com/x", "userinfo runs to the last @"),
            ("https://example.com/a@b", "example.com/a@b", "an @ in the path is not userinfo"),
            ("https://example.com/feed?u=a@b#x@y", "example.com/feed?u=a@b", "an @ in the query is kept, in the fragment dropped"),
            ("https://user@/feed", nil, "userinfo with an empty host"),
            ("https://example.com:abc/feed", "example.com:abc/feed", "a non-numeric port is kept"),
            ("https://example.com:80/feed", "example.com:80/feed", "80 is only http's default"),
            ("HTTP://EXAMPLE.com:80", "example.com", "http, upper case, default port, no path"),
            ("https://[::1]:/feed", "[::1]/feed", "a bracketed IPv6 host with an empty port"),
            ("https://example.com//", "example.com", "every trailing slash goes"),
            ("https://example.com/feed.xml?x=1/", "example.com/feed.xml?x=1/", "a trailing slash in the query stays"),
            ("https://example.com/feed??", "example.com/feed??", "only a BARE ? is dropped"),
            ("https://example.com?", "example.com", "a bare ? with no path"),
            ("https://example.com/feed?#f", "example.com/feed", "a bare ? before a fragment"),
            ("https://example.com#frag", "example.com", "the authority ends at #"),
            ("https:/example.com/feed", nil, "one slash"),
            ("httpsx://example.com", nil, "not the https scheme"),
            ("http://", nil, "no host"),
            ("https://", nil, "no host"),
        ]
        for row in rows {
            XCTAssertEqual(UltraFeedKey.key(row.url), row.key, "\(row.why): key(\(row.url.debugDescription))")
        }
    }

    // MARK: - UltraFeedKey.wireValue

    /// The feed URL goes on the wire as the app has it, trimmed of space, tab, CR and LF and nothing
    /// else: never the key, never case-folded, never stripped of its port, path slash or fragment.
    func test_wireValue_trimsOnlySpaceTabCRAndLF() {
        let rows: [(input: String, expected: String, why: String)] = [
            ("https://a.example/f?x=1&y=2#f", "https://a.example/f?x=1&y=2#f", "nothing to trim"),
            ("  \t\r\nhttps://a.example/f \r\n", "https://a.example/f", "space, tab, CR, LF at both ends"),
            ("\r\nhttps://a.example/f\r\n", "https://a.example/f", "CRLF is one Character in Swift"),
            ("\u{00A0}https://a.example/f\u{00A0}", "\u{00A0}https://a.example/f\u{00A0}", "a no-break space stays"),
            ("\u{000B}https://a.example/f\u{000C}", "\u{000B}https://a.example/f\u{000C}", "vertical tab and form feed stay"),
            ("https://a.example/a b", "https://a.example/a b", "inner whitespace stays"),
            ("HTTPS://Example.COM:443/Feed/", "HTTPS://Example.COM:443/Feed/", "not the key: no folding, no port or slash drop"),
            ("", "", "empty"),
            (" \t\r\n ", "", "only edge whitespace"),
        ]
        for row in rows {
            XCTAssertEqual(UltraFeedKey.wireValue(row.input), row.expected, row.why)
        }
    }

    // MARK: - UltraEpisodeKey

    func test_episodeKey_tagsKeepAGuidAndAnAudioAddressApart() {
        let guid = UltraEpisodeKey.guid(feedKey: "example.com/feed", guid: "x")
        let audio = UltraEpisodeKey.audio(feedKey: "example.com/feed", url: "x")

        XCTAssertEqual(guid.raw, "example.com/feed\ng\nx")
        XCTAssertEqual(audio.raw, "example.com/feed\na\nx")
        XCTAssertNotEqual(guid, audio, "equal payloads must not collide across the two tags")
        XCTAssertEqual(Set([guid, audio]).count, 2)
    }

    func test_episodeKey_trimsAGuid_butKeepsAnAudioUrlVerbatim() {
        let trimmed = UltraEpisodeKey.guid(feedKey: "f", guid: " \n ep-1 \t")

        XCTAssertEqual(trimmed.raw, "f\ng\nep-1")
        XCTAssertEqual(trimmed, UltraEpisodeKey.guid(feedKey: "f", guid: "ep-1"))
        XCTAssertEqual(UltraEpisodeKey.audio(feedKey: "f", url: " https://cdn.example.com/a.mp3 ").raw,
                       "f\na\n https://cdn.example.com/a.mp3 ", "an audio address is compared as stored")
    }

    func test_episodeKey_isScopedToItsFeed() {
        XCTAssertNotEqual(UltraEpisodeKey.guid(feedKey: "a.example/f", guid: "g"),
                          UltraEpisodeKey.guid(feedKey: "b.example/f", guid: "g"))
    }

    // MARK: - UltraSubject

    func test_subject_isNil_whenThereIsNoFeedKeyOrNoAudioUrl() {
        let audio = "https://cdn.example.com/a.mp3"
        let rows: [(podcastUrl: String?, audioUrl: String?, why: String)] = [
            (nil, audio, "no podcast URL"),
            ("", audio, "an empty podcast URL"),
            ("example.com/feed", audio, "no scheme, so no feed key"),
            ("feed://example.com/feed", audio, "not http or https"),
            ("https://example.com/feed", nil, "no audio URL: the only detectable synthesized-guid case"),
            ("https://example.com/feed", "", "an empty audio URL"),
        ]
        for row in rows {
            XCTAssertNil(UltraSubject(podcastUrl: row.podcastUrl, guid: "g1", audioUrl: row.audioUrl), row.why)
        }
    }

    func test_subject_guid_isTrimmed_andNilWhenEmptyAfterTrimming() {
        let rows: [(guid: String?, expected: String?)] = [
            ("g1", "g1"),
            (" g1 \n", "g1"),
            ("", nil),
            (" \t\n ", nil),
            (nil, nil),
        ]
        for row in rows {
            let subject = UltraSubject(podcastUrl: "https://example.com/feed", guid: row.guid, audioUrl: "https://cdn.example.com/a.mp3")
            XCTAssertEqual(subject?.guid, row.expected, "guid \(String(describing: row.guid))")
        }
    }

    func test_subject_keys_areTheGuidKeyThenTheAudioKey() throws {
        let both = try XCTUnwrap(UltraSubject(podcastUrl: "https://Example.com/feed/", guid: " g1 ", audioUrl: "https://cdn.example.com/a.mp3"))
        XCTAssertEqual(both.keys, [
            .guid(feedKey: "example.com/feed", guid: "g1"),
            .audio(feedKey: "example.com/feed", url: "https://cdn.example.com/a.mp3"),
        ])

        let audioOnly = try XCTUnwrap(UltraSubject(podcastUrl: "https://Example.com/feed/", guid: "  ", audioUrl: "https://cdn.example.com/a.mp3"))
        XCTAssertEqual(audioOnly.keys, [.audio(feedKey: "example.com/feed", url: "https://cdn.example.com/a.mp3")])
    }

    /// `RSSService` sets `guid = audioUrl` for an item with no `<guid>`. The subject keeps both as given (no
    /// equality check), so the client sends the guid beside the enclosure and the server falls back.
    func test_subject_aGuidEqualToTheAudioUrl_isKept_andBothKeysExist() throws {
        let url = "https://cdn.example.com/a.mp3"
        let subject = try XCTUnwrap(UltraSubject(podcastUrl: "https://example.com/feed", guid: url, audioUrl: url))

        XCTAssertEqual(subject.guid, url)
        XCTAssertEqual(subject.audioUrl, url)
        XCTAssertEqual(subject.keys.count, 2)
        XCTAssertEqual(Set(subject.keys).count, 2, "the tags keep the two keys apart")
    }

    func test_subject_keepsThePodcastUrlAsStored_andSendsItTrimmedNotNormalised() throws {
        let stored = "  HTTPS://Example.COM:443/Feed/ \n"
        let subject = try XCTUnwrap(UltraSubject(podcastUrl: stored, guid: "g1", audioUrl: "https://cdn.example.com/a.mp3"))

        XCTAssertEqual(subject.podcastUrl, stored)
        XCTAssertEqual(subject.feedKey, "example.com/Feed")
        XCTAssertEqual(subject.wireFeedUrl, "HTTPS://Example.COM:443/Feed/")
    }

    func test_subject_equalInputs_areEqualAndHashEqual_andAnotherFeedIsNot() throws {
        let audio = "https://cdn.example.com/a.mp3"
        let a = try XCTUnwrap(UltraSubject(podcastUrl: "https://example.com/feed", guid: "g1", audioUrl: audio))
        let b = try XCTUnwrap(UltraSubject(podcastUrl: "https://example.com/feed", guid: " g1 ", audioUrl: audio))
        let other = try XCTUnwrap(UltraSubject(podcastUrl: "https://other.example/feed", guid: "g1", audioUrl: audio))

        XCTAssertEqual(a, b, "the guid is trimmed, so these are the same subject")
        XCTAssertEqual(Set([a, b]).count, 1)
        XCTAssertNotEqual(a, other)
    }

    // MARK: - UltraSubject builders

    func test_subject_fromEpisode_readsThePodcastUrl_theGuidAndTheAudioUrl() throws {
        let podcast = Podcast(url: "https://Feeds.Example.com/show.xml/", title: "Show")
        let episode = Episode(guid: " ep-1 \n", title: "T", audioUrl: "https://cdn.example.com/1.mp3")
        episode.podcast = podcast

        let subject = try XCTUnwrap(UltraSubject(episode: episode))

        XCTAssertEqual(subject.podcastUrl, "https://Feeds.Example.com/show.xml/")
        XCTAssertEqual(subject.feedKey, "feeds.example.com/show.xml")
        XCTAssertEqual(subject.guid, "ep-1")
        XCTAssertEqual(subject.audioUrl, "https://cdn.example.com/1.mp3")
        XCTAssertEqual(subject.wireFeedUrl, "https://Feeds.Example.com/show.xml/")
    }

    func test_subject_fromEpisode_isNil_withoutAPodcastOrWithoutAnAudioUrl() {
        let podcast = Podcast(url: "https://feeds.example.com/show.xml", title: "Show")

        let orphan = Episode(guid: "ep-1", title: "T", audioUrl: "https://cdn.example.com/1.mp3")
        XCTAssertNil(UltraSubject(episode: orphan), "no podcast, no feed URL")

        // `RSSService` gives an item with no enclosure a UUID guid: a missing audio URL is the only way to see it.
        let noAudio = Episode(guid: UUID().uuidString, title: "T")
        noAudio.podcast = podcast
        XCTAssertNil(UltraSubject(episode: noAudio))
    }

    func test_subject_fromEpisode_aSynthesizedGuidEqualToTheAudioUrl_setsBoth() throws {
        let podcast = Podcast(url: "https://feeds.example.com/show.xml", title: "Show")
        let url = "https://cdn.example.com/1.mp3"
        let episode = Episode(guid: url, title: "T", audioUrl: url)
        episode.podcast = podcast

        let subject = try XCTUnwrap(UltraSubject(episode: episode))

        XCTAssertEqual(subject.guid, url)
        XCTAssertEqual(subject.audioUrl, url)
    }

    private func queueItem(id: String = "ep-1", audioUrl: String = "https://cdn.example.com/1.mp3",
                           podcastUrl: String = "https://feeds.example.com/show.xml") -> QueueItem {
        QueueItem(id: id, title: "T", podcastTitle: "Show", audioUrl: audioUrl, artworkUrl: nil,
                  durationSeconds: nil, podcastUrl: podcastUrl, pubDate: nil)
    }

    func test_subject_fromQueueItem_readsThePodcastUrl_theIdAsGuid_andTheAudioUrl() throws {
        let subject = try XCTUnwrap(UltraSubject(queueItem: queueItem(id: " ep-1 ", podcastUrl: "https://Feeds.Example.com/show.xml")))

        XCTAssertEqual(subject.podcastUrl, "https://Feeds.Example.com/show.xml")
        XCTAssertEqual(subject.feedKey, "feeds.example.com/show.xml")
        XCTAssertEqual(subject.guid, "ep-1", "QueueItem.id is the episode guid")
        XCTAssertEqual(subject.audioUrl, "https://cdn.example.com/1.mp3")
    }

    /// `QueueItem.from(episode:)` writes `podcastUrl: episode.podcastUrl ?? ""`, so an item whose episode had
    /// no podcast carries an empty podcast URL: no feed key, no subject.
    func test_subject_fromQueueItem_isNil_whenThePodcastUrlIsEmpty() {
        XCTAssertNil(UltraSubject(queueItem: queueItem(podcastUrl: "")))
    }
}
