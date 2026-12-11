import XCTest
@testable import YourPods

/// Every screen that offers "Download" on an episode must offer **the same
/// thing** once an attempt has failed.
///
/// `QueueView` learned to say "Retry Download" (and show the retry glyph, and
/// tell VoiceOver) when `DownloadManager` left a `.failed` entry behind. The
/// other four episode screens did not, because the shared helper —
/// `EpisodeDownloadHelper.downloadLabel` / `downloadIcon` /
/// `accessibilityActionName` — only ever asked `isDownloaded`. A user whose
/// download failed on the Home screen was offered "Download" again, with the
/// same glyph as an episode that had never been tried: the affordance named the
/// wrong action, and VoiceOver said the wrong word.
///
/// Two claims are pinned here, and they pull against each other — which is why
/// they live in one class:
///
/// 1. **Parity.** No screen decides the download affordance from `isDownloaded`
///    alone.
/// 2. **Cost.** The failed state comes from `DownloadManager.activeDownloads`,
///    which is mutated at progress-tick frequency. Reading it inside a parent
///    view's tracked scope (its `body`, or any `@ViewBuilder` member `body`
///    calls) re-invalidates the whole screen on every tick — the per-tick
///    re-render cost, which this branch has now re-introduced twice while fixing
///    exactly this affordance. The read belongs in the row view.
@MainActor
final class EpisodeDownloadAffordanceParityTests: XCTestCase {

    // MARK: - The screens under test

    /// `(repo-relative path, the parent view type declared in it)`.
    ///
    /// `QueueView` is deliberately absent: it is pinned by
    /// `QueueViewDownloadStateTests`, which owns the same two claims for that
    /// file. `EpisodeDetailSheet` is absent from the *parity* table because it
    /// renders a single episode as a tile grid with its own vocabulary
    /// ("Downloaded", not "Remove Download"); its failure state is asserted
    /// separately below.
    ///
    /// A refactor extracted Home's episode row (`RecentEpisodeButton`) out of
    /// `HomeView.swift` into `RecentlyUpdatedSection`, its own tracked scope —
    /// the download-affordance logic this table pins moved with it, so the Home
    /// entry follows.
    private static let episodeListScreens: [(path: String, type: String)] = [
        ("YourPods/YourPods/Views/Home/RecentlyUpdatedSection.swift", "RecentlyUpdatedSection"),
        ("YourPods/YourPods/Views/PodcastDetailView.swift", "PodcastDetailView"),
        ("YourPods/YourPods/Views/LibraryEpisodeListView.swift", "LibraryEpisodeListView"),
        ("YourPods/YourPods/Views/AllRecentEpisodesView.swift", "AllRecentEpisodesView"),
        ("YourPods/YourPods/Views/Home/EpisodePreviewSection.swift", "EpisodePreviewSection"),
        ("YourPods/YourPods/Views/EpisodeRow.swift", "EpisodeRow"),
    ]

    // MARK: - 1. The helper answers the failed question

    /// The behavioural claim, table-driven: the three producers differ only in
    /// what they return for the same four states. (Moved here from five
    /// one-state methods in `EpisodeDownloadContextMenuTests`, which covered
    /// two of the four.)
    func test_theHelper_namesAndDrawsTheRetryAction_onceTheLastAttemptFailed() {
        // (isDownloaded, isFailed, label, icon)
        let cases: [(Bool, Bool, String, String)] = [
            (false, false, "Download",        "arrow.down.circle"),
            (false, true,  "Retry Download",  "arrow.clockwise.circle"),
            (true,  false, "Remove Download", "trash"),
            // Downloaded wins: there is a file, so the action is to remove it.
            // A stale `.failed` entry from an earlier attempt must not turn
            // "Remove Download" into "Retry Download" on an episode that is
            // sitting on disk.
            (true,  true,  "Remove Download", "trash"),
        ]
        for (isDownloaded, isFailed, expectedLabel, expectedIcon) in cases {
            XCTAssertEqual(
                EpisodeDownloadHelper.downloadLabel(isDownloaded: isDownloaded, isFailed: isFailed),
                expectedLabel,
                "downloadLabel(isDownloaded: \(isDownloaded), isFailed: \(isFailed))"
            )
            XCTAssertEqual(
                EpisodeDownloadHelper.downloadIcon(isDownloaded: isDownloaded, isFailed: isFailed),
                expectedIcon,
                "downloadIcon(isDownloaded: \(isDownloaded), isFailed: \(isFailed))"
            )
            XCTAssertEqual(
                EpisodeDownloadHelper.accessibilityActionName(isDownloaded: isDownloaded, isFailed: isFailed),
                expectedLabel,
                "the VoiceOver action must name the same action the menu item names " +
                "(isDownloaded: \(isDownloaded), isFailed: \(isFailed))"
            )
        }
    }

