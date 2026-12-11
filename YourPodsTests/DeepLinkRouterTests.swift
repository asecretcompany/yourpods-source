import XCTest
import os
@testable import YourPods

final class DeepLinkRouterTests: XCTestCase {
    func test_episode_unknownToLibrary_buildsPreviewFromFeed() async {
        let resolver = FakeFeedResolver(episodes: [
            ResolvedEpisode(guid: "g1", title: "Ep 1", audioUrl: "https://cdn/ep.mp3",
                            imageUrl: "https://img/a.jpg", durationSeconds: 1800,
                            description: "d", pubDate: nil)],
            podcast: ResolvedPodcast(title: "Show", author: "Host", logoUrl: "https://img/p.jpg", description: "pd"))
        let router = DeepLinkRouter(resolver: resolver, isEpisodeKnown: { _ in false }, isPodcastKnown: { _ in false })

        let outcome = await router.resolve(.episode(feed: "https://f/show.xml", guid: "g1", audioUrl: "https://cdn/ep.mp3", startSec: 342))
        guard case .previewEpisode(let shared) = outcome else { return XCTFail("expected preview") }
        XCTAssertEqual(shared.guid, "g1"); XCTAssertEqual(shared.title, "Ep 1"); XCTAssertEqual(shared.startSec, 342)
    }

    func test_episode_known_routesToLibraryEpisode() async {
        let resolver = FakeFeedResolver(episodes: [], podcast: nil)
        let router = DeepLinkRouter(resolver: resolver, isEpisodeKnown: { $0 == "g1" }, isPodcastKnown: { _ in false })
        let outcome = await router.resolve(.episode(feed: "f", guid: "g1", audioUrl: "u", startSec: nil))
        XCTAssertEqual(outcome, .knownEpisode(guid: "g1"))
    }

    // MARK: - Clip shares

    /// A clip link to an episode the user does not follow carries its bound into the
    /// preview, which is where the Play Clip button reads it.
    func test_episode_unknownToLibrary_clipLink_carriesTheBoundIntoThePreview() async {
        let resolver = FakeFeedResolver(episodes: [
            ResolvedEpisode(guid: "g1", title: "Ep 1", audioUrl: "https://cdn/ep.mp3",
                            imageUrl: nil, durationSeconds: 1800, description: nil, pubDate: nil)],
            podcast: ResolvedPodcast(title: "Show", author: nil, logoUrl: nil, description: nil))
        let router = DeepLinkRouter(resolver: resolver, isEpisodeKnown: { _ in false }, isPodcastKnown: { _ in false })

        let outcome = await router.resolve(.episode(feed: "f", guid: "g1", audioUrl: "https://cdn/ep.mp3",
                                                    startSec: 83, endSec: 165))
        guard case .previewEpisode(let shared) = outcome else { return XCTFail("expected preview") }
        XCTAssertEqual(shared.startSec, 83)
        XCTAssertEqual(shared.endSec, 165)
        XCTAssertEqual(shared.clipRange, PlaybackClipRange(startSec: 83, endSec: 165))
    }

    /// A clip link to a library episode must not lose its bound on the way to the
    /// episode sheet — the known-episode outcome is the one route that used to drop the
    /// timestamp entirely.
    func test_episode_known_clipLink_carriesTheBound() async {
        let router = DeepLinkRouter(resolver: FakeFeedResolver(episodes: [], podcast: nil),
                                    isEpisodeKnown: { $0 == "g1" }, isPodcastKnown: { _ in false })
        let outcome = await router.resolve(.episode(feed: "f", guid: "g1", audioUrl: "u", startSec: nil, endSec: 90))
        XCTAssertEqual(outcome, .knownEpisode(guid: "g1", clip: PlaybackClipRange(startSec: 0, endSec: 90)))
    }

    // MARK: - Play from

