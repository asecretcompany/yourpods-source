import XCTest
@testable import YourPods

/// Covers the Downloads screen's two halves: the pure ordering rule behind the
/// grouping picker, and the source-level guards that keep the screen a place you
/// *listen* rather than a storage-management page.
///
/// The screen was built under Settings → Storage, and it showed: rows were a
/// static `HStack` with no tap target, so a downloaded episode could be deleted
/// but never played. Promoting it to a tab is what made that a bug worth a
/// guard — `test_downloadsScreen_rowsArePlayable` is the one that would have
/// caught it.
final class DownloadsScreenTests: XCTestCase {

    // MARK: - Ordering

    private func episode(_ guid: String) -> Episode {
        Episode(guid: guid, title: "Episode \(guid)")
    }

    /// `.dateAdded` is "most recently downloaded first" — the order that answers
    /// "what did I just grab for the flight?"
    func test_sorted_byDate_putsNewestFirst() {
        let dates: [String: Date] = [
            "old": Date(timeIntervalSince1970: 1_000),
            "new": Date(timeIntervalSince1970: 3_000),
            "mid": Date(timeIntervalSince1970: 2_000),
        ]
        let ordered = DownloadsOrder.sorted(
            [episode("old"), episode("new"), episode("mid")],
            by: .dateAdded,
            downloadDate: { dates[$0] },
            fileSize: { _ in 0 })

        XCTAssertEqual(ordered.map(\.guid), ["new", "mid", "old"])
    }

    /// EDGE: a file whose timestamp cannot be read sorts *last* rather than
    /// claiming the top slot — the same rule the library's Recently Updated sort
    /// applies to an absent publication date.
    func test_EDGE_sorted_byDate_unreadableTimestampSortsLast() {
        let dates: [String: Date] = ["dated": Date(timeIntervalSince1970: 1_000)]
        let ordered = DownloadsOrder.sorted(
            [episode("undated"), episode("dated")],
            by: .dateAdded,
            downloadDate: { dates[$0] },
            fileSize: { _ in 0 })

        XCTAssertEqual(ordered.map(\.guid), ["dated", "undated"])
    }

    /// EDGE: two unreadable timestamps still need a total order, or the sort is
    /// unstable and the list reshuffles itself between redraws.
    func test_EDGE_sorted_byDate_bothUnreadable_tieBreaksOnGuid() {
        let ordered = DownloadsOrder.sorted(
            [episode("b"), episode("a")],
            by: .dateAdded,
            downloadDate: { _ in nil },
            fileSize: { _ in 0 })

        XCTAssertEqual(ordered.map(\.guid), ["a", "b"])
    }

    func test_sorted_bySize_putsLargestFirst() {
        let sizes: [String: Int64] = ["small": 1_000, "big": 9_000, "mid": 5_000]
        let ordered = DownloadsOrder.sorted(
            [episode("small"), episode("big"), episode("mid")],
            by: .size,
            downloadDate: { _ in nil },
            fileSize: { sizes[$0] ?? 0 })

        XCTAssertEqual(ordered.map(\.guid), ["big", "mid", "small"])
    }

    /// EDGE: same reason as the date tie-break — equal sizes are common (a show
    /// with a fixed-length format), so this is not a hypothetical.
    func test_EDGE_sorted_bySize_equalSizes_tieBreakOnGuid() {
        let ordered = DownloadsOrder.sorted(
            [episode("b"), episode("a")],
            by: .size,
            downloadDate: { _ in nil },
            fileSize: { _ in 4_242 })

        XCTAssertEqual(ordered.map(\.guid), ["a", "b"])
    }

    /// `.podcast` groups rather than flattens, so ordering is the grouper's job
    /// and this must be a pass-through — not an accidental re-sort that would
    /// scramble each section's episodes.
    func test_sorted_byPodcast_isPassThrough() {
        let input = [episode("c"), episode("a"), episode("b")]
        let ordered = DownloadsOrder.sorted(
            input,
            by: .podcast,
            downloadDate: { _ in nil },
            fileSize: { _ in 0 })

        XCTAssertEqual(ordered.map(\.guid), ["c", "a", "b"])
    }

    /// The size and date lookups each hit the filesystem per episode, so they
    /// must be resolved once per list build — not read inside a comparator,
    /// which would re-read them O(n log n) times on every redraw.
    func test_sorted_resolvesEachLookupOncePerEpisode() {
        var sizeReads: [String: Int] = [:]
        _ = DownloadsOrder.sorted(
            (1...8).map { episode("guid\($0)") },
            by: .size,
            downloadDate: { _ in nil },
            fileSize: { guid in
                sizeReads[guid, default: 0] += 1
                return 0
            })

        XCTAssertEqual(sizeReads.values.max(), 1,
                       "fileSize was read more than once for some episode — the lookup is inside the comparator")
    }

    // MARK: - Screen guards

    /// The regression this file exists for. `DownloadsView` must build its rows
    /// from the shared `EpisodeRow`, which is what carries play, listen
    /// progress, the queue button, the star, swipe actions and the VoiceOver
    /// label. A bespoke row here is how the screen ended up unplayable.
    func test_downloadsScreen_rowsArePlayable() throws {
        let source = try Self.source("YourPods/YourPods/Views/DownloadsView.swift")

        XCTAssertTrue(source.contains("EpisodeRow("),
                      "DownloadsView must render EpisodeRow — a hand-rolled row loses the play button")
        XCTAssertTrue(source.contains("onTap:"),
                      "DownloadsView's rows must have a tap target")
    }

