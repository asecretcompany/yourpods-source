import XCTest
@testable import YourPods

/// Tests for `PodcastDetailView`'s per-body-pass computation cost.
///
/// `PodcastDetailView` has five `@Environment` dependencies plus `\.modelContext`,
/// so this codebase's established precedent (`HomeViewLayoutTests`,
/// `ChapterArtworkViewTests`) is to pin this class of bug at the source level —
/// via brace-matched extraction of `body`'s own text, not a fixed line range, so
/// it can't silently go stale on an unrelated edit above it — rather than risk
/// the documented SwiftUI env-trap crash class for a live render that would need
/// all six dependencies wired up for no additional confidence.
final class PodcastDetailViewLayoutTests: XCTestCase {

    // MARK: - `allEpisodes`/`playedCount`/`unplayedCount` are bound once per `body` pass
    //
    // Before the fix, `allEpisodes` was a computed property re-running
    // `podcast.episodes.filter{!$0.isStale}.sorted(by: episodesByFeedOrder)` on
    // every access. `body` read it (directly, or via `playedCount`/
    // `unplayedCount`/`visibleEpisodes`, each of which re-read it internally) at
    // 14 in-body reference sites. Because `unplayedCount` chains through
    // `playedCount` which chains through `allEpisodes` again, the actual number
    // of full filter+sort passes per single render — measured by walking that
    // chain across all 14 sites, in the common case of a podcast with both
    // played and unplayed episodes — was 18, not the original estimate's approximate
    // "~8x" (which just counted named `allEpisodes` call sites, not the
    // multiplicative chain through the other three properties). Only one of
    // those 14 sites (the "Hide Older Episodes" confirmationDialog's own Button
    // *action* closure — a tap-only handler, not part of view construction)
    // never runs during a render at all; the other 13, including the two other
    // confirmationDialogs' `actions`/`message` closures, do run on every render
    // regardless of `isPresented` — confirmed empirically with an `ImageRenderer`
    // probe (a throwaway `.confirmationDialog(isPresented: .constant(false))`
    // with counters in its `actions`/`message` closures incremented on 3 of 3
    // renders with the dialog never presented).
    func test_computedProperties_areNoLongerReEvaluatingAccessors() throws {
        let fullSource = try Self.fullFileSource()

        XCTAssertFalse(
            fullSource.contains("private var allEpisodes: [Episode] {"),
            "allEpisodes must no longer be a computed property that re-sorts on every access"
        )
        XCTAssertFalse(
            fullSource.contains("private var playedCount: Int {"),
            "playedCount must no longer be a computed property that re-reads allEpisodes on every access"
        )
        XCTAssertFalse(
            fullSource.contains("private var unplayedCount: Int {"),
            "unplayedCount must no longer be a computed property that re-reads allEpisodes + playedCount on every access"
        )
    }

    func test_body_bindsAllEpisodesAndItsDerivedCounts_asLocalLetsOncePerPass() throws {
        let body = try Self.bodySource()

        // The expression gained a per-podcast sort order, so it is no longer
        // `podcast.episodes.filter{}.sorted(by: episodesByFeedOrder)` inline.
        // The property this test exists to protect is unchanged: bound ONCE per
        // pass as a local `let`, never a computed property that re-runs the
        // filter+sort on every access.
        XCTAssertTrue(
            body.contains("let allEpisodes = EpisodeOrdering.sorted("),
            "body must bind allEpisodes once via a local `let` at the top of the pass"
        )
        XCTAssertTrue(
            body.contains("by: sortOrder"),
            "the single binding must apply the podcast's chosen order, not a hardcoded one"
        )
        XCTAssertTrue(
            body.contains("let playedCount = EpisodeVisibility.playedCount(allEpisodes"),
            "body must derive playedCount from the single bound allEpisodes local, not re-invoke a property"
        )
        // Was one `unplayedCount = allEpisodes.count - playedCount`. It is now
        // two counts, because the two whole-podcast actions target different
        // sets and a shared figure made both buttons overstate what they do.
        // The property under test is unchanged: each is bound once per pass
        // from the single `allEpisodes` local, never a computed property.
        XCTAssertTrue(
            body.contains("let markableCount = allEpisodes.filter"),
            "body must derive markableCount from the local allEpisodes, not re-invoke a property chain"
        )
        XCTAssertTrue(
            body.contains("let hideableCount = allEpisodes.filter"),
            "body must derive hideableCount from the local allEpisodes, not re-invoke a property chain"
        )
        XCTAssertFalse(
            body.contains("let unplayedCount ="),
            "the shared unplayedCount binding is gone — it counted hidden episodes, so both buttons named a number they would not act on"
        )
    }