    /// REWRITTEN ON PURPOSE. This was `test_episode_known_timestampLink_isUnchanged`: "a timestamp-only link to a
    /// library episode is exactly today's outcome", asserting `.knownEpisode(guid: "g1")` for `t=342`. That outcome
    /// dropped the timestamp, and Play from changes it: the same link now carries `playFrom: 342`, so the episode sheet
    /// offers "Play from 5:42". Every other row below is an outcome that did not change.
    func test_episode_known_playFromOutcomes() async {
        let router = DeepLinkRouter(resolver: FakeFeedResolver(episodes: [], podcast: nil),
                                    isEpisodeKnown: { $0 == "g1" }, isPodcastKnown: { _ in false })
        let clip = PlaybackClipRange(startSec: 83, endSec: 165)
        let table: [(why: String, link: SharedLink, expected: DeepLinkOutcome)] = [
            ("a timestamp link offers Play from",
             .episode(feed: "f", guid: "g1", audioUrl: "u", startSec: 342), .knownEpisode(guid: "g1", playFrom: 342)),
            ("a honored tEnd is a clip, with no Play from",
             .episode(feed: "f", guid: "g1", audioUrl: "u", startSec: 83, endSec: 165), .knownEpisode(guid: "g1", clip: clip)),
            ("a link without t is the plain outcome",
             .episode(feed: "f", guid: "g1", audioUrl: "u", startSec: nil), .knownEpisode(guid: "g1")),
            ("EDGE: t=0 still offers Play from, because Play resumes instead of starting at 0:00",
             .episode(feed: "f", guid: "g1", audioUrl: "u", startSec: 0), .knownEpisode(guid: "g1", playFrom: 0)),
            ("EDGE: a negative t is no position",
             .episode(feed: "f", guid: "g1", audioUrl: "u", startSec: -5), .knownEpisode(guid: "g1")),
        ]
        for row in table {
            let outcome = await router.resolve(row.link)
            XCTAssertEqual(outcome, row.expected, row.why)
        }
    }

    /// The fourth case: an episode the listener does not follow still gets the preview sheet, which has its own
    /// Play from button.
    func test_episode_unknown_withT_stillPreviews() async {
        let resolver = FakeFeedResolver(episodes: [
            ResolvedEpisode(guid: "g1", title: "Ep 1", audioUrl: "https://cdn/ep.mp3", imageUrl: nil,
                            durationSeconds: 1800, description: nil, pubDate: nil)],
            podcast: ResolvedPodcast(title: "Show", author: nil, logoUrl: nil, description: nil))
        let router = DeepLinkRouter(resolver: resolver, isEpisodeKnown: { _ in false }, isPodcastKnown: { _ in false })

        let outcome = await router.resolve(.episode(feed: "f", guid: "g1", audioUrl: "https://cdn/ep.mp3", startSec: 342))

        guard case .previewEpisode(let shared) = outcome else { return XCTFail("expected the preview sheet, got \(outcome)") }
        XCTAssertEqual(shared.startSec, 342)
    }

    /// Links as a note app opens them: through the parser, so a `tEnd` the parser does not honor degrades to a timestamp.
    func test_Scenario_aLinkFromANote_offersPlayFrom_orAClip_byItsTEnd() async throws {
        let router = DeepLinkRouter(resolver: FakeFeedResolver(episodes: [], podcast: nil),
                                    isEpisodeKnown: { $0 == "g1" }, isPodcastKnown: { _ in false })
        let table: [(why: String, query: String, expected: DeepLinkOutcome)] = [
            ("a timestamp link", "&t=754", .knownEpisode(guid: "g1", playFrom: 754)),
            ("a clip share", "&t=83&tEnd=165", .knownEpisode(guid: "g1", clip: PlaybackClipRange(startSec: 83, endSec: 165))),
            ("a tEnd before t degrades to the timestamp", "&t=754&tEnd=700", .knownEpisode(guid: "g1", playFrom: 754)),
            ("a tEnd that is not a number degrades to the timestamp", "&t=754&tEnd=abc", .knownEpisode(guid: "g1", playFrom: 754)),
            ("no t, no tEnd", "", .knownEpisode(guid: "g1")),
        ]
        for row in table {
            let url = try XCTUnwrap(URL(string: "yourpods://episode?feed=https%3A%2F%2Ff.example%2Fshow.xml&guid=g1" + row.query), row.why)
            let link = try XCTUnwrap(DeepLinkParser.parse(url), row.why)
            let outcome = await router.resolve(link)
            XCTAssertEqual(outcome, row.expected, row.why)
        }
    }

