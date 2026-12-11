import XCTest
@testable import YourPods

/// The `filter` and `group` Home sections. Both are capped previews over the
/// same helpers the Library uses, so the filtering rules cannot drift between
/// the two screens.
final class HomeEpisodeSectionTests: XCTestCase {

    private func makeEpisode(guid: String, podcastUrl: String = "feed-a", daysAgo: Int = 0,
                             isPlayed: Bool = false, isStale: Bool = false) -> Episode {
        let date = Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date())
        let ep = Episode(guid: guid, title: "Episode \(guid)", pubDate: date)
        ep.isPlayed = isPlayed
        ep.isStale = isStale
        let podcast = Podcast(url: podcastUrl, title: "Pod \(podcastUrl)")
        ep.podcast = podcast
        return ep
    }

    private func preview(_ source: HomeEpisodeSource,
                         episodes: [Episode],
                         groupPodcastUrls: Set<String> = [],
                         downloaded: Set<String> = []) -> [Episode] {
        HomeEpisodeSource.preview(
            episodes: episodes,
            source: source,
            groupPodcastUrls: groupPodcastUrls,
            isDownloaded: { downloaded.contains($0) },
            isHidden: { _ in false },
            isFavorite: { _ in false }
        )
    }

    // MARK: - Cap

    func test_preview_capsAtFive() {
        let episodes = (0..<20).map { makeEpisode(guid: "e\($0)", daysAgo: $0) }
        XCTAssertEqual(preview(.filter(.unplayed), episodes: episodes).count, HomeEpisodeSource.previewCap)
        XCTAssertEqual(HomeEpisodeSource.previewCap, 5)
    }

    func test_preview_returnsNewestFirst() {
        let episodes = [makeEpisode(guid: "old", daysAgo: 10), makeEpisode(guid: "new", daysAgo: 1)]
        XCTAssertEqual(preview(.filter(.unplayed), episodes: episodes).map(\.guid), ["new", "old"])
    }

    // MARK: - Filter sections use the Library's own predicates

    func test_unplayedFilter_excludesPlayedEpisodes() {
        let episodes = [makeEpisode(guid: "a"), makeEpisode(guid: "b", isPlayed: true)]
        XCTAssertEqual(preview(.filter(.unplayed), episodes: episodes).map(\.guid), ["a"])
    }

    func test_downloadedFilter_includesOnlyDownloads() {
        let episodes = [makeEpisode(guid: "a"), makeEpisode(guid: "b")]
        XCTAssertEqual(preview(.filter(.downloaded), episodes: episodes, downloaded: ["b"]).map(\.guid), ["b"])
    }

    /// Home's In Progress section shares the Library's rule, so a finished episode
    /// falls off here too — it used to include anything with an action row, which a
    /// completed episode always has.
    func test_inProgressFilter_includesOnlyStartedUnfinishedEpisodes() {
        let started = makeEpisode(guid: "a")
        started.listenedSeconds = 90
        let finished = makeEpisode(guid: "b", isPlayed: true)
        finished.listenedSeconds = 1_200
        let untouched = makeEpisode(guid: "c")
        XCTAssertEqual(preview(.filter(.inProgress), episodes: [started, finished, untouched]).map(\.guid), ["a"])
    }

    // MARK: - Group sections

    func test_groupSection_includesOnlyEpisodesFromThatGroupsPodcasts() {
        let episodes = [
            makeEpisode(guid: "in", podcastUrl: "feed-in", daysAgo: 1),
            makeEpisode(guid: "out", podcastUrl: "feed-out", daysAgo: 2)
        ]
        let result = preview(.group(id: "g1"), episodes: episodes, groupPodcastUrls: ["feed-in"])
        XCTAssertEqual(result.map(\.guid), ["in"])
    }

    /// A group with no podcasts assigned resolves to an empty preview — which
    /// the view renders as a one-line empty state, not as nothing at all.
    func test_groupSection_isEmpty_whenTheGroupHasNoPodcasts() {
        let episodes = [makeEpisode(guid: "a")]
        XCTAssertTrue(preview(.group(id: "g1"), episodes: episodes, groupPodcastUrls: []).isEmpty)
    }

    /// A group section shows the group's latest episodes regardless of played
    /// state — it is a lens on the group, not another unplayed filter.
    func test_groupSection_includesPlayedEpisodes() {
        let episodes = [makeEpisode(guid: "played", podcastUrl: "feed-in", isPlayed: true)]
        XCTAssertEqual(preview(.group(id: "g1"), episodes: episodes, groupPodcastUrls: ["feed-in"]).count, 1)
    }

    /// A stale episode is no longer in the podcast's RSS feed — every other
    /// episode-listing path in the app excludes it (`LibraryEpisodeList`,
    /// `EpisodeFilterPredicate`, `RecentlyUpdatedFilter`, `PodcastDetailView`).
    /// Without this guard a stale episode can displace a live one under the
    /// 5-episode cap, and tapping it plays a likely-404 URL.
    func test_groupSection_excludesStaleEpisodes() {
        let episodes = [
            makeEpisode(guid: "live", podcastUrl: "feed-in", daysAgo: 1),
            makeEpisode(guid: "stale", podcastUrl: "feed-in", daysAgo: 0, isStale: true)
        ]
        let result = preview(.group(id: "g1"), episodes: episodes, groupPodcastUrls: ["feed-in"])
        XCTAssertEqual(result.map(\.guid), ["live"])
    }

    /// The group branch draws its own membership and sort rather than
    /// delegating to `LibraryEpisodeList`, so its cap has to be pinned here —
    /// `test_preview_capsAtFive` only exercises the filter branch.
    func test_groupSection_capsAtFive() {
        let episodes = (0..<20).map {
            makeEpisode(guid: "e\($0)", podcastUrl: "feed-in", daysAgo: $0)
        }
        let result = preview(.group(id: "g1"), episodes: episodes, groupPodcastUrls: ["feed-in"])
        XCTAssertEqual(result.count, HomeEpisodeSource.previewCap)
    }

    /// Same reasoning as the cap test above: the group branch's own `.sorted`
    /// is unpinned by the filter-branch tests, since `LibraryFilter.groups`
    /// returns no episodes and never reaches `LibraryEpisodeList`'s sort.
    func test_groupSection_returnsNewestFirst() {
        let episodes = [
            makeEpisode(guid: "old", podcastUrl: "feed-in", daysAgo: 10),
            makeEpisode(guid: "new", podcastUrl: "feed-in", daysAgo: 1)
        ]
        let result = preview(.group(id: "g1"), episodes: episodes, groupPodcastUrls: ["feed-in"])
        XCTAssertEqual(result.map(\.guid), ["new", "old"])
    }

    // MARK: - Hidden episodes

    func test_preview_respectsTheUsersHideAction() {
        let episodes = [makeEpisode(guid: "a"), makeEpisode(guid: "b")]
        let result = HomeEpisodeSource.preview(
            episodes: episodes, source: .filter(.unplayed), groupPodcastUrls: [],
            isDownloaded: { _ in false },
            isHidden: { $0 == "a" },
            isFavorite: { _ in false })
        XCTAssertEqual(result.map(\.guid), ["b"])
    }

    // MARK: - See All routing

    func test_seeAllTarget_forAFilterSection_isThatLibraryFilter() {
        XCTAssertEqual(HomeEpisodeSource.filter(.downloaded).seeAllFilter, .downloaded)
        XCTAssertEqual(HomeEpisodeSource.filter(.inProgress).seeAllFilter, .inProgress)
    }

    /// A group's See All goes to the Groups lens, which is where groups live in
    /// the Library.
    func test_seeAllTarget_forAGroupSection_isTheGroupsLens() {
        XCTAssertEqual(HomeEpisodeSource.group(id: "g1").seeAllFilter, .groups)
    }

    // MARK: - EDGE: empty inputs

    func test_preview_ofNoEpisodes_isEmptyRatherThanTrapping() {
        XCTAssertTrue(preview(.filter(.unplayed), episodes: []).isEmpty)
        XCTAssertTrue(preview(.group(id: "g1"), episodes: [], groupPodcastUrls: ["feed"]).isEmpty)
    }

    /// UTIL-10 (audit 14.9): equal dates sort the same whatever the input order.
    func test_groupSection_isIndependentOfInputOrder_forEqualPubDates() {
        let a = makeEpisode(guid: "a", podcastUrl: "feed-in"), b = makeEpisode(guid: "b", podcastUrl: "feed-in")
        let same = Date(timeIntervalSince1970: 1_700_000_000); a.pubDate = same; b.pubDate = same
        XCTAssertEqual(preview(.group(id: "g1"), episodes: [a, b], groupPodcastUrls: ["feed-in"]).map(\.guid),
                       preview(.group(id: "g1"), episodes: [b, a], groupPodcastUrls: ["feed-in"]).map(\.guid))
    }
}
