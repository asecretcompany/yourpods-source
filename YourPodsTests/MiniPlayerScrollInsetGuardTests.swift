import XCTest
import SwiftUI
@testable import YourPods

/// Guards that every screen which can sit under the floating mini player
/// reserves space for it at the bottom of its own scroll view.
///
/// ## The regression this exists for
///
/// An earlier build put `NowPlayingBar` in a bottom `safeAreaInset` on the tab's
/// content and recorded, in its commit message, that "scrollable tab content
/// inherits the same inset, so a list's last row is reachable instead of
/// stranded under the bar." **That is not true when the inset is applied
/// outside a `NavigationStack`, which is where `ContentView` applies it.**
/// Measured on an iPhone 17 (iOS 26.5) with an isolated probe app:
///
/// * Inset outside the stack — the bar sits correctly above the tab bar and
///   survives pushes, but a `List` inside the stack gets **no** bottom content
///   inset. Scrolled fully to the end, its last two rows sit behind the bar and
///   cannot be brought out. This is what was reported on the Library's
///   Downloaded filter, and it reproduced identically with a bare `List` in the
///   stack — nothing about Library caused it.
/// * Inset moved *inside* the stack — the list reserves correctly and the bar
///   **disappears entirely on push**, because the inset belongs to the root
///   view that the push replaces. Strictly worse.
/// * `contentMargins` on the tab root — correct for lists, but it reaches every
///   scroll view in the subtree, so Library's *horizontal* filter-chip row grew
///   97pt of dead space below the chips.
/// * `safeAreaPadding` on the tab root — moves the bar itself into the middle
///   of the list.
///
/// What works, and what this class guards: the bar stays where it is, and each
/// **vertical** scroll container reserves the bar's measured height itself via
/// `miniPlayerScrollInset()`.
///
/// ## What this test can and cannot see
///
/// Stated plainly, because it is the same honest boundary
/// `NowPlayingBarHostingGuardTests` draws: **no source-level test can see a
/// layout inset.** Nothing was missing from any of these files in that build —
/// every test passed while every list in the app stranded its last row. Only
/// running it showed that. What is guardable is that the reservation is
/// *applied at all*, on every screen that needs one, and that is what this
/// checks.
final class MiniPlayerScrollInsetGuardTests: XCTestCase {

    /// Screens that own a vertical scroll container and can sit beneath the bar.
    ///
    /// `PlayerView` is deliberately absent: it is a fixed layout with no scroll
    /// container, and it is the full-screen player, which the bar never overlaps.
    /// Sheet-only screens are absent for a different reason — see
    /// `test_sheetOnlyScreens_doNotReserveSpaceForABarTheyNeverSitUnder`.
    private static let screensRequiringTheInset = [
        // Tab roots
        "HomeView.swift",
        "LibraryView.swift",
        "LibraryEpisodeListView.swift",
        "QueueView.swift",
        "PodcastSearchView.swift",
        "SettingsView.swift",
        "NotesView.swift",
        "DownloadsView.swift",
        "HistoryView.swift",
        "UltraPageView.swift",
        // Pushed onto a tab's stack, where the bar is still on screen
        "PodcastDetailView.swift",
        "AllRecentEpisodesView.swift",
        "ProStatsView.swift",
        "EpisodeActivityView.swift",
        "AboutSyncView.swift",
        "DataTransparencyView.swift",
        "P3SettingsView.swift",
        "SiriShortcutsSettingsView.swift",
        "LayoutEditorList.swift",
        // The Playlists screens, pushed onto a tab's stack like the screens above
        "SavedListsView.swift",
        "SavedListDetailView.swift",
    ]

    /// Every screen that can sit under the bar applies the reservation.
    func test_everyScreenUnderTheBar_reservesTheBarsHeight() throws {
        var missing: [String] = []

        for name in Self.screensRequiringTheInset {
            let source = try Self.source(named: name)
            guard source.contains(".miniPlayerScrollInset()") else {
                missing.append(name)
                continue
            }
        }

        XCTAssertEqual(
            missing, [],
            "these screens scroll under the mini player but reserve no space for it, so their last "
            + "row cannot be scrolled clear of the bar — apply .miniPlayerScrollInset() to the "
            + "vertical scroll container (see this class's doc comment for why the tab-level "
            + "safeAreaInset does not do this on its own)"
        )
    }

