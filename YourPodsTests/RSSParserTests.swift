import XCTest
@testable import YourPods

// MARK: - RSS Parser Tests

final class RSSParserTests: XCTestCase {
    
    // MARK: - Chapters & Transcripts with proper namespace
    
    func test_parseChaptersAndTranscript_withProperNamespace() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"
             xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"
             xmlns:podcast="https://podcastindex.org/namespace/1.0">
          <channel>
            <title>Test Podcast</title>
            <item>
              <title>Episode 1</title>
              <guid>ep1</guid>
              <enclosure url="https://example.com/ep1.mp3" type="audio/mpeg" />
              <podcast:chapters url="https://example.com/chapters.json" type="application/json+chapters" />
              <podcast:transcript url="https://example.com/transcript.srt" type="application/x-subrip" />
            </item>
          </channel>
        </rss>
        """
        let data = Data(xml.utf8)
        let (_, episodes) = try RSSService.parseFeedData(data)
        
        XCTAssertEqual(episodes.count, 1)
        XCTAssertEqual(episodes[0].chaptersUrl, "https://example.com/chapters.json")
        XCTAssertEqual(episodes[0].transcriptUrl, "https://example.com/transcript.srt")
    }
    
    // MARK: - Chapters & Transcripts without namespace URI (bare prefix)
    
    func test_parseChaptersAndTranscript_withoutNamespaceURI() throws {
        // Some feeds use podcast: prefix without declaring the namespace URI
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0">
          <channel>
            <title>Test Podcast</title>
            <item>
              <title>Episode 1</title>
              <guid>ep1</guid>
              <enclosure url="https://example.com/ep1.mp3" type="audio/mpeg" />
              <podcast:chapters url="https://example.com/chapters.json" type="application/json+chapters" />
              <podcast:transcript url="https://example.com/transcript.srt" type="application/x-subrip" />
            </item>
          </channel>
        </rss>
        """
        let data = Data(xml.utf8)
        let (_, episodes) = try RSSService.parseFeedData(data)
        
