import XCTest
import SwiftData
@testable import YourPods

/// Recently Updated must exclude hidden episodes on the strength of their
/// hidden-ness.
///
/// This is the third site in the same regression class, and the one with the
/// widest blast radius. `RecentlyUpdatedFilter` selects on `!isPlayed` and had
/// no hidden check at all — it never needed one, because hiding used to write
/// `isPlayed = true` and shelved episodes fell out for free.
///
/// Separating the two axes takes that away. An auto-hidden episode is now
/// genuinely unplayed, un-interacted and recent, which is exactly what this
/// filter selects for — so the back catalogue a user shelved would reappear on
/// Home, in `AllRecentEpisodesView`, on the Watch, and in CarPlay, which is the
/// precise outcome auto-hide-on-subscribe exists to prevent.
@MainActor
final class RecentlyUpdatedHiddenExclusionTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcast: Podcast!

    private let now = Date(timeIntervalSince1970: 1_700_000_000)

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

    @discardableResult
    private func makeEpisode(_ guid: String, daysAgo: Int) -> Episode {
        let ep = Episode(guid: guid, title: guid)
        ep.pubDate = Calendar.current.date(byAdding: .day, value: -daysAgo, to: now)
        ep.podcast = podcast
        context.insert(ep)
        podcast.episodes.append(ep)
        return ep
    }

    /// The reported scenario: subscribing hides everything past the newest few.
    /// Those episodes are unplayed and recent, so without a hidden check they
    /// are all still "recently updated".
    func test_hiddenEpisodes_areExcluded() {
        let eps = (0..<10).map { makeEpisode("ep-\($0)", daysAgo: $0) }
        let hidden = Set(eps.dropFirst(3).map(\.guid))

        let result = RecentlyUpdatedFilter.filter(
            episodes: eps,
            preferences: .init(total: 20, perPodcast: 3),
            surface: .home,
            isHidden: { hidden.contains($0.guid) },
            now: now
        )

        XCTAssertEqual(result.episodes.map(\.guid), ["ep-0", "ep-1", "ep-2"],
                       "a shelved back catalogue must not reappear in Recently Updated")
    }

    /// The overflow count drives the "+N others" card, so counting hidden
    /// episodes there advertises episodes the user shelved.
    func test_overflowCount_doesNotCountHiddenEpisodes() {
        let eps = (0..<10).map { makeEpisode("ep-\($0)", daysAgo: $0) }
        let hidden = Set(eps.dropFirst(2).map(\.guid))

        let result = RecentlyUpdatedFilter.filter(
            episodes: eps, limit: 1, isHidden: { hidden.contains($0.guid) }, now: now
        )

        XCTAssertEqual(result.overflowCount, 1,
                       "2 eligible episodes and a limit of 1 leaves 1 other — the 8 hidden ones are not 'others'")
    }

    /// Guards the other direction: the hidden check must not swallow episodes
    /// that are simply visible.
    func test_visibleEpisodes_areStillReturned() {
        let eps = (0..<3).map { makeEpisode("ep-\($0)", daysAgo: $0) }

        let result = RecentlyUpdatedFilter.filter(
            episodes: eps, preferences: .init(total: 20, perPodcast: 3),
            surface: .home, isHidden: { _ in false }, now: now
        )

        XCTAssertEqual(result.episodes.count, 3)
    }

    /// EDGE: a hidden episode the user has genuinely played is excluded once,
    /// not counted twice or resurrected by either rule.
    func test_hiddenAndPlayedEpisode_isExcludedExactlyOnce() {
        let eps = (0..<3).map { makeEpisode("ep-\($0)", daysAgo: $0) }
        eps[1].isPlayed = true

        let result = RecentlyUpdatedFilter.filter(
            episodes: eps, limit: 20, isHidden: { $0.guid == "ep-1" }, now: now
        )

        XCTAssertEqual(result.episodes.map(\.guid), ["ep-0", "ep-2"])
        XCTAssertEqual(result.overflowCount, 0)
    }

    // MARK: - The auto-queue / auto-download path

    /// `PodcastManager.processNewEpisodes` — the shared auto-queue and
    /// auto-download step every orchestrator runs after an RSS refresh — used
    /// the same `!isPlayed` shorthand, so a shelved episode would be queued and
    /// downloaded the moment a refresh saw it. Reachable for a Pro user, whose
    /// hidden state can arrive with the very refresh that discovers the
    /// episode.
    ///
    /// Asserted at the source level rather than by driving the manager:
    /// `PodcastManager.init` stands up a `SyncStore` against the real on-disk
    /// store plus a raw-write probe, and an earlier test class that
    /// built one knocked `SubscriptionDriftTests` over under parallel load. The
    /// alternative — re-declaring the predicate in the test and asserting on
    /// the copy — is worse than useless: it passes whatever production does.
    func test_processNewEpisodes_filtersOutShelvedEpisodes() throws {
        let source = try Self.podcastManagerSource()
        let marker = "let newOnly = episodes.filter { ep in"
        guard let range = source.range(of: marker) else {
            return XCTFail("processNewEpisodes' new-episode filter has moved or been renamed")
        }
        let predicate = String(source[range.upperBound...].prefix(900))

        XCTAssertTrue(
            predicate.contains("episodeActionSync.isHidden(guid: ep.guid)"),
            "processNewEpisodes must skip shelved episodes explicitly — hiding no longer writes "
            + "isPlayed, so the !ep.isPlayed guard no longer catches them and the user's hidden "
            + "back catalogue would be auto-queued and auto-downloaded"
        )
    }

    private static func podcastManagerSource() throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(
            contentsOf: root.appendingPathComponent("YourPods/YourPods/State/PodcastManager.swift"),
            encoding: .utf8
        )
    }
}