    /// Orphaned files are a real recovery path — they eat disk and match no
    /// episode — but listing raw GUID strings is a maintenance affordance, not
    /// something a tab opens onto. It must collapse to a summary.
    func test_downloadsScreen_doesNotListRawGuids() throws {
        let source = try Self.source("YourPods/YourPods/Views/DownloadsView.swift")

        XCTAssertFalse(source.contains("ForEach(orphanedGuids"),
                       "raw GUID strings must not be rendered as a row list on a top-level screen")
    }

    /// The reported bug: an episode downloaded from a show the user doesn't subscribe to fell into
    /// "unknown files" because the screen only walked subscribed shows. The screen must split downloads
    /// with `DownloadsLibrary` and draw the not-subscribed ones from their records. This scan blanks
    /// comments and keeps string literals, because `DownloadsView`'s doc comments are long and a raw
    /// `contains` is satisfied by prose.
    func test_downloadsScreen_listsNotSubscribedDownloadsFromTheirRecords() throws {
        let source = String(SourceScanning.masked(try Self.source("YourPods/YourPods/Views/DownloadsView.swift"),
                                                  keepStrings: true))
        XCTAssertTrue(source.contains("DownloadsLibrary.make("),
                      "the screen must split downloads with DownloadsLibrary, or not-subscribed downloads fall into Unknown Files again")
        XCTAssertTrue(source.contains("DownloadedRecordListRow("))
        XCTAssertTrue(source.contains("Text(\"Not Subscribed\")"))
    }

    /// `library` walks every subscribed show's episodes (a SwiftData fault each) and the body re-runs on every record
    /// write, so it is computed once per pass and handed to everything that needs it. The members that used to read
    /// it themselves (`orphanedGuids`, `orphanedSize`, `orphanedSummary`) each paid for another walk.
    func test_downloadsScreen_walksTheLibraryOncePerBodyPass() throws {
        let source = String(SourceScanning.masked(try Self.source("YourPods/YourPods/Views/DownloadsView.swift")))
        let characters = Array(source)
        XCTAssertEqual(SourceScanning.indices(of: "podcastManager.subscriptions.flatMap", in: characters).count, 1,
                       "one walk of the library's episodes")
        XCTAssertEqual(SourceScanning.indices(of: "self.library", in: characters).count, 1,
                       "the body reads the library once and passes it on")
        for stale in ["var orphanedGuids", "var orphanedSize", "var orphanedSummary"] {
            XCTAssertFalse(source.contains(stale), "\(stale) re-derived the library on every read")
        }
    }

    /// Before the record backfill has run, a download that has an episode but no record yet looks unknown,
    /// and "Delete Unknown Files" would delete real downloads. The row that opens
    /// the confirmation must be disabled until the manager says the backfill has run. Comments blanked.
    func test_deleteUnknownFiles_isDisabledUntilTheRecordBackfillHasRun() throws {
        let source = String(SourceScanning.masked(try Self.source("YourPods/YourPods/Views/DownloadsView.swift"),
                                                  keepStrings: true))
        let start = try XCTUnwrap(source.range(of: "showDeleteOrphansConfirm = true"),
                                  "the unknown-files row moved: update this scan")
        let end = try XCTUnwrap(source.range(of: "orphanedAccessibilityLabel(", range: start.upperBound..<source.endIndex))
        XCTAssertTrue(source[start.upperBound..<end.lowerBound].contains(".disabled(!downloadManager.recordsBackfilled)"),
                      "the Delete Unknown Files button must wait for downloadManager.recordsBackfilled")
    }

    /// The Not Subscribed row must be announced like every other episode row: one element
    /// whose label comes from `EpisodeAccessibility.episodeLabel`, so VoiceOver hears which row is
    /// playing, the spoken duration, "Downloaded" and the size, none of it resting on colour or on the
    /// visible text. `EpisodeRow` also adds `.isSelected` while playing and `.startsMediaSession`. The
    /// label's inputs and the traits are only reachable through the source, so this scans it with the
    /// comments blanked (the row's doc comments name `.combine`).
    func test_downloadedRecordRow_speaksTheLibraryRowsLabelAndTraits() throws {
        let source = String(SourceScanning.masked(
            try Self.source("YourPods/YourPods/Views/Components/DownloadedRecordRow.swift"), keepStrings: true))

        for fragment in ["EpisodeAccessibility.episodeLabel(", "isPlayed: isPlayed", "isPlaying: isPlaying",
                         "isDownloaded: true", "sizeOnDisk: sizeLabel",
                         ".accessibilityElement(children: .ignore)",
                         "isPlaying ? [.isSelected, .startsMediaSession] : .startsMediaSession"] {
            XCTAssertTrue(source.contains(fragment),
                          "DownloadedRecordRow must mirror EpisodeRow's VoiceOver label and traits; missing: \(fragment)")
        }
        XCTAssertFalse(source.contains("children: .combine"),
                       ".combine reads only the visible text, which drops the playing state and \"Downloaded\"")
    }

    /// Downloads stays off by default in the tab-bar editor (the phone's five
    /// slots are spoken for), so Library is the entry point that keeps it
    /// discoverable. Without this the screen is reachable only by editing the
    /// tab bar — which is the burial this rebuild set out to undo.
    func test_library_offersADownloadsEntryPoint() throws {
        let source = try Self.source("YourPods/YourPods/Views/LibraryView.swift")

        XCTAssertTrue(source.contains("switchToDownloads()"),
                      "LibraryView must offer a route to the Downloads screen")
    }

    // MARK: - Support

    private static func source(_ relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
    }
}
