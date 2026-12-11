import XCTest
import SwiftUI
import SwiftData
@testable import YourPods

/// `EpisodeRow` on a narrow screen, with playback running.
///
/// Reported from an iPhone 13 mini (375pt wide): starting an episode turned the
/// row's metadata line into a column of single characters — "27. March 2026"
/// stacked one glyph per line, the queue pill squeezed to a blue sliver.
/// Measured on this fixture, against the 69pt the row costs when it behaves:
/// 95pt idle, 122pt playing, and 212pt once the row is only 300pt wide. The
/// reported row carried more badges than this fixture does, and looked worse.
///
/// Two things collided.
///
/// 1. Playback used to be signalled *once*, by a trailing `speaker.wave.2.fill`.
///    The play button added early in 26.9 began drawing
///    `speaker.wave.2.circle` under the identical `isPlaying` condition, and
///    nothing removed the older glyph — so starting an episode spent ~25pt of a
///    375pt row (icon plus its `HStack` spacing) saying the same thing twice.
/// 2. Nothing in `metadataBadges` limited a line. An `HStack` of `Text`s with no
///    line limit does not truncate when it is squeezed — it *wraps*, and at a
///    few points per item it wraps between characters. The row degraded
///    catastrophically rather than gracefully, and the width the duplicate icon
///    cost was what pushed it over.
///
/// Removing the duplicate glyph alone would not fix this: the badges still ask
/// for roughly 200pt in a column that has roughly 160. The row has to survive
/// not fitting.
///
/// Measured through `ImageRenderer` — the technique `ChapterArtworkViewTests`
/// and `GlassEnvironmentSafetyTests` already use — because the defect *is* the
/// laid-out height. A source scan for `.lineLimit` would pass on a row that
/// still collapses.
@MainActor
final class EpisodeRowMetadataLayoutTests: XCTestCase {

    private var container: ModelContainer!

