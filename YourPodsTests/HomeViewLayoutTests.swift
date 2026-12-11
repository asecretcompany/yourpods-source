import XCTest
@testable import YourPods

/// Tests for the HomeView "Recently Updated" section's episode filtering logic.
/// The limit is now configurable via SettingsManager.recentlyUpdatedLimit (default: 27).
final class HomeViewLayoutTests: XCTestCase {

    // MARK: - Helper: mirrors HomeView.recentEpisodes logic

    /// Pure-logic filter using RecentlyUpdatedFilter directly.
    private func recentEpisodes(
        from episodes: [Episode],
        limit: Int = 27
    ) -> [Episode] {
        RecentlyUpdatedFilter.filter(
            episodes: episodes,
            preferences: .init(total: limit),
            surface: .home,
            isHidden: { _ in false }
        ).episodes
    }

    /// Convenience: create a test Episode with minimal fields.
    private func makeEpisode(
        guid: String,
        title: String = "Episode",
        podcastUrl: String = "feed-a",
        pubDate: Date? = nil,
        isPlayed: Bool = false,
        isInteracted: Bool = false
    ) -> Episode {
        let ep = Episode(guid: guid, title: title, pubDate: pubDate)
        ep.isPlayed = isPlayed
        ep.isInteracted = isInteracted
        let podcast = Podcast(url: podcastUrl, title: "Pod")
        ep.podcast = podcast
        return ep
    }

    // MARK: - Limit

    func test_recentlyUpdatedLimit_defaultIs27() {
        let settings = SettingsManager(defaults: UserDefaults(suiteName: "HomeViewLayoutTest")!)
        XCTAssertEqual(settings.recentlyUpdatedLimit, 27,
                       "Default recently updated limit should be 27")
    }

    func test_recentEpisodes_capsAtLimit() {
        let now = Date()
        let episodes = (0..<35).map { i in
            makeEpisode(
                guid: "ep-\(i)",
                podcastUrl: "feed-\(i)",
                pubDate: Calendar.current.date(byAdding: .day, value: -i, to: now)
            )
        }
        let result = recentEpisodes(from: episodes, limit: 27)
        XCTAssertEqual(result.count, 27, "Should cap at the configured limit")
    }

    func test_recentEpisodes_returnsAllWhenBelowLimit() {
        let now = Date()
        let episodes = (0..<5).map { i in
            makeEpisode(
                guid: "ep-\(i)",
                podcastUrl: "feed-\(i)",
                pubDate: Calendar.current.date(byAdding: .day, value: -i, to: now)
            )
        }
        let result = recentEpisodes(from: episodes)
        XCTAssertEqual(result.count, 5, "Should return all episodes when below limit")
    }

    func test_recentEpisodes_sortedNewestFirst() {
        let now = Date()
        let episodes = [
            makeEpisode(guid: "old", pubDate: Calendar.current.date(byAdding: .day, value: -3, to: now)),
            makeEpisode(guid: "recent", podcastUrl: "feed-b", pubDate: Calendar.current.date(byAdding: .day, value: -1, to: now)),
            makeEpisode(guid: "mid", podcastUrl: "feed-c", pubDate: Calendar.current.date(byAdding: .day, value: -2, to: now)),
        ]
        let result = recentEpisodes(from: episodes)
        XCTAssertEqual(result.map(\.guid), ["recent", "mid", "old"], "Should be newest first")
    }

