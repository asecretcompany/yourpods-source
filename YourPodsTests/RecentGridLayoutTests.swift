import XCTest
@testable import YourPods

final class RecentGridLayoutTests: XCTestCase {

    // MARK: - Guard: a window is not the screen

    /// No app code sizes a layout from the display.
    ///
    /// The Recently Updated grid set its height from the screen's width while
    /// laying its cards out at the window's width. On an iPhone the two agree.
    /// In a Mac window (the iPad app on macOS), in Split View and in Stage
    /// Manager the window is narrower, so the height reserved fewer rows than
    /// the grid drew, and the extra row sat on top of Downloaded until the
    /// window was widened (seen in a 26.9.0 build on macOS).
    ///
    /// What this can and cannot see: no source test can see a layout. This
    /// pins only that nothing in the app target (which the Mac target shares)
    /// reads the display's size. Comment lines are skipped so prose that names
    /// the API does not count.
    func test_noAppCode_sizesItselfFromTheScreen() throws {
        let appRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods")
        let screenSize = try NSRegularExpression(
            pattern: #"(UIScreen\.main|NSScreen\.main\??|\.screen\??)\.(bounds|nativeBounds|frame|visibleFrame)\b"#)

        var hits: [String] = []
        var scanned = 0
        let files = FileManager.default.enumerator(at: appRoot, includingPropertiesForKeys: nil)
        while let url = files?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            scanned += 1
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() {
                guard !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") else { continue }
                let range = NSRange(line.startIndex..., in: line)
                if screenSize.firstMatch(in: line, range: range) != nil {
                    hits.append("\(url.lastPathComponent):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }

        // A scan that read nothing would pass vacuously.
        XCTAssertGreaterThan(scanned, 100, "expected to scan the app sources at \(appRoot.path)")
        XCTAssertEqual(hits, [],
            "Size from the container (onGeometryChange / GeometryReader), never the display:\n"
            + hits.joined(separator: "\n"))
    }

    // MARK: - Artwork size

    func test_cardWidth_isUnchangedAtDefaultArtwork() {
        XCTAssertEqual(RecentGridLayout.cardWidth(artwork: .default), 110)
    }

    func test_cardWidth_halvesAtSmallArtwork() {
        XCTAssertEqual(RecentGridLayout.cardWidth(artwork: .small), 55)
    }

    func test_rowHeight_isUnchangedAtDefaultArtwork() {
        XCTAssertEqual(RecentGridLayout.rowHeight(artwork: .default), 170)
    }

    /// Small drops the row by exactly the 55pt the card lost, leaving the title
    /// and podcast-name text allowance untouched. A proportional scale would
    /// clip two lines of title at the smaller size.
    func test_rowHeight_dropsByTheCardDelta_atSmallArtwork() {
        let cardDelta = RecentGridLayout.cardWidth(artwork: .default) - RecentGridLayout.cardWidth(artwork: .small)
        XCTAssertEqual(RecentGridLayout.rowHeight(artwork: .small),
                       RecentGridLayout.rowHeight(artwork: .default) - cardDelta)
        XCTAssertEqual(RecentGridLayout.rowHeight(artwork: .small), 115)
    }

    /// Smaller cards mean more columns at the same width — the whole point of
    /// the option.
    func test_columnsPerRow_increasesAtSmallArtwork() {
        let wide = RecentGridLayout.columnsPerRow(availableWidth: 390, artwork: .default)
        let small = RecentGridLayout.columnsPerRow(availableWidth: 390, artwork: .small)
        XCTAssertGreaterThan(small, wide)
    }

    // MARK: - Row count

    /// Defaulted parameters mean today's behavior is what an un-parameterized
    /// call still gets. This is the guard on the migration promise.
    func test_defaults_reproduceTodaysTwoRowBehavior() {
        XCTAssertEqual(RecentGridLayout.gridHeight(episodeCount: 7, availableWidth: 390),
                       RecentGridLayout.gridHeight(episodeCount: 7, availableWidth: 390, rows: 2, artwork: .default))
        XCTAssertEqual(RecentGridLayout.fitsOnScreen(episodeCount: 7, availableWidth: 390),
                       RecentGridLayout.fitsOnScreen(episodeCount: 7, availableWidth: 390, rows: 2, artwork: .default))
    }

    func test_gridHeight_scalesWithRowCount() {
        // 100 episodes always overflows, so the row count alone decides the height.
        let one = RecentGridLayout.gridHeight(episodeCount: 100, availableWidth: 390, rows: 1)
        let two = RecentGridLayout.gridHeight(episodeCount: 100, availableWidth: 390, rows: 2)
        let four = RecentGridLayout.gridHeight(episodeCount: 100, availableWidth: 390, rows: 4)
        XCTAssertLessThan(one, two)
        XCTAssertLessThan(two, four)
    }

    /// A single row carries no inter-row spacing.
    func test_gridHeight_atOneRow_isExactlyOneRowHeight() {
        XCTAssertEqual(RecentGridLayout.gridHeight(episodeCount: 100, availableWidth: 390, rows: 1),
                       RecentGridLayout.rowHeight(artwork: .default))
    }

    /// N rows carry N-1 gaps.
    func test_gridHeight_countsOneSpacingPerGap() {
        let rows = 4
        let expected = (RecentGridLayout.rowHeight(artwork: .default) * CGFloat(rows))
            + (RecentGridLayout.rowSpacing * CGFloat(rows - 1))
        XCTAssertEqual(RecentGridLayout.gridHeight(episodeCount: 100, availableWidth: 390, rows: rows), expected)
    }

    // MARK: - Fits-vs-scroll boundary

    /// The existing rule generalizes: content within the chosen row count uses
    /// the centered grid, anything more falls back to horizontal scroll.
    func test_fitsOnScreen_boundaryTracksRowCount() {
        let width: CGFloat = 390
        let cols = RecentGridLayout.columnsPerRow(availableWidth: width)
        for rows in 1...4 {
            let capacity = cols * rows
            XCTAssertTrue(RecentGridLayout.fitsOnScreen(episodeCount: capacity, availableWidth: width, rows: rows),
                          "exactly \(capacity) episodes must still fit in \(rows) row(s)")
            XCTAssertFalse(RecentGridLayout.fitsOnScreen(episodeCount: capacity + 1, availableWidth: width, rows: rows),
                           "one past capacity must fall back to horizontal scroll at \(rows) row(s)")
        }
    }

    // MARK: - EDGE: clamping

    func test_clampRows_holdsTheOneToFourRange() {
        XCTAssertEqual(RecentGridLayout.clampRows(0), 1)
        XCTAssertEqual(RecentGridLayout.clampRows(-3), 1)
        XCTAssertEqual(RecentGridLayout.clampRows(1), 1)
        XCTAssertEqual(RecentGridLayout.clampRows(4), 4)
        XCTAssertEqual(RecentGridLayout.clampRows(5), 4)
        XCTAssertEqual(RecentGridLayout.clampRows(99), 4)
    }

    /// EDGE: a synced-in row count outside 1…4 must not produce a zero or
    /// negative frame height. Callers clamp, but the math must be safe anyway.
    func test_gridHeight_staysPositive_atAnyRowInput() {
        for rows in [-1, 0, 1, 4, 12] {
            let h = RecentGridLayout.gridHeight(episodeCount: 100, availableWidth: 390, rows: rows)
            XCTAssertGreaterThan(h, 0, "gridHeight went non-positive at rows=\(rows)")
            XCTAssertTrue(h.isFinite)
        }
    }
}
