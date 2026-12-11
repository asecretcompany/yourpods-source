import XCTest
@testable import YourPods

/// Up Next is the one screen this download work exists for — the
/// re-derived credential and the HTTP-status refusal both fire on the path
/// `QueueView.downloadAction` starts — and it was the only download entry point
/// that rendered none of the resulting state.
///
/// `PodcastDetailView`, `LibraryEpisodeListView` and `EpisodeDetailSheet` all
/// read `downloadManager.activeDownloads[…]` through `EpisodeDownloadHelper`.
/// `QueueView` read only `downloadManager.isDownloaded(item.id)`;
/// `activeDownloads` appeared nowhere in the file. So a user on Up Next with a
/// protected episode whose stored password is now wrong taps Download, the
/// manager correctly declines the 401 and marks the task `.failed`, and the row
/// does not change in any way. The tap looks like it did nothing.
///
/// **Where the read lives is part of the fix, not a detail.**
/// `activeDownloads` is mutated at download-progress-tick frequency
/// (`DownloadManager.urlSession(_:downloadTask:didWriteData:…)`), so reading it
/// inside `QueueView.body` — which holds the `List` and its `ForEach` over the
/// (possibly 1,400-item) Up Next queue — would re-invalidate the parent body on
/// every tick, undoing the per-tick re-render fix. It belongs in the row view, matching
/// `PodcastDetailView`'s `DownloadObservingEpisodeRow` precedent.
///
/// These are source assertions for the same reason `QueueViewLayoutTests` is:
/// `QueueView` has five `@Environment` dependencies and a live render risks the
/// documented SwiftUI env-trap crash class for no additional confidence. They
/// scan CODE, never prose — the doc comments in `QueueView.swift` name these
/// very identifiers, and a guard its own documentation satisfies is not a guard
/// (that exact defect was fixed in this class's sibling on 2026-08-03).
final class QueueViewDownloadStateTests: XCTestCase {

    // MARK: - The row observes the live download state

    func test_queueItemRow_readsTheLiveDownloadState() throws {
        let row = try Self.declarationSource(of: "struct QueueItemRow: View {")

        XCTAssertTrue(
            row.contains("downloadManager.activeDownloads[item.id]"),
            "QueueItemRow must read the live download task — reading only isDownloaded() means a " +
            "download that is in flight, or that failed, is invisible on Up Next"
        )
        XCTAssertTrue(
            row.contains("EpisodeDownloadHelper.isDownloadInProgress("),
            "the in-flight decision must go through EpisodeDownloadHelper, like the other three " +
            "entry points — a second local copy of \"busy\" is how they drift apart"
        )
        XCTAssertTrue(
            row.contains("EpisodeDownloadHelper.isDownloadFailed("),
            "the failed decision must go through EpisodeDownloadHelper for the same reason"
        )
    }

    func test_queueItemRow_rendersBothTheInFlightAndFailedStates() throws {
        let row = try Self.declarationSource(of: "struct QueueItemRow: View {")

        XCTAssertTrue(
            row.contains("ProgressView()"),
            "a download in flight must show a spinner — otherwise the tap that started it is invisible"
        )
        XCTAssertTrue(
            row.contains("exclamationmark.circle.fill"),
            "a failed download must show the same distinct glyph EpisodeRow uses, not the neutral " +
            "download affordance — a declined 401 that renders as \"not downloaded yet\" is the bug"
        )
    }

    func test_queueItemRow_voiceOverValueReflectsTheDownloadState() throws {
        let row = try Self.declarationSource(of: "struct QueueItemRow: View {")

        XCTAssertTrue(
            row.contains(".accessibilityValue("),
            "the row's VoiceOver output must carry the download state — a glyph a sighted user can " +
            "see and a VoiceOver user cannot is only half the fix"
        )
        XCTAssertTrue(
            row.contains("\"Downloading\""),
            "the in-flight state must be spoken (catalog key \"Downloading\", already translated — " +
            "reused from EpisodeDetailSheet so the two screens say the same word)"
        )
        XCTAssertTrue(
            row.contains("\"Download failed. Retry\""),
            "the failed state must be spoken (catalog key \"Download failed. Retry\", already translated)"
        )
    }

    // MARK: - …and the parent body still does not

