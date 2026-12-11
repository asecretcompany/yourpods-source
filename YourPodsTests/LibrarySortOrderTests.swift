import XCTest
import SwiftData
@testable import YourPods

/// Sorting the subscribed podcasts in the Library.
///
/// The Library supported drag-reorder only — `PodcastManager.reorderSubscriptions`
/// writing `Podcast.sortOrder`. Adding sort modes is easy to get wrong in one
/// specific way: if choosing A–Z *renormalises* `sortOrder`, the user's hand-built
/// manual order is destroyed the first time they glance at the alphabetical view,
/// and switching back to Manual returns a list that is now alphabetical forever.
///
/// So the load-bearing claim here is not "A–Z sorts alphabetically" — that one
/// cannot really fail. It is that **Manual survives a round-trip through every
/// other mode**.
@MainActor
final class LibrarySortOrderTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUp() async throws {
        try await super.setUp()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
    }

    override func tearDown() async throws {
        context = nil
        container = nil
        try await super.tearDown()
    }

    // MARK: - The claim that matters

    func test_sortingAlphabetically_doesNotRewriteTheManualOrder() {
        let podcasts = makePodcasts([
            (title: "Zebra Cast", sortOrder: 0),
            (title: "Alpha Show", sortOrder: 1),
            (title: "Mid Roll",   sortOrder: 2),
        ])
        let manualBefore = podcasts.map(\.sortOrder)

        _ = LibrarySort.sorted(podcasts, by: .title)

        XCTAssertEqual(podcasts.map(\.sortOrder), manualBefore,
                       "Sorting the view alphabetically rewrote sortOrder, so the user's "
                       + "hand-built manual order is gone and Manual can never come back.")
    }

    func test_manualOrder_isRecoverable_afterVisitingEveryOtherMode() {
        let podcasts = makePodcasts([
            (title: "Zebra Cast", sortOrder: 0),
            (title: "Alpha Show", sortOrder: 1),
            (title: "Mid Roll",   sortOrder: 2),
        ])
        let expected = LibrarySort.sorted(podcasts, by: .custom).map(\.title)

        for order in LibrarySortOrder.allCases {
            _ = LibrarySort.sorted(podcasts, by: order)
        }

        XCTAssertEqual(LibrarySort.sorted(podcasts, by: .custom).map(\.title), expected,
                       "Manual order did not survive a round-trip through the other modes.")
    }

    // MARK: - Each mode

    func test_manual_ordersBySortOrder() {
        let podcasts = makePodcasts([
            (title: "Third",  sortOrder: 2),
            (title: "First",  sortOrder: 0),
            (title: "Second", sortOrder: 1),
        ])
        XCTAssertEqual(LibrarySort.sorted(podcasts, by: .custom).map(\.title),
                       ["First", "Second", "Third"])
    }

    func test_alphabetical_ordersByTitle() {
        let podcasts = makePodcasts([
            (title: "Zebra Cast", sortOrder: 0),
            (title: "Alpha Show", sortOrder: 1),
            (title: "Mid Roll",   sortOrder: 2),
        ])
        XCTAssertEqual(LibrarySort.sorted(podcasts, by: .title).map(\.title),
                       ["Alpha Show", "Mid Roll", "Zebra Cast"])
    }

    /// EDGE: alphabetical sorting must be case- and diacritic-insensitive, or
    /// "Ähnlich" and "apple" land in surprising places for our five shipped
    /// languages. `localizedStandardCompare` is what Finder uses.
    func test_alphabetical_isCaseAndDiacriticInsensitive() {
        let podcasts = makePodcasts([
            (title: "banana", sortOrder: 0),
            (title: "Ähnlich", sortOrder: 1),
            (title: "Apple",  sortOrder: 2),
        ])
        XCTAssertEqual(LibrarySort.sorted(podcasts, by: .title).map(\.title),
                       ["Ähnlich", "Apple", "banana"],
                       "Alphabetical sorting used a raw byte comparison, so capitals sort "
                       + "before lowercase and accented titles fall off the end.")
    }

    /// EDGE: a title that differs only by leading whitespace must not jump the queue.
    func test_alphabetical_isStable_forEqualTitles() {
        let podcasts = makePodcasts([
            (title: "Same", sortOrder: 5),
            (title: "Same", sortOrder: 1),
        ])
        XCTAssertEqual(LibrarySort.sorted(podcasts, by: .title).map(\.sortOrder),
                       [1, 5],
                       "Equal titles fell back to an unstable order, so the list reshuffles "
                       + "itself between redraws.")
    }

    func test_recentlyUpdated_ordersByNewestEpisode_newestFirst() {
        let old = makePodcast(title: "Stale", sortOrder: 0)
        addEpisode(to: old, guid: "old-1", pubDate: date(2024, 1, 1))
        let fresh = makePodcast(title: "Fresh", sortOrder: 1)
        addEpisode(to: fresh, guid: "new-1", pubDate: date(2026, 8, 1))

        XCTAssertEqual(LibrarySort.sorted([old, fresh], by: .recent).map(\.title),
                       ["Fresh", "Stale"])
    }

    /// EDGE: a podcast with no episodes at all (just subscribed, not yet refreshed)
    /// has no date to sort by. It must not crash and must not displace real shows.
    func test_recentlyUpdated_placesEpisodelessPodcastsLast() {
        let empty = makePodcast(title: "Just Subscribed", sortOrder: 0)
        let hasOne = makePodcast(title: "Has Episodes", sortOrder: 1)
        addEpisode(to: hasOne, guid: "e-1", pubDate: date(2020, 1, 1))

        XCTAssertEqual(LibrarySort.sorted([empty, hasOne], by: .recent).map(\.title),
                       ["Has Episodes", "Just Subscribed"],
                       "A podcast with no episodes sorted above one with real episodes.")
    }

    /// Web's fourth sort is **unplayed count**, not played count — badge-count
    /// order, the "what should I listen to next" view. iOS matches it so the two
    /// platforms mean the same thing by the same word, even though neither syncs
    /// the selection.
    func test_mostUnplayed_ordersByUnplayedEpisodeCount() {
        let mostlyDone = makePodcast(title: "Mostly Done", sortOrder: 0)
        addEpisode(to: mostlyDone, guid: "d-1", pubDate: date(2025, 1, 1), isPlayed: true)
        addEpisode(to: mostlyDone, guid: "d-2", pubDate: date(2025, 1, 2), isPlayed: false)

        let backlog = makePodcast(title: "Backlog", sortOrder: 1)
        addEpisode(to: backlog, guid: "u-1", pubDate: date(2025, 1, 1), isPlayed: false)
        addEpisode(to: backlog, guid: "u-2", pubDate: date(2025, 1, 2), isPlayed: false)
        addEpisode(to: backlog, guid: "u-3", pubDate: date(2025, 1, 3), isPlayed: false)

        XCTAssertEqual(LibrarySort.sorted([mostlyDone, backlog], by: .unplayed).map(\.title),
                       ["Backlog", "Mostly Done"],
                       "Sorted by played count instead of unplayed count — that is web's "
                       + "ordering inverted, so the same menu item means opposite things "
                       + "on the two platforms.")
    }

    // MARK: - Wire safety

    /// `LibrarySortOrder` raw values are persisted, so they are English and stable
    /// — the same rule `LibraryFilter` documents. A rename here is a data break,
    /// not a rename, and the display strings live in `displayName` instead.
    ///
    /// They also match the web app's sort vocabulary exactly. The selection is
    /// device-local and deliberately unsynced — library *manual order* is local by
    /// construction on both platforms (subscriptions are bare URLs on the wire,
    /// there is no `sort_order` column and no reorder endpoint), so syncing the
    /// selection "Manual" without the order would make two devices show visibly
    /// different lists while claiming to agree. Sharing the spelling is what keeps
    /// a future audit from reading the divergence as a porting miss.
    func test_rawValues_matchWebVocabulary() {
        XCTAssertEqual(Set(LibrarySortOrder.allCases.map(\.rawValue)),
                       ["custom", "title", "recent", "unplayed"],
                       "A raw value drifted from the web app's sort vocabulary. These are "
                       + "persisted — renaming one silently resets every user's chosen sort.")
    }

    func test_everyCase_hasANonEmptyDisplayName() {
        for order in LibrarySortOrder.allCases {
            XCTAssertFalse(order.displayName.isEmpty,
                           "\(order.rawValue) has no display name, so the picker renders a blank row.")
        }
    }

    // MARK: - Modern and legacy custom moves

    func test_modernMoveMatchesLegacyMove_forFullAndFilteredCustomLists() throws {
        // Production's order (`PodcastManager.reslottedOrder`): a filtered move reslots the visible
        // rows among the full list, so hidden B keeps its place. Numbering is pinned by
        // PodcastManagerLogicTests.test_reslottedOrder_table.
        let scenarios: [(name: String, initial: [Int], included: [Int], source: Int,
                         destination: Int, legacySource: Int, legacyDestination: Int,
                         titles: [String])] = [
            ("Full", [0, 1, 2, 3], [0, 1, 2, 3], 2, 0, 2, 0, ["C", "A", "B", "D"]),
            ("Filtered", [10, 20, 30, 40], [0, 2, 3], 3, 2, 2, 1, ["A", "B", "D", "C"]),
        ]

        for scenario in scenarios {
            let letters = ["A", "B", "C", "D"]
            let modern = makePodcasts(zip(letters, scenario.initial).map {
                (title: "\(scenario.name) Modern \($0.0)", sortOrder: $0.1)
            })
            let legacy = makePodcasts(zip(letters, scenario.initial).map {
                (title: "\(scenario.name) Legacy \($0.0)", sortOrder: $0.1)
            })
            let modernFiltered = scenario.included.map { modern[$0] }
            let legacyFiltered = scenario.included.map { legacy[$0] }
            let move = try XCTUnwrap(IdentityReorder.arguments(
                moving: [modern[scenario.source].url], before: modern[scenario.destination].url,
                in: modernFiltered.map(\.url)
            ), scenario.name)

            let letter = Dictionary(uniqueKeysWithValues: (modern + legacy).map { ($0.url, String($0.title.suffix(1))) })
            let modernOrder = PodcastManager.reslottedOrder(full: modern.map(\.url), visible: modernFiltered.map(\.url),
                                                            from: move.from, to: move.to)
            let legacyOrder = PodcastManager.reslottedOrder(full: legacy.map(\.url), visible: legacyFiltered.map(\.url),
                                                            from: IndexSet(integer: scenario.legacySource),
                                                            to: scenario.legacyDestination)
            let modernTitles = modernOrder.compactMap { letter[$0] }
            XCTAssertEqual(modernTitles, scenario.titles, scenario.name)
            XCTAssertEqual(modernTitles, legacyOrder.compactMap { letter[$0] }, scenario.name)
        }
    }

    // MARK: - Helpers

    private func makePodcasts(_ specs: [(title: String, sortOrder: Int)]) -> [Podcast] {
        specs.map { makePodcast(title: $0.title, sortOrder: $0.sortOrder) }
    }

    private func makePodcast(title: String, sortOrder: Int) -> Podcast {
        let podcast = Podcast(url: "https://example.com/\(title.replacingOccurrences(of: " ", with: "-")).xml",
                              title: title)
        podcast.sortOrder = sortOrder
        context.insert(podcast)
        return podcast
    }

    private func addEpisode(to podcast: Podcast, guid: String, pubDate: Date, isPlayed: Bool = false) {
        let episode = Episode(guid: guid, title: "Episode \(guid)")
        episode.pubDate = pubDate
        episode.isPlayed = isPlayed
        episode.podcast = podcast
        podcast.episodes.append(episode)
        context.insert(episode)
    }

    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        DateComponents(calendar: .current, year: year, month: month, day: day).date!
    }
}

