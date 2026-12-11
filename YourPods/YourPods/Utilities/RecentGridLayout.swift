import Foundation

/// Artwork size for the Recently Updated cards.
///
/// Small halves the card width; the row loses exactly that many points, so the
/// two-line title and podcast-name allowance is unchanged at either size.
/// A proportional scale would clip the second title line.
enum RecentArtworkSize: String, Codable, CaseIterable, Sendable {
    case `default`
    case small
}

/// Layout calculator for the Recently Updated grid on the Home screen.
/// Extracted from HomeView so grid height accounts for actual available width.
///
/// Row count and artwork size are parameters with today's values as defaults,
/// so an un-parameterized call is exactly the pre-customization behavior.
/// `cardWidth` and `rowHeight` are functions rather than the constants they
/// used to be: that makes every reader a build error, so none can keep using
/// the fixed 110/170 while the user has chosen small artwork.
struct RecentGridLayout {
    static let cardSpacing: CGFloat = 12
    static let horizontalPadding: CGFloat = 16
    static let rowSpacing: CGFloat = 14

    /// Rows the user may choose. Anything outside this is clamped, including a
    /// value synced in from another client.
    static let rowRange: ClosedRange<Int> = 1...4

    static func cardWidth(artwork: RecentArtworkSize = .default) -> CGFloat {
        switch artwork {
        case .default: return 110
        case .small:   return 55
        }
    }

    static func rowHeight(artwork: RecentArtworkSize = .default) -> CGFloat {
        switch artwork {
        case .default: return 170
        // 170 - (110 - 55): the card shrinks, the text allowance does not.
        case .small:   return 115
        }
    }

    static func clampRows(_ rows: Int) -> Int {
        min(max(rows, rowRange.lowerBound), rowRange.upperBound)
    }

    /// Number of columns that fit at the given container width.
    static func columnsPerRow(availableWidth: CGFloat,
                              artwork: RecentArtworkSize = .default) -> Int {
        let usable = availableWidth - (horizontalPadding * 2)
        return max(1, Int(usable / (cardWidth(artwork: artwork) + cardSpacing)))
    }

    /// Whether all episodes fit in the chosen row count (centered grid vs.
    /// horizontal scroll).
    static func fitsOnScreen(episodeCount: Int,
                             availableWidth: CGFloat,
                             rows: Int = 2,
                             artwork: RecentArtworkSize = .default) -> Bool {
        episodeCount <= columnsPerRow(availableWidth: availableWidth, artwork: artwork) * clampRows(rows)
    }

    /// Total height for the grid section.
    static func gridHeight(episodeCount: Int,
                           availableWidth: CGFloat,
                           rows: Int = 2,
                           artwork: RecentArtworkSize = .default) -> CGFloat {
        let cols = columnsPerRow(availableWidth: availableWidth, artwork: artwork)
        let maxRows = clampRows(rows)
        let used = max(1, min(Int(ceil(Double(episodeCount) / Double(cols))), maxRows))
        return (rowHeight(artwork: artwork) * CGFloat(used))
            + (rowSpacing * CGFloat(used - 1))
    }
}