    override func setUpWithError() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
    }

    override func tearDown() {
        container = nil
    }

    // MARK: - Fixtures

    /// The episode from the report: explicit, dated, four hours long, an hour
    /// and a half from the end.
    private func reportedEpisode() -> Episode {
        let podcast = Podcast(url: "https://example.com/feed", title: "Wolves")
        let episode = Episode(
            guid: "ep-1",
            title: "Fear and Hunger and the Long Dark Winter",
            pubDate: DateComponents(calendar: .init(identifier: .gregorian),
                                    timeZone: TimeZone(identifier: "UTC"),
                                    year: 2026, month: 3, day: 27).date!,
            durationSeconds: 14_400,
            podcast: podcast
        )
        episode.explicit = true
        episode.listenedSeconds = 9_180   // 1h 27m left
        container.mainContext.insert(podcast)
        container.mainContext.insert(episode)
        return episode
    }

    /// The row exactly as a playing, queued episode draws it.
    private func playingRow(_ episode: Episode) -> some View {
        EpisodeRow(
            episode: episode,
            isPlaying: true,
            isDownloaded: false,
            isInQueue: true
        )
    }

    /// Laid-out height at a fixed width, via the renderer the rest of the suite
    /// uses for live SwiftUI measurement.
    private func renderedHeight(_ view: some View, width: CGFloat) throws -> CGFloat {
        let renderer = ImageRenderer(content: view.frame(width: width))
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.uiImage, "row failed to render at \(width)pt")
        return image.size.height
    }

    /// A row is artwork (48pt) beside at most a two-line title, one metadata
    /// line and a 3pt progress bar, plus 4pt of padding top and bottom. Fixed,
    /// it measures 69pt at every width from 300 to 355 — the badge line drops
    /// items rather than growing. The bound is one metadata line above that, so
    /// a single regressed wrap trips it while font metrics drifting between OS
    /// versions do not. Before the fix: 212pt at 300, 147 at 320, 122 at 335.
    private static let sane: CGFloat = 84

    // MARK: - The reported bug

    /// The narrow band around a 375pt device's list-row content width. The bug
    /// is "collapses under width pressure", so pinning one magic number would
    /// pin the wrong thing — the row has to stay sane across the band.
    func test_playingQueuedEpisode_staysASingleRow_onANarrowScreen() throws {
        let episode = reportedEpisode()

        for width in [CGFloat(300), 320, 335, 355] {
            let height = try renderedHeight(playingRow(episode), width: width)
            // Recorded even when it passes: the number this guard protects is
            // the interesting part, and a bound with no measurement beside it
            // is the kind of proxy that quietly stops meaning anything.
            XCTContext.runActivity(named: "\(Int(width))pt wide → \(Int(height))pt tall") { _ in }
            XCTAssertLessThanOrEqual(
                height, Self.sane,
                "At \(width)pt the row laid out \(Int(height))pt tall. The metadata line "
                + "is wrapping instead of truncating — this is the iPhone 13 mini report."
            )
        }
    }

    /// Starting playback must not change the row's height. That is the whole
    /// user-visible complaint: the row was fine, then it was not.
    func test_startingPlayback_doesNotChangeTheRowsHeight() throws {
        let episode = reportedEpisode()
        let width: CGFloat = 335

        let idle = try renderedHeight(
            EpisodeRow(episode: episode, isPlaying: false, isDownloaded: false, isInQueue: true),
            width: width
        )
        let playing = try renderedHeight(playingRow(episode), width: width)

        XCTAssertEqual(
            playing, idle, accuracy: 1,
            "Playing laid out \(Int(playing))pt against \(Int(idle))pt idle — starting an "
            + "episode still costs the row width."
        )
    }

    /// The Downloads screen is the widest this row ever gets: it turns on the
    /// podcast name under the title *and* a file-size badge on the metadata
    /// line, and no candidate ever gives the size up — it is the number you
    /// opened that screen for. So it is the shape most likely to collapse, and
    /// the one the plain fixture does not cover.
    ///
    /// Asserted relative to the plain row rather than against an absolute
    /// height, so the bound does not have to be re-tuned when font metrics move
    /// between OS versions. One extra text line is expected; five is the bug.
    func test_theDownloadsShapedRow_costsOneExtraLine_notFive() throws {
        let episode = reportedEpisode()
        let width: CGFloat = 335

        let plain = try renderedHeight(playingRow(episode), width: width)
        let downloads = try renderedHeight(
            EpisodeRow(episode: episode,
                       isPlaying: true,
                       isDownloaded: true,
                       isInQueue: true,
                       showPodcastTitle: true,
                       sizeLabel: "412.8 MB"),
            width: width
        )
        XCTContext.runActivity(named: "downloads shape → \(Int(downloads))pt vs \(Int(plain))pt plain") { _ in }

        XCTAssertLessThanOrEqual(
            downloads - plain, 20,
            "The Downloads row laid out \(Int(downloads))pt against \(Int(plain))pt for the "
            + "plain row. The podcast name is one line; anything beyond that is the badge "
            + "line wrapping again with a size badge on it."
        )
    }

    // MARK: - The two causes, pinned separately

    /// One glyph for one fact. The play button already draws
    /// `speaker.wave.2.circle` when `isPlaying`; a second speaker beside it is
    /// the width this bug was paid for.
    func test_theRow_signalsPlaybackWithASingleGlyph() throws {
        let source = try String(contentsOf: Self.episodeRowURL, encoding: .utf8)
        XCTAssertFalse(
            source.contains("speaker.wave.2.fill"),
            "EpisodeRow draws a second playing indicator beside the play button's own "
            + "speaker.wave.2.circle. Both are gated on isPlaying; the row says it twice "
            + "and pays ~25pt for the repetition on the narrowest device."
        )
    }

    /// Even with the duplicate gone the badges ask for more width than a mini
    /// has, so the line must be allowed to truncate rather than wrap.
    func test_theMetadataLine_isHeldToOneLine() throws {
        let source = try String(contentsOf: Self.episodeRowURL, encoding: .utf8)
        let badges = try XCTUnwrap(
            Self.declaration(of: "private var metadataBadges: some View", in: source),
            "metadataBadges was renamed — this guard now measures nothing"
        )
        XCTAssertTrue(
            badges.contains(".lineLimit(1)"),
            "metadataBadges must hold its contents to one line. Without it a squeezed "
            + "HStack of Texts wraps between characters instead of truncating."
        )
    }

    // MARK: - The scan reads the real file

    func test_theScan_readsRealSource() throws {
        let source = try String(contentsOf: Self.episodeRowURL, encoding: .utf8)
        XCTAssertTrue(source.contains("struct EpisodeRow: View"),
                      "the path no longer points at EpisodeRow")
    }

    // MARK: - Helpers

    private static var episodeRowURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()          // YourPodsTests
            .deletingLastPathComponent()          // repo root
            .appendingPathComponent("YourPods/YourPods/Views/EpisodeRow.swift")
    }

    /// The body of a declaration, by balanced braces from its opening `{` — so
    /// the guard cannot go stale on an unrelated edit above it, the same shape
    /// `PodcastDetailViewLayoutTests` uses.
    private static func declaration(of signature: String, in source: String) -> String? {
        guard let start = source.range(of: signature) else { return nil }
        guard let open = source[start.upperBound...].firstIndex(of: "{") else { return nil }
        var depth = 0
        var index = open
        while index < source.endIndex {
            if source[index] == "{" { depth += 1 }
            if source[index] == "}" {
                depth -= 1
                if depth == 0 { return String(source[open...index]) }
            }
            index = source.index(after: index)
        }
        return nil
    }
}
