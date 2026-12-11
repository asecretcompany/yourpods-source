import XCTest
@testable import YourPods

/// Tests for `QueueView`'s per-tick re-render cost.
///
/// `QueueView.body` used to read `playerManager.currentPosition` and
/// `playerManager.currentDuration` directly (to compute the Now Playing row's
/// progress) inside the `List`'s content — the same tracked scope that holds
/// the `ForEach` over the (possibly 1,400-item) Up Next queue. `currentPosition`
/// is reassigned every 0.5s by `AudioManager`'s periodic time observer
/// (`AudioManager.swift`, `setupPlayerObservers`), so during playback the whole
/// List — including the full queue diff — re-evaluated at 2Hz.
///
/// `QueueView` has five `@Environment` dependencies, so — matching this
/// codebase's established precedent (`HomeViewLayoutTests`,
/// `PodcastDetailViewLayoutTests`) — this pins the fix at the source level via
/// brace-matched extraction of `body`'s own text (not a fixed line range, so it
/// can't silently go stale on an unrelated edit above it) rather than risk the
/// documented SwiftUI env-trap crash class for a live render that buys no
/// additional confidence.
final class QueueViewLayoutTests: XCTestCase {
    func test_currentEpisodeRemovalExplainsThatRemoveStopsPlayback() throws {
        let body = try Self.bodySource()
        XCTAssertTrue(body.contains("Remove stops playback and keeps your place."),
                      "The currently playing episode needs its own removal explanation")
    }

    func test_removalDialogActsOnceAndLeavesTheDefaultToQueueSettings() throws {
        let body = try Self.bodySource()
        XCTAssertFalse(body.contains("Your choice will be remembered"), "Removing one episode must not promise to change a default")
        XCTAssertFalse(body.contains("settingsManager.queueRemovalAction ="), "Only Queue Settings changes the default")
        XCTAssertTrue(body.contains("Button(\"Remove\")"))
        XCTAssertTrue(body.contains("Button(\"Remove & Mark as Played\")"))
        XCTAssertTrue(body.contains("Button(EpisodeAccessibility.Action.markDone)"))
    }


    // MARK: - `currentPosition`/`currentDuration` are no longer read directly inside `body`

    func test_body_noLongerReadsCurrentPositionOrCurrentDurationDirectly() throws {
        let body = try Self.bodySource()

        XCTAssertEqual(
            Self.countWholeWordOccurrences(of: "currentPosition", in: body), 0,
            "QueueView.body must not read playerManager.currentPosition directly — " +
            "that read belongs in a child row view so a 0.5s playback tick doesn't " +
            "invalidate the parent body (and its ForEach over the Up Next queue)"
        )
        XCTAssertEqual(
            Self.countWholeWordOccurrences(of: "currentDuration", in: body), 0,
            "QueueView.body must not read playerManager.currentDuration directly " +
            "— same reasoning as currentPosition, they're read together to compute progress"
        )
    }

    func test_currentPositionAndCurrentDurationReads_stillExistElsewhere_movedNotDeleted() throws {
        // Guard against a false green: confirm both reads still exist somewhere
        // in the file (moved into the new Now Playing row view), not simply
        // deleted — which would also make the test above pass while silently
        // breaking the Now Playing row's progress display (% listened).
        //
        // Two things this check gets wrong if written naively, both of which
        // were true of it until 2026-08-03:
        //
        // 1. It must scan CODE, not prose. `NowPlayingQueueRow`'s own doc
        //    comment names `playerManager.currentPosition` and
        //    `playerManager.currentDuration` (it explains why they moved), so a
        //    version reading the raw file was satisfied by the comment alone —
        //    verified by mutation: replacing both reads with `0` literals left
        //    all four tests in this class green.
        // 2. Bare identifier presence is too weak even in code. What the Now
        //    Playing row's % listened depends on is these values reaching
        //    `PlayerManager.playbackProgress` — so pin the argument shape, which
        //    a literal `0` cannot satisfy.
        let source = try Self.codeOnlyFullSource()
        XCTAssertTrue(
            source.contains("position: playerManager.currentPosition"),
            "playerManager.currentPosition must still be fed to PlayerManager.playbackProgress " +
            "(moved into a child row view), not removed — the Now Playing row's % listened is computed from it"
        )
        XCTAssertTrue(
            source.contains("duration: playerManager.currentDuration"),
            "playerManager.currentDuration must still be fed to PlayerManager.playbackProgress " +
            "(moved into a child row view), not removed — same reasoning as currentPosition"
        )
    }

    // MARK: - `body` renders the Now Playing row through the extracted child view

    func test_body_rendersNowPlayingRow_throughExtractedChildView() throws {
        let body = try Self.bodySource()
        XCTAssertTrue(
            body.contains("NowPlayingQueueRow("),
            "body must render the Now Playing row via the extracted NowPlayingQueueRow, " +
            "not inline QueueItemRow construction that reads currentPosition/currentDuration"
        )
    }

