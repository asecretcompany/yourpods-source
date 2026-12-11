import XCTest
@testable import YourPods

final class LibraryEpisodeListTests: XCTestCase {

    private func ep(_ guid: String, daysAgo: Int, isPlayed: Bool = false,
                    isStale: Bool = false, title: String = "Episode") -> Episode {
        let d = Date(timeIntervalSince1970: 1_700_000_000).addingTimeInterval(TimeInterval(-daysAgo * 86_400))
        let e = Episode(guid: guid, title: title, pubDate: d)
        e.isPlayed = isPlayed
        e.isStale = isStale
        return e
    }

    private let none: (String) -> Bool = { _ in false }

    // Newest-first ordering across shows.
    func test_all_sortsNewestFirst_excludesStale() {
        let eps = [ep("a", daysAgo: 5), ep("b", daysAgo: 1), ep("c", daysAgo: 3), ep("stale", daysAgo: 0, isStale: true)]
        let r = LibraryEpisodeList.build(episodes: eps, filter: .all,
                                         isDownloaded: none, isHidden: none, isFavorite: none)
        XCTAssertEqual(r.episodes.map(\.guid), ["b", "c", "a"])
        XCTAssertEqual(r.overflowCount, 0)
    }

    // Unplayed uses the shared predicate.
    func test_unplayed_dropsPlayed() {
        let eps = [ep("u", daysAgo: 1), ep("p", daysAgo: 2, isPlayed: true)]
        let r = LibraryEpisodeList.build(episodes: eps, filter: .unplayed,
                                         isDownloaded: none, isHidden: none, isFavorite: none)
        XCTAssertEqual(r.episodes.map(\.guid), ["u"])
    }

    func test_downloaded_usesClosure() {
        let eps = [ep("d", daysAgo: 1), ep("x", daysAgo: 2)]
        let r = LibraryEpisodeList.build(episodes: eps, filter: .downloaded,
                                         isDownloaded: { $0 == "d" }, isHidden: none, isFavorite: none)
        XCTAssertEqual(r.episodes.map(\.guid), ["d"])
    }

    /// In Progress reads the episode's own playhead, not the sync action map.
    func test_inProgress_usesPlayhead() {
        let started = ep("i", daysAgo: 1)
        started.listenedSeconds = 60
        let r = LibraryEpisodeList.build(episodes: [started, ep("x", daysAgo: 2)], filter: .inProgress,
                                         isDownloaded: none, isHidden: none, isFavorite: none)
        XCTAssertEqual(r.episodes.map(\.guid), ["i"])
    }

    func test_groups_returnsEmpty() {
        let r = LibraryEpisodeList.build(episodes: [ep("a", daysAgo: 1)], filter: .groups,
                                         isDownloaded: none, isHidden: none, isFavorite: none)
        XCTAssertTrue(r.episodes.isEmpty, "Groups has no episode lens")
    }

    // Cap + overflow.
    func test_capLimitsAndReportsOverflow() {
        let eps = (0..<10).map { ep("e\($0)", daysAgo: $0) }  // e0 newest
        let r = LibraryEpisodeList.build(episodes: eps, filter: .all, cap: 4,
                                         isDownloaded: none, isHidden: none, isFavorite: none)
        XCTAssertEqual(r.episodes.map(\.guid), ["e0", "e1", "e2", "e3"])
        XCTAssertEqual(r.overflowCount, 6)
    }

    func test_noOverflow_whenUnderCap() {
        let eps = [ep("a", daysAgo: 1), ep("b", daysAgo: 2)]
        let r = LibraryEpisodeList.build(episodes: eps, filter: .all, cap: 10,
                                         isDownloaded: none, isHidden: none, isFavorite: none)
        XCTAssertEqual(r.overflowCount, 0)
    }

    // Title query filters before the cap; matches title or podcast title (nil-safe).
    func test_titleQuery_filtersByTitle() {
        let eps = [ep("a", daysAgo: 1, title: "Swift Talk"), ep("b", daysAgo: 2, title: "Cooking Hour")]
        let r = LibraryEpisodeList.build(episodes: eps, filter: .all, titleQuery: "swift",
                                         isDownloaded: none, isHidden: none, isFavorite: none)
        XCTAssertEqual(r.episodes.map(\.guid), ["a"])
    }

    // Hidden episodes are excluded from the episode lens (respect the user's hide action).
    func test_excludesHiddenEpisodes() {
        let eps = [ep("v", daysAgo: 1), ep("h", daysAgo: 2)]
        let r = LibraryEpisodeList.build(episodes: eps, filter: .all,
                                         isDownloaded: none,
                                         isHidden: { $0 == "h" },
                                         isFavorite: { _ in false })
        XCTAssertEqual(r.episodes.map(\.guid), ["v"], "Hidden episode must not appear in the episode lens")
    }

    // Hidden gates out an episode even when it matches the active filter.
    func test_hiddenExcluded_evenWhenMatchingFilter() {
        let eps = [ep("d", daysAgo: 1), ep("dh", daysAgo: 2)]
        let r = LibraryEpisodeList.build(episodes: eps, filter: .downloaded,
                                         isDownloaded: { _ in true },
                                         isHidden: { $0 == "dh" },
                                         isFavorite: { _ in false })
        XCTAssertEqual(r.episodes.map(\.guid), ["d"], "Hidden gates out episodes even when they match the filter")
    }