    /// The per-tick guard. This is the constraint that makes the fix a fix
    /// rather than a re-introduction of the per-tick re-render bug: `QueueView` must stay out of
    /// the `activeDownloads` dependency entirely.
    ///
    /// **Scanned region: the whole `struct QueueView`, not just `var body`.**
    /// A `@ViewBuilder` method of `QueueView` is not a child view — SwiftUI
    /// tracks its `@Observable` reads against `QueueView.body`, because that is
    /// the body evaluation they happen inside. `queueItemView(for:)` was
    /// declared outside `body`'s braces and called from within it, so a
    /// `body`-only scan could not see a read added there — which is exactly
    /// where anyone making the row's download affordance failure-aware would put
    /// one, next to the `isDownloaded` reads in the context menu and the
    /// VoiceOver action. Verified by mutation on 2026-08-04: with
    /// `let _ = downloadManager.activeDownloads[item.id]` inserted at the top of
    /// `queueItemView(for:)`, the `body`-only version of this class was 4/4
    /// green.
    ///
    /// The row views (`QueueItemRow`, `NowPlayingQueueRow`, `UpNextQueueRow`)
    /// are *allowed* to read it and do — they are declared at file scope, after
    /// `QueueView` closes, so brace-matching `struct QueueView` excludes them
    /// without needing an exception list. If one is ever nested inside
    /// `QueueView`, this test starts failing on a legitimate read and the
    /// exclusion has to become explicit; that failure is the correct outcome,
    /// not a false positive to suppress.
    func test_queueView_doesNotObserveActiveDownloads_anywhereInTheParentView() throws {
        let queueView = try Self.declarationSource(of: "struct QueueView: View {")

        XCTAssertFalse(
            queueView.contains("activeDownloads"),
            "no part of struct QueueView — body or any @ViewBuilder method it calls — may read " +
            "DownloadManager.activeDownloads. It is mutated at download-progress-tick frequency, " +
            "and body holds the ForEach over the whole Up Next queue, so a read anywhere in this " +
            "type re-invalidates the parent on every tick. That read belongs in a row view " +
            "(PodcastDetailView's DownloadObservingEpisodeRow precedent)"
        )
    }

    /// The scan above is only as good as the region it extracts. If
    /// `declarationSource(of:)` silently returned something tiny — a renamed
    /// declaration, a brace-matching bug — the assertion would pass on an empty
    /// string and this guard would be permanently, invisibly vacuous.
    func test_theScannedRegion_actuallyCoversTheWholeParentView() throws {
        let queueView = try Self.declarationSource(of: "struct QueueView: View {")

        XCTAssertTrue(
            queueView.contains("var body: some View {"),
            "the extracted region must contain QueueView's own body"
        )
        XCTAssertTrue(
            queueView.contains("private func downloadAction(for item: QueueItem)"),
            "…and must reach downloadAction, the last member of the type — an extraction that " +
            "stops short of it is a scan with a blind spot at exactly the end where new members land"
        )
        XCTAssertFalse(
            queueView.contains("struct QueueItemRow"),
            "…and must NOT spill into the row views, which are allowed to read activeDownloads"
        )
    }

    // MARK: - The download affordance names the action it will actually perform

    /// The row glyphs were made failure-aware; the affordances were not. After a
    /// declined 401 the context menu still offered "Download" with
    /// `arrow.down.circle`, and VoiceOver still announced the action as
    /// "Download". The tap *does* retry — `DownloadManager.downloadEpisode`'s
    /// re-entrancy guard admits a `.failed` entry — so what is wrong is only
    /// what the affordance says. Which is enough: the user sees a red failure
    /// glyph on the row and a menu item that offers to start a download it
    /// looks like they never started.
    ///
    /// `EpisodeRow.swift:90` is the precedent and it ships today:
    /// `.accessibilityAction(named: isDownloaded ? "Remove Download" :
    /// (isDownloadFailed ? "Retry Download" : "Download"))`. The all-literal
    /// nested ternary is mandatory, not stylistic — a `Text(...)` branch or any
    /// computed `String` binds the `@_disfavoredOverload` and is never
    /// translated (`LocalizationAccessibilityGuardTests`). "Retry Download" is
    /// already in the catalog in all five languages.
    func test_downloadAffordance_offersRetry_afterAFailedDownload() throws {
        let source = try Self.codeOnlyFullSource()

        // Four sites: the context-menu label and the VoiceOver action name, on
        // each of the two rows this file declares (UpNextQueueRow and
        // NowPlayingQueueRow).
        XCTAssertEqual(
            Self.occurrences(of: "isDownloadFailed ? \"Retry Download\" : \"Download\"", in: source), 4,
            "both rows — Up Next and Now Playing — must offer \"Retry Download\" once the last " +
            "attempt failed, in the context-menu label and in the VoiceOver action name. Offering " +
            "\"Download\" there describes an action the user already took"
        )
        XCTAssertEqual(
            Self.occurrences(of: "isDownloadFailed ? \"arrow.clockwise.circle\"", in: source), 2,
            "…and the glyph must be the retry glyph, not the neutral download arrow — one per row " +
            "(the VoiceOver action carries no glyph)"
        )
    }