    /// The helper must not keep a variant that answers from `isDownloaded`
    /// alone. A surviving one-argument overload is how a call site silently
    /// keeps the old behaviour: it still compiles, still renders, and no test
    /// notices — the defaulted-parameter trap this branch has already been
    /// bitten by once (`handleDownloadCompleted`'s `response`).
    func test_theHelper_keepsNoVariantThatDecidesFromIsDownloadedAlone() throws {
        let source = Self.codeOnly(try Self.source(at: "YourPods/YourPods/Utils/EpisodeDownloadHelper.swift"))
        for producer in ["downloadLabel", "downloadIcon", "accessibilityActionName"] {
            XCTAssertFalse(
                source.contains("func \(producer)(isDownloaded: Bool)"),
                "EpisodeDownloadHelper.\(producer) must not keep a variant that decides from " +
                "isDownloaded alone — every caller has to answer the failed question, or it " +
                "silently keeps offering \"Download\" for a download that failed"
            )
            XCTAssertTrue(
                source.contains("func \(producer)(isDownloaded: Bool, isFailed: Bool)"),
                "EpisodeDownloadHelper.\(producer) must take the failed state"
            )
        }
    }

    /// The three words are user-visible, so they have to be translatable. Two
    /// of them reach the UI as a plain `String` through
    /// `Label(_ title: S, systemImage:)`, which binds `StringProtocol` and
    /// renders verbatim — a raw literal there is English in every language, in
    /// silence. Only `String(localized:)` inside the helper can save them.
    func test_everyBranchOfTheHelper_producesATranslatableString() throws {
        let source = Self.codeOnly(try Self.source(at: "YourPods/YourPods/Utils/EpisodeDownloadHelper.swift"))
        for key in ["Download", "Remove Download", "Retry Download"] {
            XCTAssertTrue(
                source.contains("String(localized: \"\(key)\""),
                "\"\(key)\" must reach the UI through String(localized:) — the helper returns a " +
                "String, and a String handed to Label/Text renders verbatim in every language"
            )
        }
    }

    /// And the keys they name have to actually be in the catalog, translated.
    /// Reusing three keys that already ship beats minting a fourth: the whole
    /// point of routing every screen through one helper is that German cannot
    /// drift between two screens.
    func test_theThreeDownloadActionKeys_areTranslatedInEveryLanguage() throws {
        let catalog = try Self.catalogStrings()
        for key in ["Download", "Remove Download", "Retry Download"] {
            let missing = Self.languagesMissingATranslation(for: key, in: catalog)
            XCTAssertEqual(
                missing, [],
                "\"\(key)\" is missing a translated value in \(missing.joined(separator: ", "))"
            )
        }
    }

    /// Self-check: the catalog reader above must be able to report a miss. A
    /// key that is not in the catalog at all is the strongest form of the
    /// failure it exists to catch (adding a fourth key instead of reusing
    /// these three).
    func test_theCatalogReader_reportsAKeyThatIsNotThere() throws {
        let catalog = try Self.catalogStrings()
        let missing = Self.languagesMissingATranslation(
            for: "Retry Download (this key does not exist)", in: catalog)
        XCTAssertEqual(missing, Self.languages, "an absent key must be reported missing in every language")
    }

    // MARK: - 2. Every screen routes through it

    func test_everyEpisodeScreen_feedsTheFailedStateIntoItsDownloadAffordance() throws {
        for screen in Self.episodeListScreens {
            let source = Self.codeOnly(try Self.source(at: screen.path))
            for producer in ["EpisodeDownloadHelper.downloadLabel(",
                             "EpisodeDownloadHelper.downloadIcon(",
                             "EpisodeDownloadHelper.accessibilityActionName("] {
                for argument in Self.arguments(after: producer, in: source) {
                    XCTAssertTrue(
                        argument.contains("isFailed:"),
                        "\(screen.path): \(producer)…) decides from isDownloaded alone, so a failed " +
                        "download is offered as a fresh \"Download\" — argument was `\(argument)`"
                    )
                }
            }
        }
    }

    /// `EpisodeRow` renders the retry glyph and the failure-aware VoiceOver
    /// action, but only from the `isDownloadFailed` its caller passes. A screen
    /// that constructs one without it gets the neutral affordance no matter what
    /// the helper says — which is exactly how `AllRecentEpisodesView` came to be
    /// the one screen with no failure state at all.
    func test_everyScreenThatBuildsAnEpisodeRow_passesTheFailedState() throws {
        for screen in Self.episodeListScreens {
            let source = Self.codeOnly(try Self.source(at: screen.path))
            let constructions = Self.arguments(after: "EpisodeRow(", in: source)
            guard !constructions.isEmpty else { continue }
            for argument in constructions {
                XCTAssertTrue(
                    argument.contains("isDownloadFailed:"),
                    "\(screen.path): an EpisodeRow built without isDownloadFailed shows the " +
                    "never-tried glyph for a failed download and tells VoiceOver \"Download\""
                )
            }
        }
    }

