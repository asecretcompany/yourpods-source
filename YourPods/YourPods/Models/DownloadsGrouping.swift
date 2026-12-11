import Foundation

/// How the Downloads screen groups downloaded episodes.
///
/// Raw values are English, stable and persisted — same rule as
/// `LibrarySortOrder`, and shared with web's `libraryViewStore`, where downloads
/// are also a real concept and also grouped by podcast today.
///
/// Device-local by design: it is a view preference, and syncing this one while
/// its siblings (`libraryLens`, `libraryEpisodeArrangement`, `librarySortOrder`)
/// stay local would be an inconsistency with no upside.
enum DownloadsGrouping: String, CaseIterable {
    /// Grouped into a section per podcast — what the screen did unconditionally
    /// before this setting existed, and so the default.
    case podcast
    /// One flat list, most recently downloaded first.
    case dateAdded
    /// One flat list, largest file first — the order that matters when the point
    /// of visiting this screen is reclaiming space.
    case size

    var displayName: String {
        switch self {
        case .podcast:
            return String(localized: "downloads.grouping.podcast",
                          defaultValue: "By Podcast",
                          comment: "Downloads screen grouping option that puts each show's downloaded episodes under its own heading. Sits beside 'By Date' and 'By Size' in a picker.")
        case .dateAdded:
            return String(localized: "downloads.grouping.dateAdded",
                          defaultValue: "By Date",
                          comment: "Downloads screen grouping option showing one flat list with the most recently downloaded episode first. 'Date' means when the file was downloaded, not when the episode was published.")
        case .size:
            return String(localized: "downloads.grouping.size",
                          defaultValue: "By Size",
                          comment: "Downloads screen grouping option showing one flat list with the largest file first, for finding what to delete to reclaim storage.")
        }
    }

    var systemImage: String {
        switch self {
        case .podcast:   return "square.stack"
        case .dateAdded: return "calendar"
        case .size:      return "internaldrive"
        }
    }
}

/// Applies a `DownloadsGrouping` to a flat list of downloaded episodes.
///
/// Split out of `DownloadsView` so the ordering rule can be tested without a
/// view, a `DownloadManager` or a filesystem — the two lookups arrive as
/// closures. Mirrors `LibrarySort`, which sits beside `LibrarySortOrder` for
/// the same reason.
///
/// Both lookups hit the filesystem per episode (`DownloadManager.fileSize(for:)`
/// stats the file), so each is resolved exactly once per episode up front rather
/// than read inside a comparator, which would re-read it O(n log n) times.
/// `DownloadsScreenTests.test_sorted_resolvesEachLookupOncePerEpisode` holds
/// that shape in place.
enum DownloadsOrder {

    static func sorted(_ episodes: [Episode],
                       by grouping: DownloadsGrouping,
                       downloadDate: (String) -> Date?,
                       fileSize: (String) -> Int64) -> [Episode] {
        sorted(episodes, guid: \.guid, by: grouping, downloadDate: downloadDate, fileSize: fileSize)
    }

    /// The same order for anything keyed by an episode GUID: library episodes and
    /// download records alike.
    static func sorted<Item>(_ items: [Item],
                             guid: (Item) -> String,
                             by grouping: DownloadsGrouping,
                             downloadDate: (String) -> Date?,
                             fileSize: (String) -> Int64) -> [Item] {
        switch grouping {
        case .podcast:
            // Grouping into per-podcast sections is the caller's job, and each
            // section keeps the feed's own order. Re-sorting here would scramble
            // it, so this is deliberately a pass-through.
            return items

        case .dateAdded:
            return items
                .map { ($0, guid($0), downloadDate(guid($0))) }
                .sorted { lhs, rhs in
                    switch (lhs.2, rhs.2) {
                    // A file whose timestamp cannot be read sorts last rather
                    // than claiming the top slot — the same rule the library's
                    // Recently Updated sort applies to an absent pubDate.
                    case (nil, _?):    return false
                    case (_?, nil):    return true
                    case let (l?, r?): return l != r ? l > r : lhs.1 < rhs.1
                    case (nil, nil):   return lhs.1 < rhs.1
                    }
                }
                .map(\.0)

        case .size:
            return items
                .map { ($0, guid($0), fileSize(guid($0))) }
                // Equal sizes are ordinary — a show with a fixed-length format
                // produces them — so the guid tie-break is what keeps the sort
                // total and the list from reshuffling between redraws.
                .sorted { $0.2 != $1.2 ? $0.2 > $1.2 : $0.1 < $1.1 }
                .map(\.0)
        }
    }
}