    func test_episode_notInFeed_isFailure() async {
        let resolver = FakeFeedResolver(episodes: [], podcast: ResolvedPodcast(title: "Show", author: nil, logoUrl: nil, description: nil))
        let router = DeepLinkRouter(resolver: resolver, isEpisodeKnown: { _ in false }, isPodcastKnown: { _ in false })
        let outcome = await router.resolve(.episode(feed: "f", guid: "missing", audioUrl: "u", startSec: nil))
        XCTAssertEqual(outcome, .failed)
    }

    func test_podcast_notFound_buildsPreview() async {
        let resolver = FakeFeedResolver(episodes: [], podcast: ResolvedPodcast(title: "Show", author: "Host", logoUrl: "https://img/p.jpg", description: "pd"))
        let router = DeepLinkRouter(resolver: resolver, isEpisodeKnown: { _ in false }, isPodcastKnown: { _ in false })
        let outcome = await router.resolve(.podcast(feed: "https://f/show.xml"))
        guard case .previewPodcast(let shared) = outcome else { return XCTFail("expected preview") }
        XCTAssertEqual(shared.title, "Show")
    }

    // MARK: - Note links: guid XOR url

    /// A feed can list an item with no audio enclosure (a text post, a trailer page) ahead of the episode. A note link names a guid
    /// OR a url, never both, so the side it leaves out is nil, and a nil must never match that item's nil audio address.
    func test_episode_noteLinkForms_matchTheRightFeedItem() async {
        func item(_ guid: String, _ audio: String?) -> ResolvedEpisode {
            ResolvedEpisode(guid: guid, title: guid, audioUrl: audio, imageUrl: nil, durationSeconds: nil, description: nil, pubDate: nil)
        }
        let resolver = FakeFeedResolver(
            episodes: [item("post-1", nil), item("g1", "https://cdn.example/ep.mp3"), item("https://cdn.example/old.mp3", "https://cdn.example/old.mp3")],
            podcast: ResolvedPodcast(title: "Show", author: nil, logoUrl: nil, description: nil))
        let router = DeepLinkRouter(resolver: resolver, isEpisodeKnown: { _ in false }, isPodcastKnown: { _ in false })
        let table: [(why: String, guid: String?, url: String?, expectedGuid: String?)] = [
            ("a guid-only link (iOS's own note) skips the audio-less item ahead of its episode", "g1", nil, "g1"),
            ("a url-only link (the web's, for a guid-less episode) matches by the audio address", nil, "https://cdn.example/ep.mp3", "g1"),
            ("iOS's note for a guid-less item names it by its enclosure, which is its guid", "https://cdn.example/old.mp3", nil, "https://cdn.example/old.mp3"),
            ("EDGE: a guid the feed does not have fails, never the audio-less item", "missing", nil, nil),
            ("EDGE: a link with neither guid nor url fails, never the audio-less item", nil, nil, nil),
        ]
        for row in table {
            let outcome = await router.resolve(.episode(feed: "https://f.example/show.xml", guid: row.guid, audioUrl: row.url, startSec: 754))
            switch (outcome, row.expectedGuid) {
            case (.previewEpisode(let shared), let expected?): XCTAssertEqual(shared.guid, expected, row.why)
            case (.failed, nil): break
            default: XCTFail("\(row.why): got \(outcome)")
            }
        }
    }

