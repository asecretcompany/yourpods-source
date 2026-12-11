import XCTest
@testable import YourPods

/// Tests for ShareService's content-building logic.
final class ShareServiceTests: XCTestCase {
    
    // MARK: - Share Episode
    
    func test_shareEpisode_usesEpisodeLinkWhenAvailable() {
        let items = ShareService.shareEpisode(
            title: "My Episode",
            podcastTitle: "My Podcast",
            link: "https://example.com/ep1"
        )
        
        XCTAssertFalse(items.isEmpty, "Share items should not be empty")
        
        let text = items.compactMap { $0 as? String }.joined(separator: " ")
        XCTAssertTrue(text.contains("My Episode"), "Share text should contain episode title")
        
        let urls = items.compactMap { $0 as? URL }
        XCTAssertTrue(urls.contains(URL(string: "https://example.com/ep1")!),
                       "Should share the episode link")
    }
    
    func test_shareEpisode_missingAllUrls() {
        let items = ShareService.shareEpisode(
            title: "Orphan Episode",
            podcastTitle: "My Podcast",
            link: nil
        )
        
        // Should still return text content even without URLs
        XCTAssertFalse(items.isEmpty, "Share items should contain at least the text even without URLs")
        let text = items.compactMap { $0 as? String }.joined(separator: " ")
        XCTAssertTrue(text.contains("Orphan Episode"), "Share text should still contain the episode title")
    }
    
    // MARK: - Share Podcast
    
    func test_sharePodcast_usesWebsiteWhenAvailable() {
        let items = ShareService.sharePodcast(
            title: "My Podcast",
            website: "https://mypodcast.com",
            feedUrl: "https://feeds.example.com/mypodcast"
        )
        
        XCTAssertFalse(items.isEmpty, "Share items should not be empty")
        
        let urls = items.compactMap { $0 as? URL }
        XCTAssertTrue(urls.contains(URL(string: "https://mypodcast.com")!),
                       "Should prefer website URL over feed URL")
    }
    
    func test_sharePodcast_fallsBackToFeedUrl() {
        let items = ShareService.sharePodcast(
            title: "My Podcast",
            website: nil,
            feedUrl: "https://feeds.example.com/mypodcast"
        )
        
        XCTAssertFalse(items.isEmpty, "Share items should not be empty")
        
        let urls = items.compactMap { $0 as? URL }
        XCTAssertTrue(urls.contains(URL(string: "https://feeds.example.com/mypodcast")!),
                       "Should fall back to feed URL when website is nil")
    }
    
    // MARK: - Share Position
    
    func test_sharePosition_includesFormattedTimestamp() {
        let items = ShareService.sharePosition(
            episodeTitle: "Deep Dive",
            podcastTitle: "Tech Talk",
            position: 754, // 12:34
            link: "https://example.com/ep1"
        )
        
        XCTAssertFalse(items.isEmpty, "Share items should not be empty")
        
        let text = items.compactMap { $0 as? String }.joined(separator: " ")
        XCTAssertTrue(text.contains("12:34"), "Share text should contain formatted timestamp 12:34")
        XCTAssertTrue(text.contains("Deep Dive"), "Share text should contain episode title")
    }
    
    func test_sharePosition_includesEpisodeLink() {
        let items = ShareService.sharePosition(
            episodeTitle: "Deep Dive",
            podcastTitle: "Tech Talk",
            position: 60,
            link: "https://example.com/ep1"
        )
        
        let urls = items.compactMap { $0 as? URL }
        XCTAssertTrue(urls.contains(URL(string: "https://example.com/ep1")!),
                       "Position share should include episode link URL")
    }

    // MARK: - Share note

    /// The web's `buildNoteShareText` vectors, from the web client's own tests.
    func test_noteShareText_matchesTheWebsLines() {
        let cases: [(name: String, note: String, quote: String?, episode: String, podcast: String, expected: String)] = [
            ("no quote", "Great point about privacy", nil, "Episode 42: Privacy by Design", "Tech Ethics Today",
             "📝 \"Great point about privacy\"\n🎧 Episode 42: Privacy by Design — Tech Ethics Today"),
            ("with a quote", "This is key", "the most important thing is to build trust with your users", "Episode 42", "Tech Ethics",
             "📝 \"This is key\"\n💬 \"the most important thing is to build trust with your users\"\n🎧 Episode 42 — Tech Ethics"),
            ("a multiline note keeps its newline", "Line one\nLine two", nil, "Episode 1", "My Podcast",
             "📝 \"Line one\nLine two\"\n🎧 Episode 1 — My Podcast"),
            ("an empty quote has no 💬 line", "My note", "", "Episode 1", "My Podcast",
             "📝 \"My note\"\n🎧 Episode 1 — My Podcast"),
            ("missing titles read as empty", "My note", nil, "", "",
             "📝 \"My note\"\n🎧  — "),
        ]
        for c in cases {
            XCTAssertEqual(ShareService.noteShareText(noteText: c.note, transcriptText: c.quote,
                                                      episodeTitle: c.episode, podcastTitle: c.podcast),
                           c.expected, c.name)
        }
    }

    // MARK: - Localization (audit 09.8)

    func test_shareTexts_areCatalogKeys_translatedIntoAllFiveLanguages() throws {
        let strings = LocalizationCatalogFixture.strings(in: try LocalizationCatalogFixture.load("YourPods/YourPods/Localizable.xcstrings"))
        for key in ["share.podcast.text", "share.position.text", "share.rich.textAtTime"] {
            let entry = try XCTUnwrap(strings[key] as? [String: Any], "\(key) is not in the catalog")
            let localizations = try XCTUnwrap(entry["localizations"] as? [String: Any], key)
            for language in ["de", "es", "fr", "it", "nl"] {
                let unit = (localizations[language] as? [String: Any])?["stringUnit"] as? [String: Any]
                XCTAssertEqual(unit?["state"] as? String, "translated", "\(key) [\(language)]")
            }
        }
    }

    // MARK: - Shared link schemes (audit 09.1/09.2 review)

    /// A feed's `link` is publisher data: only a web address with a host is shared; anything else counts as no link.
    func test_shareTexts_shareOnlyAWebAddressWithAHost() {
        let cases: [(link: String, shared: String?)] = [
            ("https://show.example/ep/1", "https://show.example/ep/1"),
            ("http://show.example/ep/1", "http://show.example/ep/1"),
            ("javascript:alert(1)", nil),
            ("yourpods://episode/1", nil),
            ("/ep/1", nil),
            ("https:///ep/1", nil),
            ("mailto:a@b.example", nil),
        ]
        for c in cases {
            let surfaces: [(String, [Any])] = [
                ("episode", ShareService.shareEpisode(title: "Ep", podcastTitle: "Show", link: c.link)),
                ("position", ShareService.sharePosition(episodeTitle: "Ep", podcastTitle: "Show", position: 61, link: c.link)),
                ("podcast", ShareService.sharePodcast(title: "Show", website: c.link, feedUrl: nil)),
            ]
            for (surface, items) in surfaces {
                XCTAssertEqual(items.compactMap { ($0 as? URL)?.absoluteString }.first, c.shared, "\(surface): \(c.link)")
            }
        }
    }
}