    /// The failure-blind producer must be gone, not merely joined by a
    /// failure-aware one. `EpisodeDownloadHelper.downloadLabel(isDownloaded:)`
    /// and `accessibilityActionName(isDownloaded:)` take a single `Bool` and
    /// have no failed variant, so any surviving call site is a place that still
    /// says "Download" after a failure.
    func test_noDownloadAffordanceInThisFile_stillDecidesOnIsDownloadedAlone() throws {
        let source = try Self.codeOnlyFullSource()

        for producer in ["EpisodeDownloadHelper.downloadLabel(",
                         "EpisodeDownloadHelper.downloadIcon(",
                         "EpisodeDownloadHelper.accessibilityActionName("] {
            XCTAssertEqual(
                Self.occurrences(of: producer, in: source), 0,
                "\(producer) decides from isDownloaded alone and has no failed variant — a call site " +
                "left behind is an affordance that still says \"Download\" after a declined 401"
            )
        }
    }

    // MARK: - Source helpers

    private static func fullFileSource() throws -> String {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let path = repoRoot.appendingPathComponent("YourPods/YourPods/Views/QueueView.swift")
        return try String(contentsOf: path, encoding: .utf8)
    }

    /// The whole file with whole-line `//` comments stripped. The doc comments
    /// in `QueueView.swift` name the very identifiers these tests pin, so a
    /// raw-file scan is a guard its own documentation satisfies.
    private static func codeOnlyFullSource() throws -> String {
        stripWholeLineComments(from: try fullFileSource())
    }

    private static func occurrences(of snippet: String, in text: String) -> Int {
        text.components(separatedBy: snippet).count - 1
    }

    private static func stripWholeLineComments(from source: String) -> String {
        source
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// The brace-matched body of the declaration introduced by `marker`, with
    /// whole-line `//` comments stripped. Brace-matched rather than a line
    /// range so an unrelated edit above it cannot silently make the scan read
    /// the wrong region.
    private static func declarationSource(of marker: String) throws -> String {
        try extractBracedRegion(after: marker, in: try fullFileSource())
    }

    private static func extractBracedRegion(after marker: String, in source: String) throws -> String {
        guard let markerRange = source.range(of: marker) else {
            throw SourceError.markerNotFound(marker)
        }
        var depth = 1
        var index = markerRange.upperBound
        let start = index
        while depth > 0, index < source.endIndex {
            let ch = source[index]
            if ch == "{" { depth += 1 }
            if ch == "}" { depth -= 1 }
            index = source.index(after: index)
        }
        guard depth == 0 else { throw SourceError.unbalancedBraces }
        return stripWholeLineComments(from: String(source[start..<index]))
    }

    private enum SourceError: Error {
        case markerNotFound(String)
        case unbalancedBraces
    }
}

// MARK: - Queue rows do not look episodes up from their menu builders (views-player-1)

/// A `.contextMenu { }` closure is a `@ViewBuilder` that runs while the row's body is evaluated, so an episode
/// lookup in it ran on every evaluation: twice a second for the Now Playing row, which reads the playhead,
/// and on every download tick for the Up Next rows. The lookup walks every episode of every subscription.
/// Menu builders test cheap state only; the lookup runs in the action, as the VoiceOver actions already do.
final class QueueViewMenuBuilderCostTests: XCTestCase {
    func test_noContextMenuBuilder_resolvesAnEpisode() throws {
        let root = SourceScanning.repoRoot(from: #filePath)
        let chars = SourceScanning.prepared(try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/QueueView.swift"), encoding: .utf8))
        var menus = 0
        var builderLevelLookups: [Int] = []
        for marker in SourceScanning.indices(of: ".contextMenu {", in: chars) {
            let open = marker + ".contextMenu ".count
            let close = try XCTUnwrap(SourceScanning.matching(chars, open: open), "unbalanced contextMenu block")
            menus += 1
            for call in SourceScanning.indices(of: "resolveEpisode(", in: chars) where call > open && call < close {
                // The innermost block around the call: a Button's action runs on tap, anything else runs
                // while the menu is built.
                var depth = 0
                var index = call
                while index > open {
                    index -= 1
                    if chars[index] == "}" { depth += 1 }
                    if chars[index] == "{" {
                        if depth == 0 { break }
                        depth -= 1
                    }
                }
                let before = String(chars[max(open, index - 40)..<index])
                if !before.contains("Button") { builderLevelLookups.append(call) }
            }
        }
        XCTAssertGreaterThanOrEqual(menus, 2, "the Now Playing and Up Next row menus")
        XCTAssertEqual(builderLevelLookups, [], "a menu builder resolves an episode while the row's body is evaluated")
    }
}
