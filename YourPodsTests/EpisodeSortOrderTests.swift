import XCTest
import SwiftData
@testable import YourPods

/// Per-podcast episode sort order.
///
/// The app only ever showed newest-first. That is right for an episodic show
/// and wrong for a serial one: "The History of Rome" is meant to be heard from
/// episode 1, so its detail screen opened on the *end* of the story.
///
/// Four orders, chosen per podcast and synced with the rest of that podcast's
/// Listening Profile.
@MainActor
final class EpisodeSortOrderTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcast: Podcast!

    override func setUp() async throws {
        try await super.setUp()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        podcast = Podcast(url: "https://example.com/feed", title: "Test Pod")
        context.insert(podcast)
    }

    override func tearDown() async throws {
        podcast = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    /// Fixed rather than `Date()`: two episodes built "1 day ago" from two
    /// separate `Date()` calls differ by microseconds, so a test meaning to
    /// create a genuine tie silently creates an ordered pair instead — and the
    /// totality test below would then prove nothing about tie-breaking.
    private static let referenceDate = Date(timeIntervalSince1970: 1_700_000_000)

    /// `daysAgo` 0 is the reference instant, 1 is a day before it — so a
    /// *larger* daysAgo is older.
    @discardableResult
    private func makeEpisode(
        _ guid: String,
        daysAgo: Int? = nil,
        season: Int? = nil,
        number: Double? = nil,
        played: Bool = false,
        feedIndex: Int? = nil
    ) -> Episode {
        let ep = Episode(guid: guid, title: guid)
        if let daysAgo {
            ep.pubDate = Calendar.current.date(byAdding: .day, value: -daysAgo, to: Self.referenceDate)
        }
        ep.seasonNumber = season
        ep.episodeNumber = number
        ep.isPlayed = played
        ep.feedItemIndex = feedIndex
        ep.podcast = podcast
        context.insert(ep)
        podcast.episodes.append(ep)
        return ep
    }

    private func order(_ episodes: [Episode], _ sort: EpisodeSortOrder) -> [String] {
        EpisodeOrdering.sorted(episodes, by: sort).map(\.guid)
    }

    // MARK: - Newest first (the existing behaviour, now one option among four)

    func test_newestFirst_matchesTheExistingFeedOrder() {
        let eps = [makeEpisode("a", daysAgo: 2), makeEpisode("b", daysAgo: 0), makeEpisode("c", daysAgo: 1)]

        XCTAssertEqual(order(eps, .newestFirst), ["b", "c", "a"])
        XCTAssertEqual(order(eps, .newestFirst), eps.sorted(by: episodesByFeedOrder).map(\.guid),
                       "newestFirst must stay bit-identical to the order every other screen uses")
    }

    /// The default when a podcast has expressed no preference — the app must
    /// not change what existing users see on upgrade.
    func test_defaultOrder_isNewestFirst() {
        XCTAssertEqual(EpisodeSortOrder.default, .newestFirst)
        XCTAssertEqual(PodcastSettings().episodeSortOrder, nil,
                       "nil means 'never chosen', which resolves to the default")
        XCTAssertEqual(PodcastSettings().resolvedEpisodeSortOrder, .newestFirst)
    }

    // MARK: - Oldest first (the reported need)

    func test_oldestFirst_isTheExactInverseOfNewestFirst() {
        let eps = [makeEpisode("a", daysAgo: 2), makeEpisode("b", daysAgo: 0), makeEpisode("c", daysAgo: 1)]

        XCTAssertEqual(order(eps, .oldestFirst), ["a", "c", "b"])
        XCTAssertEqual(order(eps, .oldestFirst), order(eps, .newestFirst).reversed(),
                       "the two date orders must be exact inverses, so no episode can sit in the same relative place under both")
    }

    /// EDGE: an episode with no pubDate sorts last under newestFirst, so the
    /// exact inverse puts it first. Pinned deliberately — it is a consequence
    /// of the inverse guarantee above, not an accident.
    func test_oldestFirst_putsUndatedEpisodesFirst() {
        let eps = [makeEpisode("dated", daysAgo: 1), makeEpisode("undated")]

        XCTAssertEqual(order(eps, .newestFirst), ["dated", "undated"])
        XCTAssertEqual(order(eps, .oldestFirst), ["undated", "dated"])
    }

    // MARK: - Season & episode number

    func test_seasonEpisode_ordersBySeasonThenEpisodeAscending() {
        let eps = [
            makeEpisode("s2e1", daysAgo: 0, season: 2, number: 1),
            makeEpisode("s1e2", daysAgo: 1, season: 1, number: 2),
            makeEpisode("s1e10", daysAgo: 2, season: 1, number: 10),
            makeEpisode("s1e1", daysAgo: 3, season: 1, number: 1),
        ]

        XCTAssertEqual(order(eps, .seasonEpisode), ["s1e1", "s1e2", "s1e10", "s2e1"],
                       "episode 10 must follow episode 2, not sort between 1 and 2 as a string would")
    }

    /// The show that prompted this has no season tags at all — every episode
    /// carries a bare number. Season must not collapse that into feed order.
    func test_seasonEpisode_ordersByNumberAlone_whenNoSeasonsAreTagged() {
        let eps = [
            makeEpisode("ep3", daysAgo: 0, number: 3),
            makeEpisode("ep1", daysAgo: 2, number: 1),
            makeEpisode("ep2", daysAgo: 1, number: 2),
        ]

        XCTAssertEqual(order(eps, .seasonEpisode), ["ep1", "ep2", "ep3"])
    }

    /// EDGE: a trailer with no season/number must not wedge itself into the
    /// middle of the run — untagged sorts last, then by date ascending.
    func test_seasonEpisode_sortsUntaggedEpisodesLast_thenOldestFirst() {
        let eps = [
            makeEpisode("trailer-new", daysAgo: 0),
            makeEpisode("s1e1", daysAgo: 5, season: 1, number: 1),
            makeEpisode("trailer-old", daysAgo: 9),
        ]

        XCTAssertEqual(order(eps, .seasonEpisode), ["s1e1", "trailer-old", "trailer-new"])
    }

    // MARK: - Unplayed first

    func test_unplayedFirst_groupsUnplayedAheadOfPlayed() {
        let eps = [
            makeEpisode("played-new", daysAgo: 0, played: true),
            makeEpisode("unplayed-old", daysAgo: 9),
            makeEpisode("played-old", daysAgo: 10, played: true),
            makeEpisode("unplayed-new", daysAgo: 1),
        ]

        XCTAssertEqual(order(eps, .unplayedFirst),
                       ["unplayed-new", "unplayed-old", "played-new", "played-old"],
                       "unplayed ahead of played, and newest-first inside each group")
    }

    // MARK: - Totality

    /// Every order must be a total order: same input, same output, and no
    /// dropped or duplicated episodes. A comparator that ties without a final
    /// tie-break makes `sorted` order-dependent and the list jitter on refresh.
    func test_everyOrder_isTotalAndStable() {
        let eps = [
            makeEpisode("a", daysAgo: 1, season: 1, number: 1),
            makeEpisode("b", daysAgo: 1, season: 1, number: 1),   // full tie with a
            makeEpisode("c"),
            makeEpisode("d"),                                      // full tie with c
        ]

        for sort in EpisodeSortOrder.allCases {
            let first = order(eps, sort)
            let second = order(eps.reversed(), sort)
            XCTAssertEqual(first, second, "\(sort) is not a total order — input order changed the result")
            XCTAssertEqual(Set(first), Set(eps.map(\.guid)), "\(sort) dropped or duplicated an episode")
            XCTAssertEqual(first.count, eps.count, "\(sort) changed the episode count")
        }
    }
}