    // MARK: - Accessibility actions on the Now Playing row are preserved

    // The Now Playing row previously carried five named accessibility actions
    // ("Details", download toggle, "Remove from Queue", "Mark as Played", the
    // Hide/Unhide toggle) plus an accessibilityHint and .isSelected trait via
    // QueueItemRow. Extracting the row into its own type must not drop any of
    // these — this pins their literal presence in the file post-extraction.
    func test_nowPlayingRow_retainsAllFiveVoiceOverActions() throws {
        // Code-only for the same reason as the moved-not-deleted check above:
        // a comment naming an action is not an action.
        let fullSource = try Self.codeOnlyFullSource()

        let expectedActionNames = [
            "\"Details\"",
            "\"Remove from Queue\"",
            "\"Mark as Played\"",
        ]
        for name in expectedActionNames {
            let count = Self.countWholeOccurrences(of: ".accessibilityAction(named: \(name))", in: fullSource)
            XCTAssertGreaterThanOrEqual(
                count, 1,
                "expected at least one .accessibilityAction(named: \(name)) in the file"
            )
        }

        // Dynamic-name actions (download toggle, hide/unhide toggle) aren't
        // single literal strings — pin the ternary call sites instead.
        //
        // The download action used to be pinned as
        // `EpisodeDownloadHelper.accessibilityActionName(isDownloaded:`. That
        // producer decides from `isDownloaded` alone and has no failed variant,
        // so it announced "Download" for an episode whose last attempt had just
        // been declined. It was replaced by the same all-literal ternary
        // `EpisodeRow.swift:90` ships; pin that instead, or this test
        // goes green on a file that has lost the action entirely.
        XCTAssertTrue(
            fullSource.contains("isDownloadFailed ? \"Retry Download\" : \"Download\""),
            "the download accessibility action's dynamic name must still be present, and must still " +
            "distinguish a failed attempt from one never started"
        )
        XCTAssertTrue(
            fullSource.contains("isHidden ? \"Unhide\" : \"Hide\""),
            "the hide/unhide accessibility action's dynamic name must still be present"
        )
    }

    // MARK: - Source helpers

    private static func fullFileSource() throws -> String {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let path = repoRoot.appendingPathComponent("YourPods/YourPods/Views/QueueView.swift")
        return try String(contentsOf: path, encoding: .utf8)
    }

    /// The whole file with whole-line `//` comments stripped — the same filter
    /// `bodySource()` applies, hoisted so every source assertion in this class
    /// scans code rather than prose. Doc comments in this file deliberately name
    /// the very identifiers these tests pin, so a raw-file scan is a guard that
    /// its own documentation satisfies.
    private static func codeOnlyFullSource() throws -> String {
        stripWholeLineComments(from: try fullFileSource())
    }

    private static func stripWholeLineComments(from source: String) -> String {
        source
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// Isolates `QueueView`'s `var body: some View { ... }` text via brace
    /// matching from the *first* occurrence of the marker in the file —
    /// `QueueView.body` is declared before `QueueSettingsSheet`'s, `QueueInfoBanner`'s,
    /// `NowPlayingQueueRow`'s, and `QueueItemRow`'s own `body`s, so the first match
    /// is always the right one. Strips whole-line `//` comments so prose
    /// mentioning these identifiers can't perturb the assertions (matching
    /// `HomeViewLayoutTests`'/`PodcastDetailViewLayoutTests`' precedent).
    private static func bodySource() throws -> String {
        let fullSource = try fullFileSource()
        guard let markerRange = fullSource.range(of: "var body: some View {") else {
            throw SourceError.markerNotFound("var body: some View {")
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
        guard depth == 0 else { throw SourceError.unbalancedBraces }
        return stripWholeLineComments(from: String(fullSource[bodyStart..<index]))
    }

    /// Whole-word occurrence count via `\b` boundaries.
    private static func countWholeWordOccurrences(of word: String, in text: String) -> Int {
        let pattern = "\\b\(NSRegularExpression.escapedPattern(for: word))\\b"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return 0 }
        let range = NSRange(text.startIndex..., in: text)
        return regex.numberOfMatches(in: text, range: range)
    }

    /// Literal substring occurrence count (for multi-token snippets where word
    /// boundaries alone aren't a precise enough match, e.g. a call with a
    /// specific argument label and string literal).
    private static func countWholeOccurrences(of snippet: String, in text: String) -> Int {
        let pattern = NSRegularExpression.escapedPattern(for: snippet)
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return 0 }
        let range = NSRange(text.startIndex..., in: text)
        return regex.numberOfMatches(in: text, range: range)
    }

    private enum SourceError: Error {
        case markerNotFound(String)
        case unbalancedBraces
    }
}