// MARK: - Sort keys are computed once per podcast (views-other-10)

@MainActor
final class LibrarySortKeyCostTests: XCTestCase {
    private func podcasts(_ count: Int) -> [Podcast] {
        (0..<count).map { Podcast(url: "https://p\($0).example/feed", title: "Show \($0)") }
    }

    /// The key (newest episode date, unplayed count) walks a podcast's whole episode list. The comparator
    /// asked for it on both sides of every comparison, about n log n times over, on each Library render.
    func test_recentlyUpdated_readsEachPodcastsKeyOnce() {
        let list = podcasts(60)
        var reads = 0
        let sorted = LibrarySort.sorted(list, by: .recent, newestEpisodeDate: { podcast in
            reads += 1
            return Date(timeIntervalSince1970: Double(list.firstIndex { $0 === podcast } ?? 0))
        }, unplayedCount: { _ in 0 })
        XCTAssertEqual(reads, list.count)
        XCTAssertEqual(sorted.first?.title, "Show 59", "newest first")
        XCTAssertEqual(sorted.last?.title, "Show 0")
    }

    func test_mostUnplayed_readsEachPodcastsKeyOnce_andKeepsTheTiebreak() {
        let list = podcasts(60)
        for (offset, podcast) in list.enumerated() { podcast.sortOrder = offset }
        var reads = 0
        let sorted = LibrarySort.sorted(list, by: .unplayed, newestEpisodeDate: { _ in nil }, unplayedCount: { podcast in
            reads += 1
            return (list.firstIndex { $0 === podcast } ?? 0) % 3
        })
        XCTAssertEqual(reads, list.count)
        XCTAssertEqual(sorted.prefix(3).map(\.title), ["Show 2", "Show 5", "Show 8"], "most unplayed first, then manual order")
    }

    func test_podcastsWithNoEpisodeDate_sortLast_inManualOrder() {
        let list = podcasts(4)
        for (offset, podcast) in list.enumerated() { podcast.sortOrder = offset }
        let dates: [String: Date] = ["Show 1": Date(timeIntervalSince1970: 5), "Show 3": Date(timeIntervalSince1970: 9)]
        let sorted = LibrarySort.sorted(list, by: .recent, newestEpisodeDate: { dates[$0.title] }, unplayedCount: { _ in 0 })
        XCTAssertEqual(sorted.map(\.title), ["Show 3", "Show 1", "Show 0", "Show 2"])
    }
}
