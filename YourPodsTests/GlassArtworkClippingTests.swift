import XCTest

/// Regression guard: artwork images using `.fill` content mode must also use
/// `.clipped()` so their overflow is invisible under Liquid Glass compositing.
///
/// On pre-iOS-26, `.clipShape(RoundedRectangle(...))` was sufficient because
/// the material background hid any pixel overflow. With `.glassEffect` the
/// overflow bleeds through the translucent glass, producing a visible "ghost
/// square" above the card (user-reported bug).
final class GlassArtworkClippingTests: XCTestCase {

    private func source(_ relativePath: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // YourPodsTests/
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent(relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Extracts a window of lines around every occurrence of `marker`.
    /// Returns an array of (lineIndex, windowString) tuples.
    private func windows(around marker: String, in source: String, radius: Int = 5) -> [(Int, String)] {
        let lines = source.components(separatedBy: "\n")
        var results: [(Int, String)] = []
        for (idx, line) in lines.enumerated() where line.contains(marker) {
            let lo = max(0, idx - radius)
            let hi = min(lines.count, idx + radius + 1)
            results.append((idx, lines[lo..<hi].joined(separator: "\n")))
        }
        return results
    }

    // MARK: - NowPlayingCard artwork

    /// The NowPlayingCard artwork uses `.aspectRatio(contentMode: .fill)`.
    /// That image MUST be followed by `.clipped()` (before or after `.clipShape`)
    /// so the oversized pixels don't leak through Liquid Glass.
    ///
    /// A refactor moved `NowPlayingCard` out of `HomeView.swift` and into its own
    /// file — pure extraction, verbatim body — so the scan follows it there.
    func test_nowPlayingCard_artworkIsClipped() throws {
        let src = try source("YourPods/YourPods/Views/Home/NowPlayingSection.swift")
        let hits = windows(around: "contentMode: .fill", in: src, radius: 6)

        // There should be at least one hit inside the NowPlayingCard struct.
        // Look for hits that are near "artworkSize" (the NowPlayingCard constant).
        let nowPlayingHits = hits.filter { $0.1.contains("artworkSize") || $0.1.contains("Album art") }
        XCTAssertFalse(nowPlayingHits.isEmpty,
            "Expected to find .fill artwork in NowPlayingCard — did the layout change?")

        for (lineIdx, window) in nowPlayingHits {
            XCTAssertTrue(window.contains(".clipped()"),
                "NowPlayingCard artwork (line ~\(lineIdx + 1)) uses .fill but is missing " +
                ".clipped() — image overflow leaks through Liquid Glass (iOS 26).")
        }
    }

    // MARK: - RecentEpisodeCard artwork

    /// The RecentEpisodeCard artwork also uses `.fill` — same clipping requirement.
    ///
    /// A refactor moved `RecentEpisodeCard` out of `HomeView.swift` and into its
    /// own file, and — in the same change — parameterized its frame by
    /// `RecentArtworkSize` (wiring `SettingsManager.recentArtworkSize`
    /// through to the grid for the first time), so the fixed "110" literal
    /// this test used to key on is gone from the card's body entirely (it now
    /// lives only in `RecentGridLayout.cardWidth`). The marker below keys on
    /// the `width, height: width` frame call that replaced it instead.
    func test_recentEpisodeCard_artworkIsClipped() throws {
        let src = try source("YourPods/YourPods/Views/Home/RecentlyUpdatedSection.swift")
        let hits = windows(around: "contentMode: .fill", in: src, radius: 12)

        // RecentEpisodeCard's image frame is `.frame(width: width, height: width)`.
        let recentHits = hits.filter { $0.1.contains("width, height: width") }
        XCTAssertFalse(recentHits.isEmpty,
            "Expected to find .fill artwork in RecentEpisodeCard — did the layout change?")

        for (lineIdx, window) in recentHits {
            XCTAssertTrue(window.contains(".clipped()"),
                "RecentEpisodeCard artwork (line ~\(lineIdx + 1)) uses .fill but is missing " +
                ".clipped() — image overflow may leak through Liquid Glass (iOS 26).")
        }
    }
}