    /// `EpisodeDetailSheet` is the single-episode screen. It does not use the
    /// menu-label vocabulary, but it must still distinguish a failed attempt —
    /// the red glyph and the spoken value are its whole failure affordance.
    func test_theEpisodeDetailSheet_stillDistinguishesAFailedAttempt() throws {
        let source = Self.codeOnly(try Self.source(at: "YourPods/YourPods/Views/EpisodeDetailSheet.swift"))
        XCTAssertTrue(
            source.contains("EpisodeDownloadHelper.isDownloadFailed("),
            "EpisodeDetailSheet must derive the failed state from the shared helper"
        )
        XCTAssertTrue(
            source.contains("\"Download failed. Retry\""),
            "and say so to VoiceOver — the glyph alone is half an affordance"
        )
    }

    // MARK: - 3. …without invalidating the screen on every progress tick

    /// The tracked scope is `body` plus every `@ViewBuilder` member `body`
    /// calls: they are one `withObservationTracking` call, not several. A tap
    /// handler is not — it runs outside view construction — which is why
    /// `PodcastDetailView.downloadAction` may read `activeDownloads` and
    /// `PodcastDetailView.body` may not.
    func test_noEpisodeScreen_readsActiveDownloadsInItsViewBuildingScope() throws {
        for screen in Self.episodeListScreens {
            let scope = try Self.viewBuildingScope(ofType: screen.type,
                                                   in: try Self.source(at: screen.path))
            XCTAssertFalse(
                Self.codeOnly(scope).contains("activeDownloads"),
                "\(screen.type) reads DownloadManager.activeDownloads while building its own view. " +
                "That property changes on every progress tick, and body + its @ViewBuilder members " +
                "are a single tracked scope, so every tick re-runs the whole screen's filter/sort. " +
                "Put the read in the row view (see PodcastDetailView.DownloadObservingEpisodeRow)."
            )
        }
    }

    /// The other direction: a screen that satisfies the test above by simply
    /// deleting the read has no failure affordance at all, and would pass.
    ///
    /// `EpisodeRow` is skipped here, unlike everywhere else in this class: it
    /// is the shared leaf every other entry's wrapper delegates to, and by
    /// design takes `isDownloading`/`isDownloadFailed` as parameters rather
    /// than reading `activeDownloads` itself — there is no wrapper struct
    /// inside `EpisodeRow.swift` for the read to have moved into. Each of its
    /// callers (every other entry in `episodeListScreens`) owns that read in
    /// its own `DownloadObserving...Row` wrapper, which this same assertion
    /// already covers for them.
    func test_everyEpisodeScreen_stillReadsActiveDownloads_inARowView() throws {
        for screen in Self.episodeListScreens where screen.type != "EpisodeRow" {
            let source = Self.codeOnly(try Self.source(at: screen.path))
            XCTAssertTrue(
                source.contains("activeDownloads[episode.guid]"),
                "\(screen.path) must still read downloadManager.activeDownloads[episode.guid] " +
                "somewhere — moved into a row view is the fix; deleted is the bug"
            )
        }
    }

    /// A scan is only as good as its region: a renamed declaration or a
    /// brace-matching slip returns a short string, and every
    /// `XCTAssertFalse(scope.contains(…))` above passes forever.
    func test_theScannedViewBuildingScopes_actuallyCoverEachScreen() throws {
        for screen in Self.episodeListScreens {
            let scope = try Self.viewBuildingScope(ofType: screen.type,
                                                   in: try Self.source(at: screen.path))
            XCTAssertTrue(
                scope.contains("var body: some View {"),
                "\(screen.type)'s scanned scope must contain its body"
            )
            XCTAssertFalse(
                scope.contains("struct EpisodeRow"),
                "\(screen.type)'s scanned scope must stop at the end of the parent type — " +
                "spilling into the row views is how a legitimate read gets flagged"
            )
        }
    }

    // MARK: - Source access

    private static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static func source(at repoRelativePath: String) throws -> String {
        try String(contentsOf: repoRoot().appendingPathComponent(repoRelativePath), encoding: .utf8)
    }