    /// The web writes `url=` only for an episode with no guid, and iOS stored that episode's guid as its enclosure URL
    /// (`RSSParserTests.test_anItemWithNoGuid_takesItsLastAudioEnclosureAsItsGuid`). So the library is asked with the url, and the
    /// episode sheet re-resolves that same string through `subscribedEpisode(guid:)`.
    func test_episode_urlOnlyLink_toALibraryEpisode_opensItsPage() async {
        let url = "https://cdn.example/ep.mp3"
        let router = DeepLinkRouter(resolver: FakeFeedResolver(episodes: [], podcast: nil),
                                    isEpisodeKnown: { $0 == url }, isPodcastKnown: { _ in false })
        let table: [(why: String, link: SharedLink, expected: DeepLinkOutcome)] = [
            ("a timestamp link offers Play from",
             .episode(feed: "f", guid: nil, audioUrl: url, startSec: 754), .knownEpisode(guid: url, playFrom: 754)),
            ("EDGE: t=0 still offers Play from",
             .episode(feed: "f", guid: nil, audioUrl: url, startSec: 0), .knownEpisode(guid: url, playFrom: 0)),
            ("a link without t is the plain outcome",
             .episode(feed: "f", guid: nil, audioUrl: url, startSec: nil), .knownEpisode(guid: url)),
            ("a honored tEnd is a clip",
             .episode(feed: "f", guid: nil, audioUrl: url, startSec: 83, endSec: 165),
             .knownEpisode(guid: url, clip: PlaybackClipRange(startSec: 83, endSec: 165))),
            ("EDGE: a link that carries a guid is not retried by its url",
             .episode(feed: "f", guid: "g-unknown", audioUrl: url, startSec: 754), .failed),
        ]
        for row in table {
            let outcome = await router.resolve(row.link)
            XCTAssertEqual(outcome, row.expected, row.why)
        }
    }

    /// A web note link as a note app opens it, after the listener swaps the base for `yourpods://episode?`. Its enclosure
    /// URL has its own query, percent-encoded inside `url=`.
    func test_Scenario_aWebNoteLinkWithOnlyAUrl_opensTheLibraryEpisode_withPlayFrom() async throws {
        let enclosure = "https://cdn.example/ep.mp3?src=feed&id=42"
        let router = DeepLinkRouter(resolver: FakeFeedResolver(episodes: [], podcast: nil),
                                    isEpisodeKnown: { $0 == enclosure }, isPodcastKnown: { _ in false })
        let url = try XCTUnwrap(URL(string:
            "yourpods://episode?feed=https%3A%2F%2Ff.example%2Fshow.xml&url=https%3A%2F%2Fcdn.example%2Fep.mp3%3Fsrc%3Dfeed%26id%3D42&t=754"))
        let link = try XCTUnwrap(DeepLinkParser.parse(url))
        let outcome = await router.resolve(link)
        XCTAssertEqual(outcome, .knownEpisode(guid: enclosure, playFrom: 754))
    }

    // MARK: - Isolation: the library predicates touch SwiftData, so they run on main

    /// Regression (26.9): `resolve` runs off the main actor and used to call the
    /// library predicates synchronously there — a main-context SwiftData fetch on a
    /// background thread for every opened share link.
    func test_libraryPredicates_areEvaluatedOnTheMainThread() async {
        let threads = OSAllocatedUnfairLock(initialState: [Bool]())
        let router = DeepLinkRouter(
            resolver: FakeFeedResolver(episodes: [], podcast: nil),
            isEpisodeKnown: { _ in threads.withLock { $0.append(Thread.isMainThread) }; return true },
            isPodcastKnown: { _ in threads.withLock { $0.append(Thread.isMainThread) }; return true })

        _ = await router.resolve(.episode(feed: "https://example.com/feed", guid: "g1", audioUrl: nil, startSec: nil, endSec: nil))
        _ = await router.resolve(.podcast(feed: "https://example.com/feed"))
        _ = await router.resolve(.episode(feed: "https://example.com/feed", guid: nil, audioUrl: "https://example.com/ep.mp3", startSec: nil, endSec: nil))

        XCTAssertEqual(threads.withLock { $0 }, [true, true, true],
                       "isEpisodeKnown (including a url-only link's) / isPodcastKnown must run on the main thread")
    }
}

struct FakeFeedResolver: FeedResolving {
    let episodes: [ResolvedEpisode]
    let podcast: ResolvedPodcast?
    func resolveFeed(_ feedUrl: String) async -> (podcast: ResolvedPodcast, episodes: [ResolvedEpisode])? {
        guard let podcast else { return nil }
        return (podcast, episodes)
    }
}