    func test_recentEpisodes_excludesPlayedAndInteracted() {
        let now = Date()
        let episodes = [
            makeEpisode(guid: "a", podcastUrl: "feed-a", pubDate: now, isPlayed: true),
            makeEpisode(guid: "b", podcastUrl: "feed-b", pubDate: now, isInteracted: true),
            makeEpisode(guid: "c", podcastUrl: "feed-c", pubDate: now),
        ]
        let result = recentEpisodes(from: episodes)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.guid, "c")
    }

    // MARK: - RecentGridLayout (width-aware height calculation)

    /// Regression: 3 episodes at standard iPhone width (393pt) needs 2 rows, not 1.
    /// This is the exact scenario that caused the overlap bug.
    func test_gridHeight_3episodes_standardiPhoneWidth_isTwoRows() {
        let height = RecentGridLayout.gridHeight(episodeCount: 3, availableWidth: 393)
        let expectedTwoRowHeight = (RecentGridLayout.rowHeight() * 2) + RecentGridLayout.rowSpacing
        XCTAssertEqual(height, expectedTwoRowHeight,
                       "3 episodes at 393pt width should produce 2-row height (354), not 1-row (170)")
    }

    func test_columnsPerRow_standardiPhone() {
        // 393 - 32 = 361 usable; 361 / 122 = 2.95 → 2 columns
        let cols = RecentGridLayout.columnsPerRow(availableWidth: 393)
        XCTAssertEqual(cols, 2, "Standard iPhone width should fit 2 columns")
    }

    func test_columnsPerRow_iPad() {
        // 1024 - 32 = 992 usable; 992 / 122 = 8.1 → 8 columns
        let cols = RecentGridLayout.columnsPerRow(availableWidth: 1024)
        XCTAssertEqual(cols, 8, "iPad width should fit 8 columns")
    }

    func test_gridHeight_2episodes_is1Row() {
        // 2 episodes in 2 columns = 1 row
        let height = RecentGridLayout.gridHeight(episodeCount: 2, availableWidth: 393)
        XCTAssertEqual(height, RecentGridLayout.rowHeight(),
                       "2 episodes at iPhone width should be 1 row (170)")
    }

    func test_gridHeight_5episodes_is2Rows() {
        // 5 episodes in 2 columns = 3 rows, capped at 2
        let height = RecentGridLayout.gridHeight(episodeCount: 5, availableWidth: 393)
        let expectedTwoRowHeight = (RecentGridLayout.rowHeight() * 2) + RecentGridLayout.rowSpacing
        XCTAssertEqual(height, expectedTwoRowHeight,
                       "5 episodes at iPhone width should be 2-row height (354)")
    }

    func test_fitsOnScreen_threshold() {
        // At 393pt: 2 cols × 2 rows = 4 items max
        XCTAssertTrue(RecentGridLayout.fitsOnScreen(episodeCount: 4, availableWidth: 393),
                      "4 episodes should fit on screen at iPhone width")
        XCTAssertFalse(RecentGridLayout.fitsOnScreen(episodeCount: 5, availableWidth: 393),
                       "5 episodes should NOT fit on screen at iPhone width")
    }

    // MARK: - `body` computes `recentFilterResult` once per pass
    //
    // `recentFilterResult` is a computed property — every *access* re-runs
    // `RecentlyUpdatedFilter.filter` (a full-library scan), not a cache.
    // `body` used to read it indirectly a combined 5 times per single render
    // (via `recentEpisodes` at three call sites and `overflowCount` at two),
    // so one render re-filtered the whole library 5 times over. SwiftUI view
    // bodies aren't directly assertable here without rendering the full view
    // — HomeView has six `@Environment` dependencies, and this codebase's own
    // precedent (`ChapterArtworkViewTests`) is to pin this kind of thing at
    // the source level rather than risk the documented SwiftUI env-trap crash
    // class for a render that buys no additional confidence. This test reads
    // `body`'s own source (via brace-matched extraction, not a fixed line
    // range, so it can't silently go stale on unrelated edits) and counts
    // whole-word references to the old re-evaluating accessor names —
    // each such reference is a real re-invocation of
    // `RecentlyUpdatedFilter.filter` at runtime.
    //
    // Review found this only pinned a *proxy*: it never asserted
    // that `recentFilterResult` itself — the property that actually triggers
    // the filter — is read exactly once. A regression that reads
    // `recentFilterResult` directly two-or-more times in `body` (without
    // reintroducing the deleted `recentEpisodes`/`overflowCount` names) would
    // reproduce the exact multi-pass bug and sail through as a false green.
    // Added that assertion below, proven by mutation (see the test's own
    // history — a second direct read was temporarily added to confirm this
    // now catches it; never proven by renaming/deleting the thing under test).
    func test_body_readsRecentFilterResultOnlyOnce_notPerAccessor() throws {
        let body = try Self.homeViewBodySource()

        // Bare-identifier occurrences only (a leading `.` — i.e. `result.overflowCount`
        // — is excluded): `RecentlyUpdatedFilter.FilterResult.overflowCount` shares its
        // name with the old re-evaluating `overflowCount` accessor by coincidence, and
        // reading it off a single bound `result` is exactly the fix, not the bug.
        let recentEpisodesHits = Self.countBareWholeWordOccurrences(of: "recentEpisodes", in: body)
        let overflowCountHits = Self.countBareWholeWordOccurrences(of: "overflowCount", in: body)

        XCTAssertEqual(
            recentEpisodesHits + overflowCountHits, 0,
            "body must bind `recentFilterResult` once (`let result = recentFilterResult`) " +
            "and read `result.episodes` / `result.overflowCount` from that single binding, " +
            "not re-invoke the recomputing `recentEpisodes`/`overflowCount` accessors on every " +
            "access — found \(recentEpisodesHits) reference(s) to `recentEpisodes` and " +
            "\(overflowCountHits) to `overflowCount` still inside body"
        )

        // Pin the actual trigger, not just its old proxies. Without this,
        // a `body` that reads `recentFilterResult` directly N times (skipping
        // the deleted accessors entirely) would pass the assertion above
        // while still re-running the full-library filter N times per render.
        let recentFilterResultHits = Self.countBareWholeWordOccurrences(of: "recentFilterResult", in: body)
        XCTAssertEqual(
            recentFilterResultHits, 1,
            "body must read `recentFilterResult` exactly once (bound to `let result`) — " +
            "found \(recentFilterResultHits) reference(s) inside body"
        )
    }

    // MARK: - Source helpers

    /// Isolates the `var body: some View { ... }` property's text via brace
    /// matching — a fixed line range would silently go stale on any edit
    /// above it in a 600+ line file — then strips whole-line `//` comments,
    /// matching `ChapterArtworkViewTests.chapterListSheetSource()`'s
    /// precedent. Load-bearing here, not just hygiene: `body` carries doc
    /// comments that mention `recentFilterResult` in prose (e.g. "Bind once —
    /// see `recentFilterResult`'s doc comment"), which would otherwise
    /// over-count the assertion below and turn a correct fix into a false
    /// failure. Comments are stripped from the already brace-matched text,
    /// not the whole file first, so a stray `{`/`}` inside a comment can
    /// never perturb where `body` is judged to start or end. Same known,
    /// accepted gap as the precedent: a trailing `//` on an otherwise-real
    /// code line, and `/* … */` block comments, are not handled.
    ///
    /// A refactor moved `recentFilterResult` and the `body` that reads it out of
    /// `HomeView` and into `RecentlyUpdatedSection` (an earlier tracked-scope
    /// fix, generalized one level up — see `HomeSectionScopeTests`). The
    /// single-read invariant this class pins now lives there, so this helper
    /// reads that file. The name is kept (only one caller) rather than
    /// churning every call site for a rename with no behavior change.
    private static func homeViewBodySource() throws -> String {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let path = repoRoot.appendingPathComponent("YourPods/YourPods/Views/Home/RecentlyUpdatedSection.swift")
        let fullSource = try String(contentsOf: path, encoding: .utf8)

        guard let markerRange = fullSource.range(of: "var body: some View {") else {
            throw HomeViewSourceError.markerNotFound("var body: some View {")
        }
        var depth = 1
        var index = markerRange.upperBound
        let bodyStart = index
        while depth > 0, index < fullSource.endIndex {
            let ch = fullSource[index]
            if ch == "{" { depth += 1 }
            if ch == "}" { depth -= 1 }
            index = fullSource.index(after: index)
        }
        guard depth == 0 else {
            throw HomeViewSourceError.unbalancedBraces
        }
        let rawBody = String(fullSource[bodyStart..<index])
        return rawBody
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// Whole-word occurrence count via NSRegularExpression `\b` boundaries and
    /// a negative lookbehind for a leading `.` — distinguishes the bare
    /// `recentEpisodes`/`overflowCount` identifiers (the old re-evaluating
    /// accessors) both from `recentEpisodesGrid(...)`, which shares a
    /// substring but is a distinct, unrelated call, and from `result.episodes`
    /// / `result.overflowCount` member access on the bound `FilterResult`,
    /// which is the fix.
    private static func countBareWholeWordOccurrences(of word: String, in text: String) -> Int {
        let pattern = "(?<!\\.)\\b\(NSRegularExpression.escapedPattern(for: word))\\b"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return 0 }
        let range = NSRange(text.startIndex..., in: text)
        return regex.numberOfMatches(in: text, range: range)
    }

    private enum HomeViewSourceError: Error {
        case markerNotFound(String)
        case unbalancedBraces
    }
}