    /// Whole-line `//` comments removed, so this class's assertions read code
    /// rather than the prose that explains the code. Every one of these files
    /// documents `activeDownloads` at length; a raw-file scan is a guard its own
    /// doc comments satisfy (the defect `QueueViewLayoutTests` and
    /// `PodcastDetailViewLayoutTests` were both caught making).
    private static func codeOnly(_ source: String) -> String {
        source
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// The text of every region SwiftUI evaluates while building `type`'s view:
    /// its `body`, plus every `@ViewBuilder` member declared inside the type or
    /// one of its extensions. Action handlers are deliberately excluded — a
    /// closure invoked on tap runs outside `withObservationTracking`, so a read
    /// there creates no dependency.
    static func viewBuildingScope(ofType type: String, in source: String) throws -> String {
        var typeRegions: [String] = []
        for marker in ["struct \(type): View {", "extension \(type) {"] {
            var searchStart = source.startIndex
            while let range = source.range(of: marker, range: searchStart..<source.endIndex) {
                typeRegions.append(try braceMatched(from: range.upperBound, in: source))
                searchStart = range.upperBound
            }
        }
        guard !typeRegions.isEmpty else { throw SourceError.markerNotFound("struct \(type): View {") }

        var scope = ""
        for region in typeRegions {
            for marker in ["var body: some View {", "@ViewBuilder"] {
                var searchStart = region.startIndex
                while let range = region.range(of: marker, range: searchStart..<region.endIndex) {
                    // For `@ViewBuilder` the declaration's opening brace is on
                    // the next line or two; for `body` the marker ends on it.
                    guard let open = region.range(of: "{", range: range.upperBound..<region.endIndex) else { break }
                    let start = marker == "@ViewBuilder" ? open.upperBound : range.upperBound
                    // The declaration text is kept so the region self-check can
                    // recognise what it extracted.
                    scope += "\n" + String(region[range.lowerBound..<start])
                        + (try braceMatched(from: start, in: region))
                    searchStart = range.upperBound
                }
            }
        }
        return scope
    }

    /// The text from `start` (just inside an opening brace) up to its matching
    /// close.
    private static func braceMatched(from start: String.Index, in source: String) throws -> String {
        var depth = 1
        var index = start
        while depth > 0, index < source.endIndex {
            let ch = source[index]
            if ch == "{" { depth += 1 }
            if ch == "}" { depth -= 1 }
            index = source.index(after: index)
        }
        guard depth == 0 else { throw SourceError.unbalancedBraces }
        return String(source[start..<index])
    }

    /// Every balanced argument list following `marker`, joined onto one line.
    /// Call sites wrap; a line-at-a-time scanner reads an empty argument, calls
    /// it a violation, and gets switched off.
    ///
    /// Matches must start on an identifier boundary. `"EpisodeRow("` is a
    /// substring of `"DownloadObservingEpisodeRow("`, and treating the wrapper's
    /// construction as an `EpisodeRow` one demands an argument it does not take
    /// — a false failure that would push the fix in the wrong direction.
    static func arguments(after marker: String, in source: String) -> [String] {
        var out: [String] = []
        var searchStart = source.startIndex
        while let range = source.range(of: marker, range: searchStart..<source.endIndex) {
            searchStart = range.upperBound
            if range.lowerBound > source.startIndex {
                let previous = source[source.index(before: range.lowerBound)]
                if previous.isLetter || previous.isNumber || previous == "_" { continue }
            }
            var depth = 1
            var index = range.upperBound
            var text = ""
            var inString = false
            var escaped = false
            while depth > 0, index < source.endIndex {
                let ch = source[index]
                index = source.index(after: index)
                if escaped { text.append(ch); escaped = false; continue }
                if ch == "\\" { text.append(ch); escaped = true; continue }
                if ch == "\"" { inString.toggle(); text.append(ch); continue }
                if !inString, ch == "(" { depth += 1 }
                if !inString, ch == ")" {
                    depth -= 1
                    if depth == 0 { break }
                }
                text.append(ch == "\n" ? " " : ch)
            }
            out.append(text.trimmingCharacters(in: .whitespaces))
        }
        return out
    }

    // MARK: - Catalog access

    static let languages = ["de", "es", "fr", "it", "nl"]

    private static func catalogStrings() throws -> [String: Any] {
        let url = repoRoot().appendingPathComponent("YourPods/YourPods/Localizable.xcstrings")
        let json = try JSONSerialization.jsonObject(with: try Data(contentsOf: url)) as? [String: Any]
        guard let strings = json?["strings"] as? [String: Any] else {
            throw SourceError.markerNotFound("strings")
        }
        return strings
    }

    private static func languagesMissingATranslation(for key: String, in catalog: [String: Any]) -> [String] {
        guard let entry = catalog[key] as? [String: Any],
              let localizations = entry["localizations"] as? [String: Any] else { return languages }
        return languages.filter { language in
            guard let unit = (localizations[language] as? [String: Any])?["stringUnit"] as? [String: Any],
                  let value = unit["value"] as? String,
                  unit["state"] as? String == "translated"
            else { return true }
            return value.isEmpty
        }
    }

    private enum SourceError: Error {
        case markerNotFound(String)
        case unbalancedBraces
    }
}