        XCTAssertEqual(episodes.count, 1)
        XCTAssertEqual(episodes[0].chaptersUrl, "https://example.com/chapters.json",
                       "Should parse chapters even without proper namespace URI")
        XCTAssertEqual(episodes[0].transcriptUrl, "https://example.com/transcript.srt",
                       "Should parse transcript even without proper namespace URI")
    }
    
    // MARK: - Multiple transcripts — prefer SRT
    
    func test_multipleTranscripts_prefersSRT() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"
             xmlns:podcast="https://podcastindex.org/namespace/1.0">
          <channel>
            <title>Test Podcast</title>
            <item>
              <title>Episode 1</title>
              <guid>ep1</guid>
              <enclosure url="https://example.com/ep1.mp3" type="audio/mpeg" />
              <podcast:transcript url="https://example.com/transcript.json" type="application/json" />
              <podcast:transcript url="https://example.com/transcript.vtt" type="text/vtt" />
              <podcast:transcript url="https://example.com/transcript.srt" type="application/x-subrip" />
            </item>
          </channel>
        </rss>
        """
        let data = Data(xml.utf8)
        let (_, episodes) = try RSSService.parseFeedData(data)
        
        XCTAssertEqual(episodes.count, 1)
        XCTAssertEqual(episodes[0].transcriptUrl, "https://example.com/transcript.srt",
                       "Should prefer SRT transcript when multiple formats are available")
    }
    
    // MARK: - content:encoded preferred over description
    
    func test_contentEncoded_preferredOverDescription() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/">
          <channel>
            <title>Test Podcast</title>
            <item>
              <title>Episode 1</title>
              <guid>ep1</guid>
              <description>Plain text description</description>
              <content:encoded><![CDATA[<p>Rich <b>HTML</b> description</p>]]></content:encoded>
              <enclosure url="https://example.com/ep1.mp3" type="audio/mpeg" />
            </item>
          </channel>
        </rss>
        """
        let data = Data(xml.utf8)
        let (_, episodes) = try RSSService.parseFeedData(data)
        
        XCTAssertEqual(episodes.count, 1)
        XCTAssertEqual(episodes[0].description, "<p>Rich <b>HTML</b> description</p>",
                       "content:encoded should be preferred over description")
    }
    
    // MARK: - itunes:image without namespace URI
    
    func test_itunesImage_withoutNamespaceURI() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0">
          <channel>
            <title>Test Podcast</title>
            <itunes:image href="https://example.com/podcast.jpg" />
            <item>
              <title>Episode 1</title>
              <guid>ep1</guid>
              <enclosure url="https://example.com/ep1.mp3" type="audio/mpeg" />
              <itunes:image href="https://example.com/ep1.jpg" />
            </item>
          </channel>
        </rss>
        """
        let data = Data(xml.utf8)
        let (podcast, episodes) = try RSSService.parseFeedData(data)
        
        XCTAssertEqual(podcast.logoUrl, "https://example.com/podcast.jpg",
                       "Should parse itunes:image even without namespace URI")
        XCTAssertEqual(episodes[0].imageUrl, "https://example.com/ep1.jpg",
                       "Should parse episode itunes:image even without namespace URI")
    }
    // MARK: - Text/plain transcript parsed from RSS
    
    func test_parseTextPlainTranscript() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"
             xmlns:podcast="https://podcastindex.org/namespace/1.0">
          <channel>
            <title>Test Podcast</title>
            <item>
              <title>Episode 1</title>
              <guid>ep1</guid>
              <enclosure url="https://example.com/ep1.mp3" type="audio/mpeg" />
              <podcast:transcript url="https://example.com/transcript.txt" type="text/plain" />
            </item>
          </channel>
        </rss>
        """
        let data = Data(xml.utf8)
        let (_, episodes) = try RSSService.parseFeedData(data)
        
        XCTAssertEqual(episodes.count, 1)
        XCTAssertEqual(episodes[0].transcriptUrl, "https://example.com/transcript.txt",
                       "Should parse text/plain transcript URL from RSS feed")
    }
    
    // MARK: - Acast podaccess:item namespace isolation
    
    /// Regression: Acast feeds wrap premium/paywalled episodes in <podaccess:item> instead of
    /// <item>. Because XMLParser resolves qualified names to local names ("item") when
    /// shouldProcessNamespaces=true, the parser was treating <podaccess:item> as a valid RSS
    /// episode — producing spurious no-audio entries that show in the UI but cannot play.
    /// Fix: Only enter item-parsing mode for <item> elements in the null namespace (core RSS 2.0).
    func test_acast_podaccessItem_notParsedAsEpisode() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"
             xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"
             xmlns:podaccess="https://access.acast.com/schema/1.0/"
             xmlns:acast="https://schema.acast.com/1.0/">
          <channel>
            <title>The Ancients</title>
            <podaccess:item locked="true" tier="abc123" ads="false" spons="false" premium="true">
              <itunes:title>After Ancients: Ben Kane (Premium)</itunes:title>
              <pubDate>Fri, 13 Mar 2026 03:00:00 GMT</pubDate>
              <itunes:duration>19:40</itunes:duration>
              <guid isPermaLink="false">69b2c1075668adfee6162e06</guid>
              <itunes:explicit>false</itunes:explicit>
              <itunes:episodeType>full</itunes:episodeType>
              <itunes:episode>642</itunes:episode>
            </podaccess:item>
          </channel>
        </rss>
        """
        // Guard: podaccess:item must NOT produce any parsed episodes.
        // Before the fix, this produced 1 spurious episode with no audioUrl
        // and a UUID-based guid — visible in the UI but unplayable.
        let (_, episodes) = try RSSService.parseFeedData(Data(xml.utf8))
        XCTAssertEqual(episodes.count, 0,
                       "podaccess:item (Acast paywall wrapper) must not be parsed as an RSS episode")
    }
    
    /// Verifies that real <item> siblings are still parsed correctly when <podaccess:item>
    /// elements are also present in the same feed (the normal Acast mixed feed case).
    func test_acast_regularItemsStillParsed_whenPodaccessItemsPresent() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"
             xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"
             xmlns:podaccess="https://access.acast.com/schema/1.0/">
          <channel>
            <title>The Ancients</title>
            <item>
              <title>The Delian League: Ancient NATO?</title>
              <guid isPermaLink="false">free-episode-guid</guid>
              <enclosure url="https://sphinx.acast.com/p/acast/s/the-ancients/e/abc/media.mp3?tk=TOKEN&amp;sig=SIG" length="95207029" type="audio/mpeg"/>
              <itunes:duration>1:05:58</itunes:duration>
              <itunes:episodeType>full</itunes:episodeType>
              <itunes:episode>646</itunes:episode>
            </item>
            <podaccess:item locked="true" tier="abc123" ads="false" spons="false" premium="true">
              <itunes:title>After Ancients: Ben Kane (Premium)</itunes:title>
              <pubDate>Fri, 13 Mar 2026 03:00:00 GMT</pubDate>
              <itunes:duration>19:40</itunes:duration>
              <guid isPermaLink="false">premium-episode-guid</guid>
              <itunes:episodeType>full</itunes:episodeType>
              <itunes:episode>642</itunes:episode>
            </podaccess:item>
          </channel>
        </rss>
        """
        let (podcast, episodes) = try RSSService.parseFeedData(Data(xml.utf8))
        
        XCTAssertEqual(podcast.title, "The Ancients", "Podcast title should parse correctly")
        // Only the real <item> should appear — the podaccess:item must be silently ignored
        XCTAssertEqual(episodes.count, 1,
                       "Only real <item> elements should be parsed; podaccess:item must be ignored")
        XCTAssertEqual(episodes[0].guid, "free-episode-guid",
                       "The parsed episode should be the actual free RSS item, not the podaccess:item")
        XCTAssertEqual(episodes[0].title, "The Delian League: Ancient NATO?")
        XCTAssertEqual(episodes[0].audioUrl,
                       "https://sphinx.acast.com/p/acast/s/the-ancients/e/abc/media.mp3?tk=TOKEN&sig=SIG",
                       "Acast enclosure URL with &amp; should decode correctly")
        XCTAssertEqual(episodes[0].durationSeconds, 3958,
                       "Duration '1:05:58' should parse to 3958 seconds")
    }
    
    // MARK: - Date-only pubDate (qurangarden regression)
    
    func test_dateOnlyPubDate_parsesAndOrdersNewestFirst() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"><channel><title>Quran Garden</title>
          <item><title>Newest</title><guid>ep-newest</guid><pubDate>2026-06-12</pubDate>
            <enclosure url="https://example.com/3.mp3" type="audio/mpeg"/></item>
          <item><title>Middle</title><guid>ep-middle</guid><pubDate>2025-08-01</pubDate>
            <enclosure url="https://example.com/2.mp3" type="audio/mpeg"/></item>
          <item><title>Oldest</title><guid>ep-oldest</guid><pubDate>2025-02-04</pubDate>
            <enclosure url="https://example.com/1.mp3" type="audio/mpeg"/></item>
        </channel></rss>
        """
        let (_, episodes) = try RSSService.parseFeedData(Data(xml.utf8))
        XCTAssertEqual(episodes.count, 3)
        XCTAssertNotNil(episodes[0].pubDate, "bare yyyy-MM-dd must parse")
        let sorted = episodes.sorted { ($0.pubDate ?? .distantPast) > ($1.pubDate ?? .distantPast) }
        XCTAssertEqual(sorted.map { $0.guid }, ["ep-newest", "ep-middle", "ep-oldest"])
    }

    // MARK: - Title precedence (All-In / libsyn regression)

    /// With namespace processing on, `<itunes:title>` and `<media:title>` arrive with the
    /// same local name as `<title>`, so whichever came last used to win. libsyn
    /// double-escapes `<itunes:title>` (`&amp;amp;`), which showed "Catching Disease Early
    /// &amp; AI's Potential". The rule (maintainer decision, 2026-09-30): a clean
    /// `<itunes:title>` wins —
    /// it's the short title shown beside the "Ep N" badge (ATP, Darknet Diaries) — and
    /// `<title>` takes over when it is empty or still carries an escaped entity.
    func test_title_prefersItunesTitle_unlessEmptyOrMisEscaped() throws {
        let declared = #"xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd" xmlns:media="http://search.yahoo.com/mrss/""#
        let cases: [(name: String, namespaces: String, channelTags: String, itemTags: String, podcast: String, episode: String)] = [
            ("double-escaped itunes:title falls back to title (libsyn)", declared,
             "<title>Show &amp; Co</title><itunes:title>Show &amp;amp; Co</itunes:title>",
             "<title>Early &amp; AI</title><itunes:title>Early &amp;amp; AI&#38;#39;s</itunes:title>",
             "Show & Co", "Early & AI"),
            ("clean itunes:title wins (ATP shape)", declared,
             "<title>Show</title><itunes:title>Short</itunes:title>",
             "<title>710: Mouse Pad</title><itunes:title>Mouse Pad</itunes:title>",
             "Short", "Mouse Pad"),
            ("clean itunes:title wins in either order", declared,
             "<itunes:title>Short</itunes:title><title>Show</title>",
             "<itunes:title>Mouse Pad</itunes:title><title>710: Mouse Pad</title>",
             "Short", "Mouse Pad"),
            ("a plain ampersand is not mis-escaping", declared,
             "<title>Show</title>",
             "<title>Long &amp; Full</title><itunes:title>Hormones &amp; Status</itunes:title>",
             "Show", "Hormones & Status"),
            ("media:title is ignored", declared,
             "<title>Show</title>", "<title>Full Title</title><media:title>Media Title</media:title>",
             "Show", "Full Title"),
            // An undeclared prefix arrives with an empty namespace URI; only the qualified name tells it apart.
            ("undeclared itunes: prefix, double-escaped", "",
             "<title>Show</title><itunes:title>Show &amp;amp; x</itunes:title>",
             "<title>Full Title</title><itunes:title>Short &amp;amp; x</itunes:title>",
             "Show", "Full Title"),
            ("undeclared itunes: prefix, clean", "",
             "<title>Show</title><itunes:title>Short</itunes:title>",
             "<title>Full Title</title><itunes:title>Short</itunes:title>",
             "Short", "Short"),
            ("EDGE: empty itunes:title falls back to title", declared,
             "<title>Show</title><itunes:title></itunes:title>", "<title>Full Title</title><itunes:title> </itunes:title>",
             "Show", "Full Title"),
            ("EDGE: no title, itunes:title only", declared,
             "<itunes:title>Show Only</itunes:title>", "<itunes:title>Only iTunes</itunes:title>",
             "Show Only", "Only iTunes"),
            ("EDGE: no title, undeclared itunes:title only", "",
             "<itunes:title>Show Only</itunes:title>", "<itunes:title>Only iTunes</itunes:title>",
             "Show Only", "Only iTunes"),
        ]
        for c in cases {
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <rss version="2.0" \(c.namespaces)>
              <channel>\(c.channelTags)
                <item>\(c.itemTags)<guid>ep1</guid>
                  <enclosure url="https://example.com/ep1.mp3" type="audio/mpeg"/></item>
              </channel>
            </rss>
            """
            let (podcast, episodes) = try RSSService.parseFeedData(Data(xml.utf8))
            XCTAssertEqual(podcast.title, c.podcast, c.name)
            XCTAssertEqual(episodes.first?.title, c.episode, c.name)
        }
    }

    // MARK: - podcast:person

    private func person(_ name: String, _ role: String, group: String? = nil,
                        img: String? = nil, href: String? = nil) -> FeedPerson {
        FeedPerson(name: name, role: role, group: group, img: img, href: href)!
    }

    /// The "a realistic feed" block of the server's own feed-shape test, verbatim.
    func test_persons_fromTheServersRealisticFeed() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd" xmlns:podcast="https://podcastindex.org/namespace/1.0" xmlns:content="http://purl.org/rss/1.0/modules/content/" xmlns:psc="http://podlove.org/simple-chapters">
        <channel>
          <title>The Long Road &amp; Other Stories</title>
          <link>https://example.com/</link>
          <language>en-us</language>
          <itunes:image href="https://example.com/art.jpg"/>
          <itunes:category text="Technology"><itunes:category text="Podcasting"/></itunes:category>
          <podcast:guid>917393e3-1b1e-5cef-ace4-edaa54e1f810</podcast:guid>
          <podcast:person role="host" href="https://example.com/a">Ada</podcast:person>
          <item>
            <title><![CDATA[1: The Start]]></title>
            <guid isPermaLink="false">ep-1</guid>
            <pubDate>Mon, 02 Jan 2006 15:04:05 GMT</pubDate>
            <description><![CDATA[<p>Notes</p>]]></description>
            <content:encoded><![CDATA[<p>Full notes</p>]]></content:encoded>
            <enclosure url="https://cdn.example.com/1.mp3" type="audio/mpeg" length="123"/>
            <itunes:duration>12:00</itunes:duration>
            <podcast:transcript url="https://example.com/1.vtt" type="text/vtt"/>
            <psc:chapters version="1.2"><psc:chapter start="00:00:00" title="Intro"/></psc:chapters>
            <podcast:person role="guest">Bob</podcast:person>
            <podcast:soundbite startTime="10" duration="30">A bite</podcast:soundbite>
          </item>
        </channel>
        </rss>
        """
        let (podcast, episodes) = try RSSService.parseFeedData(Data(xml.utf8))
        XCTAssertEqual(podcast.persons, [person("Ada", "host", href: "https://example.com/a")])
        XCTAssertEqual(episodes.count, 1)
        XCTAssertEqual(episodes.first?.persons, [person("Bob", "guest")])
    }

    func test_personsInsideALiveItem_areNotTheShows() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:podcast="https://podcastindex.org/namespace/1.0">
          <channel>
            <title>Show</title>
            <podcast:person role="host">Ada</podcast:person>
            <podcast:liveItem status="live" start="2026-10-23T17:20:00.000Z">
              <title>Live</title>
              <podcast:person role="guest">Live Guest One</podcast:person>
              <podcast:person role="guest">Live Guest Two</podcast:person>
            </podcast:liveItem>
            <podcast:person role="producer">Zed</podcast:person>
          </channel>
        </rss>
        """
        let (podcast, _) = try RSSService.parseFeedData(Data(xml.utf8))
        XCTAssertEqual(podcast.persons.map(\.name), ["Ada", "Zed"],
                       "the live item's guests are not the show's; the channel resumes after it")
    }

    /// Podcasting 2.0's own feed (https://mp3s.nashownotes.com/pc20rss.xml) shipped as "PC2.0 276 Live October 23d 2026":
    /// a `<podcast:liveItem>`'s own title, link, description, author, artwork, category, funding and value are the live item's,
    /// never the show's.
    /// The two feeds differ in order, because the show's fields are first-wins (description) in one place and
    /// last-wins (title, link, author, artwork) in another, so a leak shows on a different line in each.
    func test_liveItemChildren_neverOverwriteTheShow_andTheChannelResumesAfterIt() throws {
        let liveItem = """
              <podcast:liveItem status="live" start="2026-10-23T17:20:00.000Z">
                <title>Live title</title>
                <link>https://live.example</link>
                <description>Live desc</description>
                <itunes:author>Live Host</itunes:author>
                <itunes:image href="https://live.example/live.gif"/>
                <guid>live-1</guid>
                <enclosure url="https://live.example/live.mp3" type="audio/mpeg" length="33"/>
                <itunes:category text="Live Cat"/>
                <podcast:funding url="https://live.example/fund">Live fund</podcast:funding>
                <podcast:value type="lightning" method="keysend" suggested="0.00000005000">
                  <podcast:valueRecipient name="Live" type="lnaddress" address="live@example.com" split="100"/>
                </podcast:value>
                <podcast:contentLink href="https://live.example/chat">Listen Live</podcast:contentLink>
              </podcast:liveItem>
        """
        let showFields = """
              <title>Show</title>
              <link>https://show.example</link>
              <description>Show desc</description>
              <itunes:author>Show Author</itunes:author>
              <itunes:image href="https://show.example/art.png"/>
              <podcast:funding url="https://show.example/fund">Show fund</podcast:funding>
        """
        // Read after the live item in both feeds: a flag the live item left set would file this as a subcategory.
        let tail = "<itunes:category text=\"Technology\"/><language>en</language>"
        let feeds: [(name: String, channel: String)] = [
            ("the live item after the show's fields", showFields + liveItem + tail),
            ("the live item before the show's fields", liveItem + showFields + tail),
        ]
        for feed in feeds {
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd" xmlns:podcast="https://podcastindex.org/namespace/1.0">
              <channel>
                \(feed.channel)
                <item><title>Ep</title><guid>ep1</guid><enclosure url="https://show.example/1.mp3" type="audio/mpeg" length="1"/></item>
              </channel>
            </rss>
            """
            let (podcast, episodes) = try RSSService.parseFeedData(Data(xml.utf8))
            XCTAssertEqual(podcast.title, "Show", feed.name)
            XCTAssertEqual(podcast.website, "https://show.example", feed.name)
            XCTAssertEqual(podcast.description, "Show desc", feed.name)
            XCTAssertEqual(podcast.author, "Show Author", feed.name)
            XCTAssertEqual(podcast.logoUrl, "https://show.example/art.png", feed.name)
            XCTAssertEqual(podcast.language, "en", "\(feed.name): a channel element after </podcast:liveItem> is the show's")
            XCTAssertEqual(podcast.categories, ["Technology"], "\(feed.name): the live item's category is not the show's, and the show's is top level")
            XCTAssertNil(podcast.subcategory, feed.name)
            XCTAssertEqual(podcast.fundingUrl, "https://show.example/fund", feed.name)
            XCTAssertEqual(podcast.fundingLabel, "Show fund", feed.name)
            XCTAssertFalse(podcast.supportsValue4Value, "\(feed.name): a value block inside the live item is not the show's")
            XCTAssertTrue(podcast.hasLiveItem, feed.name)
            XCTAssertEqual(podcast.liveItemStatus, "live", feed.name)
            XCTAssertNotNil(podcast.liveItemStart, feed.name)
            XCTAssertEqual(podcast.liveItemContentLink, "https://live.example/chat", feed.name)
            XCTAssertEqual(episodes.map(\.title), ["Ep"], "\(feed.name): the live item is not an episode, the normal item still is")
        }
    }

    // MARK: - Synthetic identity

    func test_itemWithoutGuidOrAudio_getsTheSameGuidOnEveryParse() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?><rss version="2.0"><channel><title>Show</title>
        <item><title>Video one</title><pubDate>Tue, 04 Nov 2026 10:00:00 GMT</pubDate>
          <enclosure url="https://cdn.example.com/v1.mp4" type="video/mp4" length="1"/></item>
        <item><title>Announcement</title><pubDate>Mon, 03 Nov 2026 10:00:00 GMT</pubDate></item>
        </channel></rss>
        """
        let first = try RSSService.parseFeedData(Data(xml.utf8)).episodes.map(\.guid)
        let second = try RSSService.parseFeedData(Data(xml.utf8)).episodes.map(\.guid)
        XCTAssertEqual(first, second, "an item with no guid and no audio must keep one identity across refreshes")
        XCTAssertEqual(Set(first).count, 2, "two different items must not share an identity")
        XCTAssertFalse(first.contains(""), "never an empty guid")
    }

    // MARK: - atom:link and the RSS image block

    func test_channelWebsiteAndTitle_ignoreAtomLinkAndImageChildren() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom"><channel>
        <title>Show</title>
        <link>https://show.example</link>
        <atom:link href="https://feed.example/rss" rel="self" type="application/rss+xml"/>
        <image><url>https://img.example/logo.png</url><title>Logo</title><link>https://img.example</link></image>
        <item><title>Ep</title><guid>g1</guid><link>https://show.example/ep1</link>
          <atom:link href="https://feed.example/ep1" rel="alternate"/></item>
        </channel></rss>
        """
        let (podcast, episodes) = try RSSService.parseFeedData(Data(xml.utf8))
        XCTAssertEqual(podcast.website, "https://show.example")
        XCTAssertEqual(podcast.title, "Show")
        XCTAssertEqual(episodes.first?.link, "https://show.example/ep1")
    }

    // MARK: - Empty content:encoded

    func test_emptyContentEncoded_keepsTheDescription_inEitherOrder() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/"><channel><title>S</title>
        <item><title>A</title><guid>a</guid><description>Notes A</description>
          <content:encoded><![CDATA[]]></content:encoded></item>
        <item><title>B</title><guid>b</guid><content:encoded><![CDATA[   ]]></content:encoded>
          <description>Notes B</description></item>
        </channel></rss>
        """
        let episodes = try RSSService.parseFeedData(Data(xml.utf8)).episodes
        XCTAssertEqual(episodes.map(\.description), ["Notes A", "Notes B"])
    }

    func test_persons_capAt50PerOwner() throws {
        let many = (1...60).map { "<podcast:person>P\($0)</podcast:person>" }.joined()
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:podcast="https://podcastindex.org/namespace/1.0">
          <channel>
            <title>Show</title>\(many)
            <item><guid>e1</guid><enclosure url="https://example.com/1.mp3" type="audio/mpeg"/>\(many)</item>
            <item><guid>e2</guid><enclosure url="https://example.com/2.mp3" type="audio/mpeg"/><podcast:person>Solo</podcast:person></item>
          </channel>
        </rss>
        """
        let (podcast, episodes) = try RSSService.parseFeedData(Data(xml.utf8))
        let expected = (1...50).map { "P\($0)" }
        XCTAssertEqual(podcast.persons.map(\.name), expected)
        XCTAssertEqual(episodes[0].persons.map(\.name), expected)
        XCTAssertEqual(episodes[1].persons.map(\.name), ["Solo"], "the cap is per owner, not per feed")
    }

    func test_persons_attributesAreReadPerElement_andABlankNameIsDropped() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:podcast="https://podcastindex.org/namespace/1.0">
          <channel>
            <title>Show</title>
            <podcast:person role=" Host " group=" Cast " img="https://e.com/a.jpg" href="https://e.com/a">Ada</podcast:person>
            <podcast:person role="guest">   </podcast:person>
            <podcast:person>Bob</podcast:person>
          </channel>
        </rss>
        """
        let (podcast, _) = try RSSService.parseFeedData(Data(xml.utf8))
        XCTAssertEqual(podcast.persons, [
            person("Ada", "host", group: "cast", img: "https://e.com/a.jpg", href: "https://e.com/a"),
            person("Bob", "host"),
        ], "the blank guest is dropped and Bob does not inherit Ada's attributes")
    }

    func test_persons_matchTheQualifiedName_whenThePrefixIsBoundToAnotherURI() throws {
        // The Podcasting 2.0 show's own feed binds `podcast:` to a github.com URL, not to
        // https://podcastindex.org/namespace/1.0, so the qualified name has to match too.
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:podcast="https://github.com/Podcastindex-org/podcast-namespace/blob/main/docs/1.0.md">
          <channel><title>Show</title><podcast:person role="host">Ada</podcast:person></channel>
        </rss>
        """
        let (podcast, _) = try RSSService.parseFeedData(Data(xml.utf8))
        XCTAssertEqual(podcast.persons.map(\.name), ["Ada"])
    }

    func test_persons_aPersonElementInAnotherNamespace_isNotACredit() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:x="https://example.com/other">
          <channel><title>Show</title><x:person>Not A Credit</x:person>
            <item><guid>e1</guid><x:person>Nor This</x:person></item></channel>
        </rss>
        """
        let (podcast, episodes) = try RSSService.parseFeedData(Data(xml.utf8))
        XCTAssertEqual(podcast.persons, [])
        XCTAssertEqual(episodes.first?.persons, [])
    }

    /// `persons-feed.xml` is the head of https://feeds.podcastindex.org/pc20.xml, byte for byte (see its
    /// provenance file). The literals below were read from the fixture file, not from the parser.
    func test_persons_realFeedFixture() throws {
        let url = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: "persons-feed", withExtension: "xml"),
                                "persons-feed.xml must be a committed test fixture")
        let (podcast, episodes) = try RSSService.parseFeedData(try Data(contentsOf: url))
        let adam = person("Adam Curry", "host", group: "cast",
                          img: "https://feeds.podcastindex.org/adam_avatar.jpg", href: "http://curry.com/")
        let dave = person("Dave Jones", "host", group: "cast",
                          img: "https://feeds.podcastindex.org/dave_avatar.jpg", href: "http://dave.sobr.org")
        XCTAssertEqual(podcast.persons, [adam, dave], "channel level, and the liveItem after them adds none")
        XCTAssertEqual(episodes.count, 2)
        let adamInItem = person("Adam Curry", "host", group: "cast",
                                img: "https://feeds.podcastindex.org/adam_avatar.jpg", href: "http://curry.com")
        XCTAssertEqual(episodes[0].persons, [adamInItem, dave])
        XCTAssertEqual(episodes[1].persons, [adamInItem, dave])
    }

    // MARK: - Repeated top-level categories

    func test_repeatedTopLevelCategory_isKeptOnce() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"><channel><title>S</title>
        <itunes:category text="Comedy"/>
        <itunes:category text="Comedy"><itunes:category text="Improv"/></itunes:category>
        </channel></rss>
        """
        let podcast = try RSSService.parseFeedData(Data(xml.utf8)).podcast
        XCTAssertEqual(podcast.categories, ["Comedy"])
        XCTAssertEqual(podcast.subcategory, "Improv")
    }

    // MARK: - A guid-less item's guid is its audio enclosure

    /// The sync contract and DeepLinkRouter's url-only lookup rely on this: an item with no guid takes the URL of its last audio
    /// enclosure as its guid, which is the `url=` the web writes for it.
    func test_anItemWithNoGuid_takesItsLastAudioEnclosureAsItsGuid() throws {
        let audio = #"<enclosure url="https://cdn.example/a.mp3" type="audio/mpeg" length="1"/>"#
        let rows: [(why: String, itemTags: String, expected: String)] = [
            ("one audio enclosure", audio, "https://cdn.example/a.mp3"),
            ("EDGE: a blank guid is no guid", "<guid>   </guid>" + audio, "https://cdn.example/a.mp3"),
            ("the last audio enclosure wins",
             audio + #"<enclosure url="https://cdn.example/b.mp3" type="audio/mpeg" length="1"/>"#, "https://cdn.example/b.mp3"),
            ("EDGE: a later video enclosure is not audio",
             audio + #"<enclosure url="https://cdn.example/v.mp4" type="video/mp4" length="1"/>"#, "https://cdn.example/a.mp3"),
        ]
        for row in rows {
            let xml = "<?xml version=\"1.0\"?><rss version=\"2.0\"><channel><title>Show</title><item><title>Ep</title>\(row.itemTags)</item></channel></rss>"
            let (_, episodes) = try RSSService.parseFeedData(Data(xml.utf8))
            XCTAssertEqual(episodes.first?.guid, row.expected, row.why)
            XCTAssertEqual(episodes.first?.audioUrl, row.expected, row.why)
        }
    }
}

// MARK: - HTML Stripping Tests

final class HTMLStrippingTests: XCTestCase {
    
    func test_strippingHTML_removesTags() {
        let html = "<p>Hello <b>world</b></p>"
        let result = html.strippingHTML()
        XCTAssertEqual(result, "Hello world")
    }
    
    func test_strippingHTML_decodesEntities() {
        let html = "Tom &amp; Jerry &lt;3"
        let result = html.strippingHTML()
        XCTAssertEqual(result, "Tom & Jerry <3")
    }
    
    func test_strippingHTML_convertsLineBreaks() {
        let html = "Line 1<br>Line 2<br/>Line 3"
        let result = html.strippingHTML()
        XCTAssertTrue(result.contains("Line 1"))
        XCTAssertTrue(result.contains("Line 2"))
        XCTAssertTrue(result.contains("Line 3"))
    }
    
    func test_strippingHTML_handlesPlainText() {
        let text = "Just plain text with no HTML"
        let result = text.strippingHTML()
        XCTAssertEqual(result, text)
    }
    
    func test_strippingHTML_handlesNestedTags() {
        let html = "<div><ul><li>Item 1</li><li>Item 2</li></ul></div>"
        let result = html.strippingHTML()
        XCTAssertTrue(result.contains("Item 1"))
        XCTAssertTrue(result.contains("Item 2"))
    }
}

// MARK: - Description Chapter Parser Tests

final class DescriptionChapterParserTests: XCTestCase {
    
    func test_parsesHHMMSSFormat() {
        let description = """
        Some intro text.
        Time Stamps:
        (00:00:00) Debate origins and the current global state.
        (00:02:44) Personality distributions and their societal impacts.
        (00:10:00) Why the US healthcare system resists change.
        Support the pod: https://example.com
        """
        let chapters = ChapterService.parseChaptersFromDescription(description)
        
        XCTAssertEqual(chapters.count, 3)
        XCTAssertEqual(chapters[0].startTime, 0)
        XCTAssertEqual(chapters[0].title, "Debate origins and the current global state.")
        XCTAssertEqual(chapters[1].startTime, 164)  // 2*60 + 44
        XCTAssertEqual(chapters[2].startTime, 600)   // 10*60
    }
    
    func test_parsesMMSSFormat() {
        let description = """
        Time Stamps:
        (00:00) Intro: The "Edge Collider" format
        (05:48) The Science of Open Source tDCS
        (08:42) Motivation: Why build neurological tech?
        """
        let chapters = ChapterService.parseChaptersFromDescription(description)
        
        XCTAssertEqual(chapters.count, 3)
        XCTAssertEqual(chapters[0].startTime, 0)
        XCTAssertEqual(chapters[0].title, "Intro: The \"Edge Collider\" format")
        XCTAssertEqual(chapters[1].startTime, 348)   // 5*60 + 48
        XCTAssertEqual(chapters[2].startTime, 522)   // 8*60 + 42
    }
    
    func test_parsesMixedFormats() {
        let description = """
        (00:00) Intro
        (01:02:24) Career wisdom: Always build in public
        """
        let chapters = ChapterService.parseChaptersFromDescription(description)
        
        XCTAssertEqual(chapters.count, 2)
        XCTAssertEqual(chapters[0].startTime, 0)
        XCTAssertEqual(chapters[1].startTime, 3744)  // 1*3600 + 2*60 + 24
    }
    
    func test_noTimestamps_returnsEmpty() {
        let description = "Just a regular description with no timestamps."
        let chapters = ChapterService.parseChaptersFromDescription(description)
        XCTAssertTrue(chapters.isEmpty)
    }
    
    func test_parsesHyphenSeparatedFormat() {
        // Some podcasts use "00:00 - Title" format
        let description = """
        00:00 - Intro
        05:30 - Main Topic
        10:15 - Wrap Up
        """
        let chapters = ChapterService.parseChaptersFromDescription(description)
        
        XCTAssertEqual(chapters.count, 3)
        XCTAssertEqual(chapters[0].title, "Intro")
        XCTAssertEqual(chapters[1].startTime, 330)  // 5*60 + 30
        XCTAssertEqual(chapters[2].title, "Wrap Up")
    }
    
    func test_parsesHTMLWrappedTimestamps() {
        // The actual format from 3reate podcast — timestamps in <p> tags
        let html = """
        <p>Some intro text about the episode.</p>
        <p>Time Stamps:</p>
        <p>(00:00:00) Debate origins and the current global state. </p>
        <p>(00:02:44) Personality distributions and their societal impacts. </p>
        <p>(00:10:00) Why the US healthcare system resists change. </p>
        <p>Support the pod: https://example.com</p>
        """
        let chapters = ChapterService.parseChaptersFromDescription(html)
        
        XCTAssertEqual(chapters.count, 3, "Should parse timestamps from HTML-wrapped description")
        XCTAssertEqual(chapters[0].startTime, 0)
        XCTAssertEqual(chapters[0].title, "Debate origins and the current global state.")
        XCTAssertEqual(chapters[1].startTime, 164)
        XCTAssertEqual(chapters[2].startTime, 600)
    }
    
    // MARK: - iTunes Explicit
    
    func test_parseExplicit_yesNoValues() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
          <channel>
            <title>Explicit Show</title>
            <itunes:explicit>yes</itunes:explicit>
            <item>
              <title>Clean Episode</title>
              <guid>ep1</guid>
              <itunes:explicit>no</itunes:explicit>
            </item>
            <item>
              <title>Explicit Episode</title>
              <guid>ep2</guid>
              <itunes:explicit>true</itunes:explicit>
            </item>
          </channel>
        </rss>
        """
        let (podcast, episodes) = try RSSService.parseFeedData(Data(xml.utf8))
        
        XCTAssertEqual(podcast.explicit, true, "Channel explicit=yes → true")
        XCTAssertEqual(episodes[0].explicit, false, "Episode explicit=no → false")
        XCTAssertEqual(episodes[1].explicit, true, "Episode explicit=true → true")
    }
    
    // MARK: - iTunes Show Type
    
    func test_parseShowType_episodicSerial() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
          <channel>
            <title>Serial Show</title>
            <itunes:type>Serial</itunes:type>
            <item><title>Ep</title><guid>ep1</guid></item>
          </channel>
        </rss>
        """
        let (podcast, _) = try RSSService.parseFeedData(Data(xml.utf8))
        XCTAssertEqual(podcast.showType, "serial")
    }
    
    // MARK: - Season & Episode Numbers
    
    func test_parseSeasonEpisodeNumbers() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
          <channel>
            <title>Numbered Show</title>
            <item>
              <title>S2E5</title>
              <guid>ep1</guid>
              <itunes:season>2</itunes:season>
              <itunes:episode>5</itunes:episode>
              <itunes:episodeType>full</itunes:episodeType>
            </item>
          </channel>
        </rss>
        """
        let (_, episodes) = try RSSService.parseFeedData(Data(xml.utf8))
        
        XCTAssertEqual(episodes[0].seasonNumber, 2)
        XCTAssertEqual(episodes[0].episodeNumber, 5.0)
        XCTAssertEqual(episodes[0].episodeType, "full")
    }
    
    // MARK: - Episode Type
    
    func test_parseEpisodeType_fullTrailerBonus() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
          <channel>
            <title>Show</title>
            <item>
              <title>Trailer</title>
              <guid>t1</guid>
              <itunes:episodeType>Trailer</itunes:episodeType>
            </item>
            <item>
              <title>Bonus</title>
              <guid>b1</guid>
              <itunes:episodeType>Bonus</itunes:episodeType>
            </item>
          </channel>
        </rss>
        """
        let (_, episodes) = try RSSService.parseFeedData(Data(xml.utf8))
        
        XCTAssertEqual(episodes[0].episodeType, "trailer")
        XCTAssertEqual(episodes[1].episodeType, "bonus")
    }
    
    func test_multipleNestedCategories_neverBecomeTopLevelGenres() throws {
        let xml = """
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
          <channel>
            <title>Show</title>
            <itunes:category text=" ">
              <itunes:category text="Improv"/>
              <itunes:category text="Stand-Up"/>
            </itunes:category>
            <itunes:category>
              <itunes:category text="Podcasting"/>
            </itunes:category>
            <itunes:category text="Technology"/>
          </channel>
        </rss>
        """
        let (podcast, _) = try RSSService.parseFeedData(Data(xml.utf8))
        XCTAssertEqual(podcast.categories, [" ", "Technology"])
    }

    // MARK: - iTunes Category (with subcategory)
    
    func test_parseCategory() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
          <channel>
            <title>Tech Show</title>
            <itunes:category text="Technology">
              <itunes:category text="Podcasting" />
            </itunes:category>
            <item><title>Ep</title><guid>ep1</guid></item>
          </channel>
        </rss>
        """
        let (podcast, _) = try RSSService.parseFeedData(Data(xml.utf8))
        
        XCTAssertEqual(podcast.categories, ["Technology"])
        XCTAssertEqual(podcast.subcategory, "Podcasting")
    }
    
    // MARK: - New Feed URL
    
    func test_parseNewFeedUrl() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
          <channel>
            <title>Migrating Show</title>
            <itunes:new-feed-url>https://newhost.com/feed.xml</itunes:new-feed-url>
            <item><title>Ep</title><guid>ep1</guid></item>
          </channel>
        </rss>
        """
        let (podcast, _) = try RSSService.parseFeedData(Data(xml.utf8))
        XCTAssertEqual(podcast.newFeedUrl, "https://newhost.com/feed.xml")
    }
    
    // MARK: - iTunes Complete
    
    func test_parseComplete() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
          <channel>
            <title>Finished Show</title>
            <itunes:complete>Yes</itunes:complete>
            <item><title>Ep</title><guid>ep1</guid></item>
          </channel>
        </rss>
        """
        let (podcast, _) = try RSSService.parseFeedData(Data(xml.utf8))
        XCTAssertTrue(podcast.isComplete)
    }
    
    // MARK: - Podcast GUID
    
    func test_parsePodcastGuid() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:podcast="https://podcastindex.org/namespace/1.0">
          <channel>
            <title>GUID Show</title>
            <podcast:guid>917393e3-1b1e-5cef-ace4-edaa54e1f11a</podcast:guid>
            <item><title>Ep</title><guid>ep1</guid></item>
          </channel>
        </rss>
        """
        let (podcast, _) = try RSSService.parseFeedData(Data(xml.utf8))
        XCTAssertEqual(podcast.podcastGuid, "917393e3-1b1e-5cef-ace4-edaa54e1f11a")
    }
    
    // MARK: - Funding
    
    func test_parseFundingUrl() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:podcast="https://podcastindex.org/namespace/1.0">
          <channel>
            <title>Funded Show</title>
            <podcast:funding url="https://paypal.me/myshow">Support on PayPal</podcast:funding>
            <item><title>Ep</title><guid>ep1</guid></item>
          </channel>
        </rss>
        """
        let (podcast, _) = try RSSService.parseFeedData(Data(xml.utf8))
        XCTAssertEqual(podcast.fundingUrl, "https://paypal.me/myshow")
        XCTAssertEqual(podcast.fundingLabel, "Support on PayPal")
    }
    
    // MARK: - Value4Value Presence
    
    func test_parseValue4ValuePresence() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:podcast="https://podcastindex.org/namespace/1.0">
          <channel>
            <title>V4V Show</title>
            <podcast:value type="lightning" method="keysend">
              <podcast:valueRecipient name="host" type="node" address="abc" split="100" />
            </podcast:value>
            <item><title>Ep</title><guid>ep1</guid></item>
          </channel>
        </rss>
        """
        let (podcast, _) = try RSSService.parseFeedData(Data(xml.utf8))
        XCTAssertTrue(podcast.supportsValue4Value)
    }
    
    // MARK: - Live Item Presence
    
    func test_parseLiveItemPresence() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:podcast="https://podcastindex.org/namespace/1.0">
          <channel>
            <title>Live Show</title>
            <podcast:liveItem status="live" start="2024-09-26T07:30:00.000-0600" end="2024-09-26T09:30:00.000-0600">
              <title>Live Stream</title>
              <guid>live-ep-1</guid>
              <enclosure url="https://example.com/live.mp3" type="audio/mpeg" length="0" />
              <podcast:contentLink href="https://example.com/live">Watch Live</podcast:contentLink>
            </podcast:liveItem>
            <item><title>Ep</title><guid>ep1</guid></item>
          </channel>
        </rss>
        """
        let (podcast, _) = try RSSService.parseFeedData(Data(xml.utf8))
        XCTAssertTrue(podcast.hasLiveItem)
        XCTAssertEqual(podcast.liveItemStatus, "live")
        XCTAssertNotNil(podcast.liveItemStart)
        XCTAssertEqual(podcast.liveItemContentLink, "https://example.com/live")
    }
    
    // MARK: - Language & Copyright
    
    func test_parseLanguageAndCopyright() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0">
          <channel>
            <title>Intl Show</title>
            <language>en-us</language>
            <copyright>© 2024 MyShow LLC</copyright>
            <item><title>Ep</title><guid>ep1</guid></item>
          </channel>
        </rss>
        """
        let (podcast, _) = try RSSService.parseFeedData(Data(xml.utf8))
        XCTAssertEqual(podcast.language, "en-us")
        XCTAssertEqual(podcast.copyright, "© 2024 MyShow LLC")
    }
    
    // MARK: - Podcasting 2.0 Season/Episode with attributes
    
    func test_parsePodcast2SeasonEpisode() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:podcast="https://podcastindex.org/namespace/1.0">
          <channel>
            <title>PC2.0 Show</title>
            <item>
              <title>Season Premiere</title>
              <guid>ep1</guid>
              <podcast:season name="The Beginning">1</podcast:season>
              <podcast:episode display="S1E1">1</podcast:episode>
            </item>
          </channel>
        </rss>
        """
        let (_, episodes) = try RSSService.parseFeedData(Data(xml.utf8))
        
        XCTAssertEqual(episodes[0].seasonNumber, 1)
        XCTAssertEqual(episodes[0].seasonName, "The Beginning")
        XCTAssertEqual(episodes[0].episodeNumber, 1.0)
        XCTAssertEqual(episodes[0].episodeDisplay, "S1E1")
    }
    
    // MARK: - Publisher
    
    func test_parsePublisher() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:podcast="https://podcastindex.org/namespace/1.0">
          <channel>
            <title>Published Show</title>
            <podcast:publisher>Podcast Network Inc.</podcast:publisher>
            <item><title>Ep</title><guid>ep1</guid></item>
          </channel>
        </rss>
        """
        let (podcast, _) = try RSSService.parseFeedData(Data(xml.utf8))
        XCTAssertEqual(podcast.publisher, "Podcast Network Inc.")
    }
    
    // MARK: - Podlove Simple Chapters
    
    func test_parsePodloveSimpleChapters_withNamespace() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"
             xmlns:podcast="https://podcastindex.org/namespace/1.0"
             xmlns:psc="http://podlove.org/simple-chapters">
          <channel>
            <title>Test Podcast</title>
            <item>
              <title>Episode with Chapters</title>
              <guid>ep-chapters</guid>
              <enclosure url="https://example.com/ep.mp3" type="audio/mpeg" />
              <psc:chapters>
                <psc:chapter start="00:00:00.000" title="Intro" />
                <psc:chapter start="00:05:30.000" title="Main Topic" href="https://example.com/topic" />
                <psc:chapter start="01:02:15.500" title="Wrap Up" image="https://example.com/img.jpg" />
              </psc:chapters>
            </item>
          </channel>
        </rss>
        """
        let (_, episodes) = try RSSService.parseFeedData(Data(xml.utf8))
        
        XCTAssertEqual(episodes.count, 1)
        let chapters = episodes[0].inlineChapters
        XCTAssertNotNil(chapters, "Should parse inline Podlove chapters")
        XCTAssertEqual(chapters?.count, 3, "Should have 3 chapters")
        
        // Chapter 1: Intro at 0s
        XCTAssertEqual(chapters?[0].startTime, 0.0)
        XCTAssertEqual(chapters?[0].title, "Intro")
        XCTAssertNil(chapters?[0].href)
        
        // Chapter 2: Main Topic at 5:30
        XCTAssertEqual(chapters?[1].startTime, 330.0)
        XCTAssertEqual(chapters?[1].title, "Main Topic")
        XCTAssertEqual(chapters?[1].href, "https://example.com/topic")
        
        // Chapter 3: Wrap Up at 1:02:15.5
        XCTAssertEqual(chapters![2].startTime, 3735.5, accuracy: 0.01)
        XCTAssertEqual(chapters?[2].title, "Wrap Up")
        XCTAssertEqual(chapters?[2].image, "https://example.com/img.jpg")
    }
    
    func test_parsePodloveSimpleChapters_withBarePrefix() throws {
        // Some feeds use psc: prefix without declaring the namespace URI
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0">
          <channel>
            <title>Test Podcast</title>
            <item>
              <title>Episode</title>
              <guid>ep1</guid>
              <enclosure url="https://example.com/ep.mp3" type="audio/mpeg" />
              <psc:chapters>
                <psc:chapter start="00:00:00" title="Start" />
                <psc:chapter start="00:10:00" title="Middle" />
              </psc:chapters>
            </item>
          </channel>
        </rss>
        """
        let (_, episodes) = try RSSService.parseFeedData(Data(xml.utf8))
        
        let chapters = episodes[0].inlineChapters
        XCTAssertNotNil(chapters, "Should parse chapters even without namespace URI")
        XCTAssertEqual(chapters?.count, 2)
        XCTAssertEqual(chapters?[0].title, "Start")
        XCTAssertEqual(chapters?[1].startTime, 600.0) // 10 minutes
    }
    
    func test_podloveChapters_coexistWithPodcasting2Url() throws {
        // Both podcast:chapters (JSON URL) and psc:chapters (inline) present
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"
             xmlns:podcast="https://podcastindex.org/namespace/1.0"
             xmlns:psc="http://podlove.org/simple-chapters">
          <channel>
            <title>Test</title>
            <item>
              <title>Both</title>
              <guid>ep1</guid>
              <enclosure url="https://example.com/ep.mp3" type="audio/mpeg" />
              <podcast:chapters url="https://example.com/chapters.json" type="application/json+chapters" />
              <psc:chapters>
                <psc:chapter start="00:00:00" title="Inline Intro" />
              </psc:chapters>
            </item>
          </channel>
        </rss>
        """
        let (_, episodes) = try RSSService.parseFeedData(Data(xml.utf8))
        
        // Both should be preserved — UI will prioritize URL-based
        XCTAssertEqual(episodes[0].chaptersUrl, "https://example.com/chapters.json")
        XCTAssertEqual(episodes[0].inlineChapters?.count, 1)
        XCTAssertEqual(episodes[0].inlineChapters?[0].title, "Inline Intro")
    }
    
    func test_parseInlineChaptersJSON_decodesCorrectly() {
        let json = """
        [{"startTime":0.0,"title":"Intro","img":null,"url":null},{"startTime":330.5,"title":"Topic","img":"https://img.jpg","url":"https://link.com"}]
        """
        let chapters = ChapterService.parseInlineChaptersJSON(json)
        
        XCTAssertEqual(chapters.count, 2)
        XCTAssertEqual(chapters[0].startTime, 0.0)
        XCTAssertEqual(chapters[0].title, "Intro")
        XCTAssertNil(chapters[0].img)
        XCTAssertEqual(chapters[1].startTime, 330.5)
        XCTAssertEqual(chapters[1].title, "Topic")
        XCTAssertEqual(chapters[1].img, "https://img.jpg")
        XCTAssertEqual(chapters[1].url, "https://link.com")
    }
    
    func test_parseInlineChaptersJSON_returnsEmpty_forInvalidJSON() {
        XCTAssertTrue(ChapterService.parseInlineChaptersJSON("not json").isEmpty)
        XCTAssertTrue(ChapterService.parseInlineChaptersJSON("").isEmpty)
    }
    
    // MARK: - EDGE: Podlove chapter with empty start attribute (crash regression)
    
    func test_EDGE_podloveChapter_emptyStartAttribute_doesNotCrash() throws {
        // Regression: parsePodloveTimestamp crashes with "Index out of range"
        // when start="" is provided in a psc:chapter element
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"
             xmlns:psc="http://podlove.org/simple-chapters">
          <channel>
            <title>Test Podcast</title>
            <item>
              <title>Episode with bad chapter</title>
              <guid>ep-bad-chapter</guid>
              <enclosure url="https://example.com/ep.mp3" type="audio/mpeg" />
              <psc:chapters>
                <psc:chapter start="" title="Empty Start" />
                <psc:chapter start="00:05:00" title="Valid Chapter" />
              </psc:chapters>
            </item>
          </channel>
        </rss>
        """
        let data = Data(xml.utf8)
        // This must not crash — previously caused "Index out of range" in parsePodloveTimestamp
        let (_, episodes) = try RSSService.parseFeedData(data)
        
        XCTAssertEqual(episodes.count, 1)
        // The empty-start chapter should either be skipped or default to 0.0
        let chapters = episodes[0].inlineChapters
        XCTAssertNotNil(chapters)
        // At minimum the valid chapter must be present
        XCTAssertTrue(chapters!.contains(where: { $0.title == "Valid Chapter" && $0.startTime == 300.0 }))
    }
    
    func test_EDGE_podloveChapter_whitespaceStartAttribute_doesNotCrash() throws {
        // Edge case: start attribute is whitespace-only
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"
             xmlns:psc="http://podlove.org/simple-chapters">
          <channel>
            <title>Test Podcast</title>
            <item>
              <title>Episode</title>
              <guid>ep1</guid>
              <enclosure url="https://example.com/ep.mp3" type="audio/mpeg" />
              <psc:chapters>
                <psc:chapter start="   " title="Whitespace Start" />
                <psc:chapter start="00:01:00" title="Good Chapter" />
              </psc:chapters>
            </item>
          </channel>
        </rss>
        """
        let data = Data(xml.utf8)
        let (_, episodes) = try RSSService.parseFeedData(data)
        
        XCTAssertEqual(episodes.count, 1)
        let chapters = episodes[0].inlineChapters
        XCTAssertNotNil(chapters)
        XCTAssertTrue(chapters!.contains(where: { $0.title == "Good Chapter" && $0.startTime == 60.0 }))
    }
    
    func test_EDGE_podloveChapter_allMalformedStartAttributes_doesNotCrash() throws {
        // Edge case: all chapters have malformed/empty start attributes
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"
             xmlns:psc="http://podlove.org/simple-chapters">
          <channel>
            <title>Test Podcast</title>
            <item>
              <title>Episode</title>
              <guid>ep1</guid>
              <enclosure url="https://example.com/ep.mp3" type="audio/mpeg" />
              <psc:chapters>
                <psc:chapter start="" title="Bad 1" />
                <psc:chapter start="   " title="Bad 2" />
                <psc:chapter start="not-a-time" title="Bad 3" />
              </psc:chapters>
            </item>
          </channel>
        </rss>
        """
        let data = Data(xml.utf8)
        // Must not crash regardless of how malformed the timestamps are
        let (_, episodes) = try RSSService.parseFeedData(data)
        XCTAssertEqual(episodes.count, 1)
    }

    // MARK: - EDGE: times too large for an Int

    /// A feed is remote text. An hours or minutes field big enough to overflow `Int` trapped
    /// inside the parsers whose job is to return nil for unparseable input, on any feed
    /// refresh, background refresh included. The feed still parses and the time is dropped:
    /// no duration, and the chapter is skipped like any other unparseable start.
    func test_EDGE_timesThatOverflowAnInt_areDropped_notACrash() throws {
        let rows: [(name: String, time: String)] = [
            ("HH:MM:SS, the hours multiply overflows", "9999999999999999:00:00"),
            ("MM:SS, the minutes multiply overflows", "999999999999999999:00"),
            ("HH:MM:SS, the sum overflows", "0:1:9223372036854775807"),
        ]
        for row in rows {
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <rss version="2.0"
                 xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"
                 xmlns:psc="http://podlove.org/simple-chapters">
              <channel>
                <title>Test Podcast</title>
                <item>
                  <title>Episode</title>
                  <guid>ep1</guid>
                  <enclosure url="https://example.com/ep.mp3" type="audio/mpeg" />
                  <itunes:duration>\(row.time)</itunes:duration>
                  <psc:chapters>
                    <psc:chapter start="00:00:00" title="Start" />
                    <psc:chapter start="\(row.time)" title="Overflow" />
                  </psc:chapters>
                </item>
              </channel>
            </rss>
            """
            let (_, episodes) = try RSSService.parseFeedData(Data(xml.utf8))
            XCTAssertEqual(episodes.count, 1, row.name)
            XCTAssertNil(episodes.first?.durationSeconds, "duration — \(row.name)")
            XCTAssertEqual(episodes.first?.inlineChapters?.map(\.title), ["Start"], "chapters — \(row.name)")
        }
    }
}