    /// The reservation belongs on the *vertical* container. Applying it to a
    /// horizontal scroll view adds dead space below its content — measured at
    /// 97pt under Library's filter chips — which is what ruled out doing this
    /// once at the tab root.
    func test_theInset_isNeverAppliedToAHorizontalScrollView() throws {
        var violations: [String] = []

        for source in try Self.appSources() {
            for range in source.text.ranges(of: "ScrollView(.horizontal") {
                let following = source.text[range.upperBound...].prefix(400)
                if following.contains(".miniPlayerScrollInset()") {
                    violations.append(source.file)
                }
            }
        }

        XCTAssertEqual(
            violations, [],
            "a horizontal scroll view reserves the mini player's height — that puts the bar's "
            + "height of empty space below the row's content, it does not move anything clear of "
            + "the bar"
        )
    }

    /// A sheet inherits the presenting view's environment, so the measured bar
    /// height is readable inside one — but a sheet is presented *over* the bar
    /// and never sits under it. Reserving there is pure dead space at the
    /// bottom of the sheet.
    func test_sheetOnlyScreens_doNotReserveSpaceForABarTheyNeverSitUnder() throws {
        let sheetOnly = ["EpisodeDetailSheet.swift", "ChapterListSheet.swift",
                         "TranscriptListSheet.swift", "SleepTimerSheet.swift",
                         "PodcastSettingsSheet.swift", "SyncConflictSheet.swift"]
        var violations: [String] = []

        for name in sheetOnly where try Self.source(named: name).contains(".miniPlayerScrollInset()") {
            violations.append(name)
        }

        XCTAssertEqual(violations, [], "a sheet is presented over the mini player, not under it")
    }

    // MARK: - The reserved height

    /// Nothing playing means no bar is drawn, so nothing is owed. Reserving
    /// against a stale measurement would leave a gap under the last row.
    func test_reserved_isZero_whenNothingIsPlaying() {
        XCTAssertEqual(MiniPlayerInset.reserved(barHeight: 97, isPlaying: false), 0)
    }

    /// The measured height passes through, whatever shape the bar is in — 97pt
    /// without a Chapters/Transcript row, 107pt with one. This is the value
    /// an earlier literal 90 was wrong about by 17pt.
    func test_reserved_isTheMeasuredHeight_whenPlaying() {
        for height in [97, 107, 88] as [CGFloat] {
            XCTAssertEqual(MiniPlayerInset.reserved(barHeight: height, isPlaying: true), height)
        }
    }

    /// EDGE: a height read before the bar has laid out is 0, and a negative one
    /// would be nonsense — `contentMargins` must never be handed either as a
    /// negative, which would pull content *under* the bar.
    func test_EDGE_reserved_neverGoesNegative() {
        XCTAssertEqual(MiniPlayerInset.reserved(barHeight: 0, isPlaying: true), 0)
        XCTAssertEqual(MiniPlayerInset.reserved(barHeight: -20, isPlaying: true), 0)
    }

    // MARK: - Positive control

    /// Every assertion above reads source off disk. If the enumerator stopped
    /// finding files they would all pass on an empty set, silently and forever.
    func test_theScan_readsRealSources() throws {
        let sources = try Self.appSources()

        XCTAssertGreaterThan(
            sources.count, 100,
            "found only \(sources.count) app sources — the enumerator has broken, which would make "
            + "every guard in this class pass vacuously"
        )
        XCTAssertTrue(
            try Self.source(named: "ContentView.swift").contains("NowPlayingBar()"),
            "the file resolver can no longer find content that certainly exists"
        )
    }

    // MARK: - Scanning

    private struct SourceFile {
        let file: String
        let text: String
    }

    private static func appSources() throws -> [SourceFile] {
        let root = repoRoot().appendingPathComponent("YourPods/YourPods")
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            throw ScanError.enumerationFailed
        }

        var out: [SourceFile] = []
        for case let url as URL in files where url.pathExtension == "swift" {
            out.append(SourceFile(
                file: url.path.replacingOccurrences(of: repoRoot().path + "/", with: ""),
                text: try String(contentsOf: url, encoding: .utf8)
            ))
        }
        return out.sorted { $0.file < $1.file }
    }

    private static func source(named name: String) throws -> String {
        guard let match = try appSources().first(where: { $0.file.hasSuffix("/" + name) }) else {
            throw ScanError.missingFile(name)
        }
        return match.text
    }

    private enum ScanError: Error {
        case enumerationFailed
        case missingFile(String)
    }

    private static func repoRoot() -> URL {
        var root = URL(fileURLWithPath: #filePath)  // …/YourPodsTests/ThisFile.swift
        root.deleteLastPathComponent()              // …/YourPodsTests
        root.deleteLastPathComponent()              // repo root
        return root
    }
}