    // An isHidden that hides nothing drops nothing.
    func test_isHiddenNone_dropsNothing() {
        let eps = [ep("a", daysAgo: 1), ep("b", daysAgo: 2)]
        let r = LibraryEpisodeList.build(episodes: eps, filter: .all,
                                         isDownloaded: none, isHidden: none, isFavorite: none)
        XCTAssertEqual(r.episodes.map(\.guid), ["a", "b"], "An isHidden that hides nothing must not drop anything")
    }

    /// The reported bug, seen through the episode lens: played episodes stayed on the
    /// In Progress list forever because the lens asked only "is there an action row?",
    /// and a completed episode has one. In Progress means started-not-finished.
    func test_inProgress_dropsPlayedEpisodes() {
        let started = ep("started", daysAgo: 1)
        started.listenedSeconds = 300
        let finished = ep("finished", daysAgo: 2, isPlayed: true)
        finished.listenedSeconds = 1_800
        let untouched = ep("untouched", daysAgo: 3)
        let r = LibraryEpisodeList.build(episodes: [started, finished, untouched], filter: .inProgress,
                                         isDownloaded: none, isHidden: none, isFavorite: none)
        XCTAssertEqual(r.episodes.map(\.guid), ["started"],
                       "In Progress is started-not-finished — a completed episode must fall off")
    }

    // MARK: - Lens parity (the episode-lens design)

    /// The podcast lens asks "does any episode of this show match?", the episode lens
    /// "which episodes match?" — both through `matches`, so the rule is pinned once
    /// here. Hiding must gate an episode out of *every* episode-backed filter:
    /// Downloaded and In Progress used to skip the hide check in the podcast lens, so
    /// a show whose only download had been shelved still qualified and then opened to
    /// an empty list.
    func test_matches_hiddenGatesEveryEpisodeBackedFilter() {
        for filter in [LibraryView.LibraryFilter.all, .downloaded, .unplayed, .inProgress, .favorites] {
            let e = ep("g", daysAgo: 1)
            e.listenedSeconds = 60
            XCTAssertTrue(LibraryEpisodeList.matches(e, filter: filter,
                                                     isDownloaded: { _ in true }, isHidden: { _ in false },
                                                     isFavorite: { _ in true }),
                          "\(filter) should match this episode while it is visible")
            XCTAssertFalse(LibraryEpisodeList.matches(e, filter: filter,
                                                      isDownloaded: { _ in true }, isHidden: { _ in true },
                                                      isFavorite: { _ in true }),
                           "\(filter) must gate out a hidden episode")
        }
    }

    /// `build` must be `matches` plus query/sort/cap — never a second copy of the rule
    /// that can drift from the one the podcast lens calls.
    func test_build_selectsExactlyWhatTheSharedRuleSelects() {
        let started = ep("s", daysAgo: 1); started.listenedSeconds = 30
        let played  = ep("p", daysAgo: 2, isPlayed: true); played.listenedSeconds = 99
        let stale   = ep("t", daysAgo: 3, isStale: true); stale.listenedSeconds = 30
        let hidden  = ep("h", daysAgo: 4); hidden.listenedSeconds = 30
        let eps = [started, played, stale, hidden]
        let isHidden: (String) -> Bool = { $0 == "h" }
        let downloaded: (String) -> Bool = { _ in true }
        // Deliberately favorites the hidden episode too, so the parity check
        // covers the case where the two axes disagree.
        let favorite: (String) -> Bool = { $0 == "h" || $0 == "started" }

        for filter in [LibraryView.LibraryFilter.all, .downloaded, .unplayed, .inProgress, .groups, .favorites] {
            let built = LibraryEpisodeList
                .build(episodes: eps, filter: filter, isDownloaded: downloaded, isHidden: isHidden,
                       isFavorite: favorite)
                .episodes.map(\.guid).sorted()
            let direct = eps
                .filter { LibraryEpisodeList.matches($0, filter: filter,
                                                     isDownloaded: downloaded, isHidden: isHidden,
                                                     isFavorite: favorite) }
                .map(\.guid).sorted()
            XCTAssertEqual(built, direct,
                           "\(filter): the episode lens must select exactly what the shared rule selects")
        }
    }

    /// UTIL-10 (audit 14.9): equal dates sort the same whatever the input order.
    func test_build_isIndependentOfInputOrder_forEqualPubDates() {
        let a = ep("a", daysAgo: 1), b = ep("b", daysAgo: 1)
        let forward = LibraryEpisodeList.build(episodes: [a, b], filter: .all, isDownloaded: none, isHidden: none, isFavorite: none)
        let backward = LibraryEpisodeList.build(episodes: [b, a], filter: .all, isDownloaded: none, isHidden: none, isFavorite: none)
        XCTAssertEqual(forward.episodes.map(\.guid), backward.episodes.map(\.guid))
        XCTAssertEqual(forward.episodes.map(\.guid), ["a", "b"])
    }

    /// UTIL-11 (audit 14.11): hidden-ness is required, as in the sibling filters.
    func test_build_hasNoDefaultForIsHidden() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Utilities/LibraryEpisodeList.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains("isHidden: (String) -> Bool ="), "a defaulted isHidden lets the next caller surface shelved episodes")
    }
}