    // MARK: - The Up Next set is hoisted out of the per-row `ForEach` closure
    //
    // The Up Next set builds a fresh `Set` from the whole queue on every access.
    // It used to be read inside the `ForEach` row closure — once per visible
    // episode, not once per render. Since audit 11.3 it is `upNextEpisodeGuids`
    // (Up Next only), so a position tick does not re-run this body either.
    func test_body_hoistsQueuedEpisodeGuids_outOfTheForEachRowClosure() throws {
        let body = try Self.bodySource()
        let rowClosure = try Self.forEachRowClosureSource(in: body)

        let insideCount = Self.countWholeWordOccurrences(of: "upNextEpisodeGuids", in: rowClosure)
        XCTAssertEqual(
            insideCount, 0,
            "the ForEach row closure must not re-read playerManager.upNextEpisodeGuids per row " +
            "(found \(insideCount) reference(s) inside the row closure)"
        )

        let outsideRowClosure = body.replacingOccurrences(of: rowClosure, with: "")
        XCTAssertEqual(
            Self.countWholeWordOccurrences(of: "upNextEpisodeGuids", in: outsideRowClosure), 1,
            "body must read playerManager.upNextEpisodeGuids exactly once, outside the ForEach row closure"
        )
    }

    // MARK: - `activeDownloads` is no longer read directly inside `PodcastDetailView.body`
    //
    // `DownloadManager.activeDownloads` is mutated at progress-tick frequency.
    // Reading it directly inside `PodcastDetailView.body`'s `ForEach` closure
    // invalidated the *entire* parent body (the filter+sort, header counts, and
    // `visibleEpisodes`) on every tick, not just the affected row — because
    // `body` is evaluated as a single tracked scope, and `ForEach`'s row closure
    // is part of that same call, not a separately-tracked one. Moving the read
    // into a genuinely separate `View`-conforming child (`DownloadObservingEpisodeRow`)
    // gives that child its OWN tracked `body` call, so a tick no longer forces
    // `PodcastDetailView.body` itself to re-run. This does NOT isolate the
    // observation to one row — `@Observable` tracks the `activeDownloads`
    // *property*, not the subscripted key, so every row's body still re-runs on
    // every tick (true per-row isolation needs a different storage shape in
    // `DownloadManager`, out of scope here).
    //
    // ⚠️ This scans `body` only, and `body` is not the whole tracked scope:
    // every `@ViewBuilder` member `body` calls is evaluated in the same
    // `withObservationTracking` pass, and this type has three of them in its
    // extension. A read moved into one of those would satisfy this test while
    // costing exactly the same. `EpisodeDownloadAffordanceParityTests
    // .test_noEpisodeScreen_readsActiveDownloadsInItsViewBuildingScope` scans
    // the widened region — `body` plus every `@ViewBuilder` member of the type
    // and its extensions — for this file and the other three episode screens,
    // and is proved by mutation there. This one is kept as the narrower,
    // file-local statement of the same rule.
    func test_body_noLongerReadsActiveDownloadsDirectly() throws {
        let body = try Self.bodySource()
        XCTAssertFalse(
            body.contains("activeDownloads"),
            "PodcastDetailView.body must not read downloadManager.activeDownloads directly " +
            "— that read belongs in a child row view so a progress tick doesn't invalidate the parent body"
        )
    }

    func test_activeDownloadsRead_stillExistsElsewhere_movedNotDeleted() throws {
        // Guard against a false green: confirm the read still exists somewhere
        // in the file (moved into the new child view), not simply deleted —
        // which would also make the test above pass while silently breaking
        // the download spinner/failed-icon UI.
        //
        // Two things this check gets wrong if written naively, both true of
        // it until 2026-08-03 (mirroring QueueViewLayoutTests' identical
        // fix):
        //
        // 1. It must scan CODE, not prose. This file's own doc comments name
        //    `activeDownloads` three times (`downloadAction`'s own comment
        //    and `DownloadObservingEpisodeRow`'s doc block), so a version
        //    reading the raw file was satisfied by the comments alone even
        //    with both real reads deleted — verified by mutation: replacing
        //    `downloadManager.activeDownloads[episode.guid]` in
        //    `downloadAction` with `nil as DownloadTask?` and the identical
        //    read in `DownloadObservingEpisodeRow.body` with `let
        //    activeDownload: DownloadTask? = nil` left every test in this
        //    class green.
        // 2. Bare identifier presence is too weak even in code. Pin the real
        //    call-site shape — the dictionary subscript by `episode.guid` —
        //    which a bare `nil` literal cannot satisfy.
        let source = try Self.codeOnlyFullSource()
        let occurrences = Self.countWholeOccurrences(of: "downloadManager.activeDownloads[episode.guid]", in: source)
        XCTAssertGreaterThanOrEqual(
            occurrences, 2,
            "downloadManager.activeDownloads[episode.guid] must still be read at least twice in code " +
            "(downloadAction's shouldStartDownload guard and DownloadObservingEpisodeRow.body) — " +
            "found \(occurrences). Moved into a child row view is fine; deleted is not."
        )
    }

    // MARK: - Source helpers

    private static func fullFileSource() throws -> String {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let path = repoRoot.appendingPathComponent("YourPods/YourPods/Views/PodcastDetailView.swift")
        return try String(contentsOf: path, encoding: .utf8)
    }

