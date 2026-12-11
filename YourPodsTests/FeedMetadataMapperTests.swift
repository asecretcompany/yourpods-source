import XCTest
import SwiftData
import os
import Observation
@testable import YourPods

/// Direct unit tests of the one mapper both refresh paths use.
final class FeedMetadataMapperTests: XCTestCase {

    /// Counts setter calls, which is the only thing that matters: Core Data
    /// dirties a row on ANY setter call, even one assigning an identical value.
    /// Reading the property back cannot distinguish "guarded" from "assigned the
    /// same value" — only observing the write can.
    private final class WriteProbe {
        private(set) var writes = 0
        var value: String = "initial" { didSet { writes += 1 } }
    }

    func test_setIfChanged_doesNotWrite_whenValueIsIdentical() {
        let probe = WriteProbe()

        setIfChanged(probe, \.value, "initial")

        XCTAssertEqual(probe.writes, 0,
                       "Assigning an identical value must not touch the setter — the setter call " +
                       "is what dirties the row, and dirty rows are the 0xDEAD10CC blast radius")
    }

    func test_setIfChanged_writesOnce_whenValueDiffers() {
        let probe = WriteProbe()

        setIfChanged(probe, \.value, "changed")

        XCTAssertEqual(probe.writes, 1, "A genuine change must still assign")
        XCTAssertEqual(probe.value, "changed")
    }

    func test_appliesEpisodeMetadata_includingFeedItemIndex() {
        let episode = Episode(guid: "g", title: "T")
        var parsed = ParsedEpisode(guid: "g", title: "T")
        parsed.seasonNumber = 2
        parsed.episodeNumber = 7
        parsed.episodeType = "full"
        parsed.explicit = true
        parsed.feedItemIndex = 4

        FeedMetadataMapper.apply(parsed, to: episode)

        XCTAssertEqual(episode.seasonNumber, 2)
        XCTAssertEqual(episode.episodeNumber, 7)
        XCTAssertEqual(episode.episodeType, "full")
        XCTAssertEqual(episode.explicit, true)
        XCTAssertEqual(episode.feedItemIndex, 4, "feedItemIndex must be part of the shared mapper")
    }

    func test_appliesTranscriptUrlAndType_together() {
        let episode = Episode(guid: "g", title: "T")
        var parsed = ParsedEpisode(guid: "g", title: "T")
        parsed.transcriptUrl = "https://cdn.example.com/t.html"
        parsed.transcriptType = "text/html"

        FeedMetadataMapper.apply(parsed, to: episode)

        XCTAssertEqual(episode.transcriptUrl, "https://cdn.example.com/t.html")
        XCTAssertEqual(episode.transcriptType, "text/html")
    }

    func test_EDGE_doesNotClobberTranscript_whenFeedOmitsIt() {
        let episode = Episode(guid: "g", title: "T")
        episode.transcriptUrl = "https://cdn.example.com/existing.html"
        let parsed = ParsedEpisode(guid: "g", title: "T")  // no transcript

        FeedMetadataMapper.apply(parsed, to: episode)

        XCTAssertEqual(episode.transcriptUrl, "https://cdn.example.com/existing.html",
                       "Preserves today's additive-only behavior — clearing is tracked separately")
    }

    /// Stored titles were never refreshed, so an episode first saved under a bad parse
    /// (libsyn's double-escaped `<itunes:title>`: "Early &amp; AI") kept it forever.
    func test_refreshesEpisodeTitle_butNeverBlanksIt() {
        let cases: [(name: String, stored: String, parsed: String, expected: String)] = [
            ("feed title replaces a stale one", "Early &amp; AI", "Early & AI", "Early & AI"),
            ("EDGE: an empty parsed title keeps the stored one", "Early & AI", "", "Early & AI"),
        ]
        for c in cases {
            let episode = Episode(guid: "g", title: c.stored)

            FeedMetadataMapper.apply(ParsedEpisode(guid: "g", title: c.parsed), to: episode)

            XCTAssertEqual(episode.title, c.expected, c.name)
        }
    }

    func test_appliesPodcastMetadata() {
        let podcast = Podcast(url: "https://example.com/f", title: "P")
        var parsed = ParsedPodcast(title: "P")
        parsed.language = "en"
        parsed.explicit = true

        FeedMetadataMapper.apply(parsed, to: podcast)

        XCTAssertEqual(podcast.language, "en")
        XCTAssertEqual(podcast.explicit, true)
    }

    // MARK: - podcast:person

    private let ada = FeedPerson(name: "Ada", role: "host", group: "cast", img: nil, href: "https://example.com/a")!
    private let bob = FeedPerson(name: "Bob", role: "guest", group: nil, img: nil, href: nil)!

    func test_apply_mapsPersons_andClearsThemWhenTheFeedDrops() throws {
        let podcast = Podcast(url: "https://example.com/f", title: "P")
        let episode = Episode(guid: "g", title: "T")
        var parsedPodcast = ParsedPodcast(title: "P")
        parsedPodcast.persons = [ada]
        var parsedEpisode = ParsedEpisode(guid: "g", title: "T")
        parsedEpisode.persons = [ada, bob]

        FeedMetadataMapper.apply(parsedPodcast, to: podcast)
        FeedMetadataMapper.apply(parsedEpisode, to: episode)
        XCTAssertEqual(FeedPerson.decode(podcast.personsJSON), [ada])
        XCTAssertEqual(FeedPerson.decode(episode.personsJSON), [ada, bob])

        // The feed dropped its credits: they go with it.
        FeedMetadataMapper.apply(ParsedPodcast(title: "P"), to: podcast)
        FeedMetadataMapper.apply(ParsedEpisode(guid: "g", title: "T"), to: episode)
        XCTAssertNil(podcast.personsJSON)
        XCTAssertNil(episode.personsJSON)
    }

    /// Core Data dirties a row on any setter call, so "no change" is the absence of a write. An @Model setter
    /// notifies the Observation registrar on every call, equal value or not, which makes a write observable.
    func test_apply_samePersons_isNoChange() {
        let podcast = Podcast(url: "https://example.com/f", title: "P")
        let episode = Episode(guid: "g", title: "T")
        var parsedPodcast = ParsedPodcast(title: "P")
        parsedPodcast.persons = [ada]
        var parsedEpisode = ParsedEpisode(guid: "g", title: "T")
        parsedEpisode.persons = [ada, bob]
        FeedMetadataMapper.apply(parsedPodcast, to: podcast)
        FeedMetadataMapper.apply(parsedEpisode, to: episode)

        func writes(_ read: () -> Void, _ write: () -> Void) -> Bool {
            let fired = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking(read, onChange: { fired.withLock { $0 = true } })
            write()
            return fired.withLock { $0 }
        }
        XCTAssertFalse(writes({ _ = podcast.personsJSON },
                              { FeedMetadataMapper.apply(parsedPodcast, to: podcast) }),
                       "identical persons must not be assigned again (podcast)")
        XCTAssertFalse(writes({ _ = episode.personsJSON },
                              { FeedMetadataMapper.apply(parsedEpisode, to: episode) }),
                       "identical persons must not be assigned again (episode)")

        // Control: a genuine change is observed, so the probe above can fail.
        parsedPodcast.persons = [bob]
        XCTAssertTrue(writes({ _ = podcast.personsJSON },
                             { FeedMetadataMapper.apply(parsedPodcast, to: podcast) }))
    }
}