    /// The whole file with whole-line `//` comments stripped — the same
    /// filter `bodySource()` applies, hoisted so every source assertion in
    /// this class scans code rather than prose (matching
    /// `QueueViewLayoutTests`' identical helper). This file's own doc
    /// comments deliberately name `activeDownloads`, so a raw-file scan is a
    /// guard that its own documentation satisfies.
    private static func codeOnlyFullSource() throws -> String {
        stripWholeLineComments(from: try fullFileSource())
    }

    private static func stripWholeLineComments(from source: String) -> String {
        source
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// Isolates `PodcastDetailView`'s `var body: some View { ... }` text via
    /// brace matching from the *first* occurrence of the marker in the file —
    /// `PodcastDetailView.body` is declared before `EpisodeRow`'s own `body`
    /// (and before any other row-wrapper view's `body`), so the first match is
    /// always the right one, and brace-depth tracking stops exactly at its
    /// closing brace regardless of what's declared later in the file. Strips
    /// whole-line `//` comments so prose mentioning these identifiers can't
    /// perturb the assertions (matching `HomeViewLayoutTests`' precedent).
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

    /// Extracts the `ForEach(visibleEpisodes) { episode in ... }` row closure's
    /// full text via brace matching from within an already-extracted `body`
    /// source, so a stray `{`/`}` elsewhere in `body` can't shift where this is
    /// judged to start or end.
    private static func forEachRowClosureSource(in body: String) throws -> String {
        guard let markerRange = body.range(of: "ForEach(visibleEpisodes) { episode in") else {
            throw SourceError.markerNotFound("ForEach(visibleEpisodes) { episode in")
        }
        var depth = 1
        var index = markerRange.upperBound
        let closureStart = markerRange.lowerBound
        while depth > 0, index < body.endIndex {
            let ch = body[index]
            if ch == "{" { depth += 1 }
            if ch == "}" { depth -= 1 }
            index = body.index(after: index)
        }
        guard depth == 0 else { throw SourceError.unbalancedBraces }
        return String(body[closureStart..<index])
    }

    /// Whole-word occurrence count via `\b` boundaries. Every real reference
    /// counted by this file's tests is itself a dot-prefixed member access
    /// (`playerManager.queuedEpisodeGuids`), so — unlike `HomeViewLayoutTests`'
    /// precedent — there's no coincidentally-named unrelated member access to
    /// exclude via a dot lookbehind; a plain word-boundary count is correct here.
    private static func countWholeWordOccurrences(of word: String, in text: String) -> Int {
        let pattern = "\\b\(NSRegularExpression.escapedPattern(for: word))\\b"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return 0 }
        let range = NSRange(text.startIndex..., in: text)
        return regex.numberOfMatches(in: text, range: range)
    }

    /// Literal substring occurrence count, for a multi-token call-site shape
    /// (a dictionary subscript) where word boundaries alone aren't precise
    /// enough — matches `QueueViewLayoutTests`' identical helper.
    private static func countWholeOccurrences(of snippet: String, in text: String) -> Int {
        let pattern = NSRegularExpression.escapedPattern(for: snippet)
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return 0 }
        let range = NSRange(text.startIndex..., in: text)
        return regex.numberOfMatches(in: text, range: range)
    }

    // MARK: - Copy Link on the links card (selectable text, 2026-12-06)

    /// The links card is one List row, and SwiftUI hoists a context menu on a view inside a row to the whole row. With a menu on each
    /// of the website and RSS rows, a long press on RSS Feed copied the website (iOS 27.2 simulator, 2026-12-06). One menu for the
    /// card, naming each address, copies the one the listener picks.
    func test_linksCard_hasOneMenu_naming_theWebsiteAndTheFeed() throws {
        let source = try Self.fullFileSource()
        let start = try XCTUnwrap(source.range(of: "private var podcastLinksSection: some View {"))
        let end = try XCTUnwrap(source.range(of: "// MARK: - Download-Observing Row Wrapper"))
        let section = String(source[start.lowerBound..<end.lowerBound])
        XCTAssertEqual(Self.countWholeOccurrences(of: ".contextMenu", in: section), 1, "one menu for the whole card")
        XCTAssertTrue(section.contains("\"podcast.copyWebsiteLink\""))
        XCTAssertTrue(section.contains("\"podcast.copyFeedLink\""))
    }

    /// The description is a List row, and a row's `.task` starts again each time it scrolls back into view. The render is WebKit on
    /// the main thread, so it runs only when the description differs from the one already rendered, and the rendered text is drawn
    /// only for the description it came from.
    func test_theDescriptionRender_runsOnlyForANewDescription() throws {
        let source = try Self.fullFileSource()
        XCTAssertTrue(source.contains("guard formattedDescription?.source != desc else { return }"), "an unchanged description is not re-rendered")
        XCTAssertTrue(source.contains("if let formattedDescription, formattedDescription.source == desc {"),
                      "a render is drawn only for its own description")
        XCTAssertTrue(source.contains("desc.showDescriptionAttributedString()"))
    }

    private enum SourceError: Error {
        case markerNotFound(String)
        case unbalancedBraces
    }
}
