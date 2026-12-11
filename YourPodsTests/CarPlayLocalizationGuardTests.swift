import UIKit
import XCTest
@testable import YourPods

/// CarPlay is the one screen the user cannot look away from, and it was the
/// screen most completely stuck in English.
///
/// The bug (found in an audit): every CarPlay template API takes a plain `String` —
/// `CPListItem(text:detailText:)`, `CPListSection(header:)`,
/// `CPListTemplate(title:)`, `emptyViewTitleVariants` — so
/// `header: "Up Next"` assigns an ordinary Swift literal. Nothing extracts it,
/// the catalog never sees it, and CarPlay renders the English bytes. A German
/// driver got a German phone and an English car.
///
/// The same three layers as `PlaybackAndAccountErrorCopyGuardTests`, because
/// each catches something the others cannot:
///
///   1. **Catalog** — every key exists, carries a translator comment, is
///      translated into all five shipping languages, and every translation
///      carries English's format specifiers. A key added to the code but never
///      to the catalog falls back to its `defaultValue`, which is English,
///      which is the original bug.
///   2. **Source** — the raw English literals are gone from `CarPlayService`.
///      Layer 1 passes just as happily with the key added *beside* the old
///      literal as with it added *instead of* it.
///   3. **Accessor** — each accessor resolves to the catalog's English for the
///      key this file names. This is the only layer that catches a typo in a
///      key: a misspelled key still compiles and still returns correct-looking
///      English, because `String(localized:defaultValue:)` falls back to the
///      default when the lookup misses.
///
/// Note on layers 1 and 3: they compare a *resolved* string against catalog
/// JSON, so they are the assertions here that a simulator with
/// `NSDoubleLocalizedStrings` enabled would fail spuriously (the resolved side
/// doubles, the JSON side does not). Recognition signature is a doubled value
/// in the failure message. Read the preference off the device's
/// `.GlobalPreferences.plist` before reading such a failure as a source defect
/// — `simctl spawn` needs a *booted* device and errors out on a shut-down one,
/// which looks identical to "not set".
///
/// **CarPlay cannot be exercised on the Simulator.** Nothing in this file
/// observed a CarPlay screen; it reads source text and catalog JSON. That is
/// the whole of the available evidence for this change.
final class CarPlayLocalizationGuardTests: XCTestCase {

    private static let languages = ["de", "es", "fr", "it", "nl"]

    // MARK: - Scanner
    //
    // Statics so the real scan and the self-checks share one decision
    // function. A test that re-derives its own copy of "what counts" drifts
    // from the scanner and keeps passing while the scanner rots.

    /// The argument labels CarPlay's `String`-typed APIs are actually called
    /// with in `CarPlayService`, plus the two `emptyView*Variants` array
    /// assignments.
    ///
    /// `sectionIndexTitle:` is deliberately absent and is not a hole: it is
    /// only ever passed `nil` here, and the marker is matched
    /// case-sensitively, so `sectionIndexTitle:` does not collide with
    /// `title:`.
    ///
    /// **No trailing space.** These used to read `"header: "`, and that single
    /// character was the blind spot review found — in a worse form than the
    /// `""`-return path it was traced through. A wrapped call site puts the
    /// marker at the *end* of its line:
    ///
    /// ```
    /// sections.append(CPListSection(items: items, header:
    ///     "Up Next", sectionIndexTitle: nil))
    /// ```
    ///
    /// and no editor leaves trailing whitespace there. So `range(of: "header: ")`
    /// found nothing, `argument` returned **nil**, and the site was invisible to
    /// `violations` *and* to `markerHits` — the failure happened before any of
    /// the emptiness logic ran, so neither the scan nor the floor could see it.
    /// A bare English literal in that shape would have regrown with no red
    /// anywhere in the suite.
    static let markers = [
        "text:",
        "detailText:",
        "detailText =",
        "header:",
        "title:",
        "label:",
        "emptyViewTitleVariants =",
        "emptyViewSubtitleVariants =",
    ]

    struct Violation { let line: Int; let text: String; let marker: String }

    /// The first occurrence of `marker` that begins a token.
    ///
    /// Dropping the markers' trailing space widened what they match, so the
    /// boundary has to be stated rather than left to luck: `text:` must not be
    /// found inside `context:`, and `title:` must not be found inside
    /// `sectionIndexTitle:`. Case already separates the second pair; this
    /// separates both, and keeps separating them if a call site is renamed.
    static func markerRange(of marker: String, in line: String) -> Range<String.Index>? {
        var searched = line.startIndex..<line.endIndex
        while let found = line.range(of: marker, range: searched) {
            if found.lowerBound == line.startIndex { return found }
            let preceding = line[line.index(before: found.lowerBound)]
            if !(preceding.isLetter || preceding.isNumber || preceding == "_") { return found }
            searched = found.upperBound..<line.endIndex
        }
        return nil
    }

    /// The argument expression that follows `marker`, read with string and
    /// bracket awareness.
    ///
    /// Stops at the first `,` at depth 0 (the next argument), at a closing
    /// bracket that would take depth below 0 (the end of the enclosing call),
    /// or at the end of a line while depth is 0 **and something has actually
    /// been read**.
    ///
    /// That last clause is load-bearing in both directions, and getting only
    /// half of it right is a silent hole rather than a loud one:
    ///
    ///   * Stopping at end-of-line is what keeps `let detailText: String` — a
    ///     *declaration*, three lines above the real assignment — from
    ///     swallowing the assignment below it and reporting the violation on
    ///     the wrong line. `test_violations_reportCorrectLineNumbers` pins it.
    ///   * Requiring a non-empty accumulation is what stops a line that ends
    ///     *immediately* after its marker — `header:` with the literal wholly on
    ///     the next line and no bracket left open — from returning `""` and
    ///     being called clean by `containsNonEmptyLiteral` while `markerHits`
    ///     counted the site anyway, leaving the floor unmoved too.
    ///
    /// That second one is the *latent* half of the blind spot review found, and
    /// on its own it was unreachable: it needs the source line to carry trailing
    /// whitespace, because the markers used to end in a space. Without that
    /// space `range(of:)` matched nothing at all and this returned **nil** —
    /// same silence, one step earlier. Both halves are closed: the markers no
    /// longer carry the space (see `markers`), and an empty read no longer
    /// terminates the scan.
    ///
    /// Only the *leading* blank is skipped. Once any text has been read the
    /// ordinary end-of-line stop applies again, so the declaration case is
    /// unaffected: it reads `String` on its own line and stops there.
    ///
    /// Interpolation is not bracket nesting: `"Connecting… — \(name)"` is one
    /// string, and its `\(` is an escape inside it, so depth must not move
    /// while `inString`.
    static func argument(after marker: String, atLine index: Int, in lines: [String]) -> String? {
        guard let start = markerRange(of: marker, in: lines[index]) else { return nil }
        var argument = ""
        var depth = 0
        var inString = false
        var escaped = false
        var line = index

        while line < lines.count, line < index + 8 {
            let text = line == index ? String(lines[index][start.upperBound...]) : lines[line]
            for character in text {
                if escaped { argument.append(character); escaped = false; continue }
                if character == "\\" { argument.append(character); escaped = true; continue }
                if character == "\"" { inString.toggle(); argument.append(character); continue }
                if !inString {
                    if character == "(" || character == "[" { depth += 1 }
                    if character == ")" || character == "]" {
                        depth -= 1
                        if depth < 0 { return argument.trimmingCharacters(in: .whitespaces) }
                    }
                    if character == ",", depth == 0 {
                        return argument.trimmingCharacters(in: .whitespaces)
                    }
                }
                argument.append(character)
            }
            let readSoFar = argument.trimmingCharacters(in: .whitespaces)
            if depth == 0, !inString, !readSoFar.isEmpty { return readSoFar }
            argument.append(" ")   // the newline is a token separator
            line += 1
        }
        return argument.trimmingCharacters(in: .whitespaces)
    }

    /// True when `expression` contains at least one string literal that has
    /// characters in it.
    ///
    /// The emptiness test is not a nicety. `descriptor(id:for:)` writes
    /// `title: template.title ?? ""` — a fallback inside the structural
    /// descriptor `shouldRebuildRoot` diffs on, never shown to anyone. A scan
    /// that only asked "is there a quote here" reported it as a localization
    /// defect, and the fix for it would have been to put an empty string in
    /// the catalog: exactly the degenerate empty key
    /// `LocalizationCatalogGuardTests.isDegenerate` exists to keep out. A
    /// literal with no characters carries no copy and cannot be translated.
    static func containsNonEmptyLiteral(_ expression: String) -> Bool {
        var inString = false
        var escaped = false
        var length = 0

        for character in expression {
            if escaped { length += 1; escaped = false; continue }
            if inString, character == "\\" { escaped = true; continue }
            if character == "\"" {
                if inString, length > 0 { return true }
                inString.toggle()
                length = 0
                continue
            }
            if inString { length += 1 }
        }
        return false
    }

    /// A finding is a CarPlay `String` argument whose expression contains a
    /// non-empty bare string literal and does not go through
    /// `String(localized:`.
    ///
    /// Looking *inside* the argument rather than at its first character is the
    /// whole point. Two of the original 25 literals were *interpolated*
    /// (`"Connecting… — \(current.podcastTitle)"`), two more interpolated a
    /// count, and one was an all-literal *ternary*
    /// (`silenceOn ? "Silence On" : "Silence"`) whose argument begins with an
    /// identifier. A prefix-anchored scan sees none of those five — which is
    /// exactly the hole review found in an earlier guard's source table.
    static func violations(in contents: String) -> [Violation] {
        var out: [Violation] = []
        let lines = contents.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("//"), !trimmed.hasPrefix("*"), !trimmed.hasPrefix("/*") else { continue }
            for marker in markers {
                guard let argument = argument(after: marker, atLine: index, in: lines) else { continue }
                guard containsNonEmptyLiteral(argument) else { continue }
                if argument.contains("String(localized:") { continue }
                out.append(Violation(line: index + 1, text: trimmed, marker: marker))
            }
        }
        return out
    }

    /// Every place a marker appears **and yields an argument the scanner can
    /// read**, violation or not.
    ///
    /// A scan that matches nothing reports zero violations and looks identical
    /// to a clean file. `markerHits` is what the floor below is measured
    /// against, so a renamed API or a reformatted call site fails loudly
    /// instead of silently disarming the guard.
    ///
    /// An empty argument does **not** count, and that is the whole point of the
    /// distinction. Before the fix above, a marker at end-of-line returned `""`
    /// — which is not `nil`, so this counted the site while `violations` could
    /// not see it. The floor then certified as healthy exactly the read failure
    /// it exists to catch. Counting only what the scanner actually read makes
    /// "this site is in the floor" and "this site is examined" the same claim.
    static func markerHits(in contents: String) -> Int {
        let lines = contents.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var hits = 0
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("//"), !trimmed.hasPrefix("*"), !trimmed.hasPrefix("/*") else { continue }
            for marker in markers {
                guard let read = argument(after: marker, atLine: index, in: lines), !read.isEmpty
                else { continue }
                hits += 1
            }
        }
        return hits
    }

    // MARK: - Layer 1: the catalog

    /// key → the English it must carry, byte for byte.
    ///
    /// Pinned here as well as in the catalog because nine of these twenty-five
    /// sentences are *also* the English of an existing literal-keyed entry
    /// ("No Connection", "Now Playing", "Up Next", "Nothing Playing",
    /// "Recently Updated", "Downloaded episodes are still available.",
    /// "Connecting…", "Podcasts", "%lld episodes"). Their translations were
    /// copied from those entries byte for byte so the car and the phone cannot
    /// say the same thing two ways. If the English here is edited, this table
    /// is the one place that records what it used to be — and the sibling entry
    /// it was kept in step with.
    ///
    /// The two count-bearing keys carry their *rendered* template: `%lld` for
    /// the badge, and the `other` plural variant for the episode count.
    static let expected: [String: String] = [
        "carplay.offline.title": "No Connection",
        "carplay.offline.detail": "Downloaded episodes are still available.",
        "carplay.nowPlaying.title": "Now Playing",
        "carplay.nowPlaying.section.upNext": "Up Next",
        "carplay.nowPlaying.empty.title": "Nothing Playing",
        "carplay.nowPlaying.empty.subtitle": "Select a podcast to start listening.",
        "carplay.recent.title": "Recent",
        "carplay.recent.section": "Recently Updated",
        "carplay.recent.empty.title": "All Caught Up!",
        "carplay.recent.empty.subtitle": "No new episodes to play.",
        "carplay.podcasts.title": "Podcasts",
        "carplay.podcasts.librarySection": "Library (%lld)",
        "carplay.podcasts.otherSection": "Other",
        "carplay.podcasts.empty.title": "No Subscriptions",
        "carplay.podcasts.empty.subtitle": "Add podcasts on your phone",
        "carplay.podcast.episodeCount": "%lld episodes",
        "carplay.button.silenceOn": "Silence On",
        "carplay.button.silence": "Silence",
        "carplay.button.previousChapter": "Prev Ch",
        "carplay.button.nextChapter": "Next Ch",
        "carplay.button.markPlayed": "Played",
        "carplay.button.favorite": "Star",
        "carplay.button.volumeBoost": "Boost",
        "carplay.button.sleepTimer": "Sleep",
        // A pushed screen's title, not a rasterised button: no 54 pt budget, so
        // it is deliberately keyed outside carplay.button.* — which is also
        // what keeps test_everyButtonLabelFitsTheRasterisedButton measuring
        // eight.
        "carplay.more.title": "More",
        // Deliberately NOT carplay.* — see NowPlayingSubtitleCopy.
        "nowPlaying.subtitle.connecting": "Connecting…",
        "nowPlaying.subtitle.noConnection": "No connection",
        "nowPlaying.subtitle.frame": "%@ — %@",
    ]

    /// The key whose English is a plural template rather than a flat string.
    private static let pluralKeys: Set<String> = ["carplay.podcast.episodeCount"]

    func test_everyCarPlayKeyIsInTheCatalogWithTheExpectedEnglish() throws {
        let strings = try catalogStrings()
        for (key, english) in Self.expected.sorted(by: { $0.key < $1.key }) {
            guard let entry = strings[key] as? [String: Any] else {
                XCTFail("'\(key)' is not in Localizable.xcstrings — CarPlay renders its English defaultValue in every language")
                continue
            }
            let comment = (entry["comment"] as? String) ?? ""
            XCTAssertFalse(comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                "'\(key)' has no translator comment — a translator cannot see a CarPlay screen, so say where it appears and how much room it has")

            let localizations = (entry["localizations"] as? [String: Any]) ?? [:]
            guard let en = Self.rendering(of: localizations["en"]) else {
                XCTFail("'\(key)' has no English localization")
                continue
            }
            XCTAssertEqual(en, english,
                "'\(key)' English drifted from the literal it replaced")
        }
    }

    func test_everyCarPlayKeyIsTranslatedIntoEveryShippingLanguage() throws {
        let strings = try catalogStrings()
        var missing: [String] = []
        for key in Self.expected.keys.sorted() {
            let localizations = ((strings[key] as? [String: Any])?["localizations"] as? [String: Any]) ?? [:]
            for language in Self.languages {
                guard let translated = Self.rendering(of: localizations[language]),
                      !translated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    missing.append("\(key) [\(language)]")
                    continue
                }
            }
        }
        XCTAssertTrue(missing.isEmpty, """
        CarPlay renders English in the languages these are missing, and the
        driver cannot look away from it:

          \(missing.joined(separator: "\n  "))
        """)
    }

    /// A dropped or retyped specifier is a crash, in one language only.
    ///
    /// Calls `LocalizationCatalogGuardTests`' scanner rather than re-deriving
    /// the rule: a second copy of "what counts as parity" drifts from the first
    /// and keeps passing while the first rots.
    func test_everyCarPlayTranslation_carriesEnglishsFormatSpecifiers() throws {
        let strings = try catalogStrings()
        var findings: [String] = []
        var comparisons = 0

        for key in Self.expected.keys.sorted() {
            let localizations = ((strings[key] as? [String: Any])?["localizations"] as? [String: Any]) ?? [:]
            guard let english = Self.rendering(of: localizations["en"]) else { continue }
            for language in Self.languages {
                guard let translated = Self.rendering(of: localizations[language]) else { continue }
                comparisons += 1
                for failure in LocalizationCatalogGuardTests.parityFailures(english: english, translated: translated) {
                    findings.append("\(key) [\(language)]: \(failure)")
                }
            }
        }

        XCTAssertEqual(comparisons, Self.expected.count * Self.languages.count,
            "only \(comparisons) translations compared — the walk is broken, not the catalog clean")
        XCTAssertTrue(findings.isEmpty, """
        Format specifiers do not match English. This crashes in that language
        and nowhere else:

          \(findings.joined(separator: "\n  "))
        """)
    }

    /// The episode count governs a noun, so every language needs both plural
    /// categories filled in — `LocalizationPluralGuardTests` proves the key
    /// *has* rules, this proves they are not the same string twice.
    func test_theEpisodeCountHasARealSingularInEveryLanguage() throws {
        let strings = try catalogStrings()
        let localizations = ((strings["carplay.podcast.episodeCount"] as? [String: Any])?["localizations"] as? [String: Any]) ?? [:]
        var findings: [String] = []

        for language in ["en"] + Self.languages {
            let plural = ((localizations[language] as? [String: Any])?["variations"] as? [String: Any])?["plural"] as? [String: Any]
            let one = ((plural?["one"] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
            let other = ((plural?["other"] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
            guard let one, let other else {
                findings.append("\(language): missing a plural category")
                continue
            }
            if one == other { findings.append("\(language): singular and plural are the same string, \(one.debugDescription)") }
        }

        XCTAssertTrue(findings.isEmpty, """
        The episode count reads "1 episodes" in these languages:

          \(findings.joined(separator: "\n  "))
        """)
    }

    // MARK: - Layer 2: the source

    /// Repo-relative path → the minimum number of scanned call sites it must
    /// still contain. Written as a table rather than a single path so a second
    /// CarPlay file cannot be added later and go unscanned.
    ///
    /// The floor was **measured**, not guessed: the scanner matches 41
    /// arguments in this file today (24 of them the sites this task migrated,
    /// the rest declarations and non-copy arguments it correctly passes over).
    /// 35 leaves room for ordinary refactoring while still failing loudly if
    /// the call sites are reformatted out from under the marker list — a scan
    /// that matches nothing reports a clean file.
    static let scannedFiles: [(path: String, markerFloor: Int)] = [
        ("YourPods/YourPods/Services/CarPlayService.swift", 35),
    ]

    func test_noBareEnglishLiteralReachesACarPlayStringAPI() throws {
        var findings: [String] = []

        for file in Self.scannedFiles {
            let url = LocalizationCatalogFixture.repositoryRoot.appendingPathComponent(file.path)
            let contents = try XCTUnwrap(try? String(contentsOf: url, encoding: .utf8),
                "\(file.path) cannot be read — it moved or was renamed, and a scan that cannot open a file reports it clean")

            let hits = Self.markerHits(in: contents)
            XCTAssertGreaterThanOrEqual(hits, file.markerFloor, """
            \(file.path): the scanner matched only \(hits) CarPlay string arguments, \
            below its floor of \(file.markerFloor). The call sites were reformatted or the \
            API renamed, and a scan that matches nothing passes every assertion below it.
            """)

            for violation in Self.violations(in: contents) {
                findings.append("\(file.path):\(violation.line) [\(violation.marker.trimmingCharacters(in: .whitespaces))]  \(violation.text)")
            }
        }

        XCTAssertTrue(findings.isEmpty, """
        Bare English literal on a CarPlay String API:

          \(findings.joined(separator: "\n  "))

        CPListItem, CPListSection, CPListTemplate and emptyView*Variants all take
        a plain Swift String, so nothing extracts these and the catalog never
        sees them — CarPlay renders the English in all five languages, and the
        driver has no way to look away from it.

        Fix: route the string through CarPlayCopy / NowPlayingSubtitleCopy,
        which go through String(localized:defaultValue:comment:).
        """)
    }

    // MARK: - Self-check: the scanner can actually fire
    //
    // A scanner that matches nothing passes every test in its own file.
    // These are the twenty-five literals as they were actually written, before
    // the fix, plus the shapes that must NOT be flagged.

    func test_scannerCases() {
        let cases: [(source: String, flagged: Bool, why: String)] = [
            // --- the offline banner
            (#"                text: "No Connection","#, true, "plain literal argument"),
            (#"                detailText: "Downloaded episodes are still available.""#, true,
             "last argument on its own line, closing paren on the next"),
            (#"                detailText = "Connecting… — \(current.podcastTitle)""#, true,
             "INTERPOLATED assignment — the shape a prefix-anchored scan misses"),
            (#"                detailText = "No connection — \(current.podcastTitle)""#, true,
             "the second interpolated assignment"),

            // --- section headers and template titles
            (#"            sections.append(CPListSection(items: [item], header: "Now Playing", sectionIndexTitle: nil))"#, true,
             "header: mid-line, followed by another argument"),
            (#"            sections.append(CPListSection(items: items, header: "Up Next", sectionIndexTitle: nil))"#, true, "header:"),
            (#"        let template = CPListTemplate(title: "Now Playing", sections: sections)"#, true, "title:"),
            (#"            title: "Recent","#, true, "title: alone on a wrapped call's line"),
            (#"            sections: [CPListSection(items: items, header: "Recently Updated", sectionIndexTitle: nil)]"#, true,
             "header: inside an array literal inside another argument"),
            (#"        let template = CPListTemplate(title: "Podcasts", sections: sections)"#, true, "title:"),
            (#"            sections.append(CPListSection(items: items, header: "Library (\(items.count))", sectionIndexTitle: nil))"#, true,
             "INTERPOLATED count inside a header"),
            (#"                sections.append(CPListSection(items: items, header: "Other", sectionIndexTitle: nil))"#, true, "header:"),

            // --- empty-state variants
            (#"        template.emptyViewTitleVariants = ["Nothing Playing"]"#, true, "array assignment"),
            (#"        template.emptyViewSubtitleVariants = ["Select a podcast to start listening."]"#, true, "array assignment"),
            (#"        template.emptyViewTitleVariants = ["All Caught Up!"]"#, true, "array assignment"),
            (#"        template.emptyViewSubtitleVariants = ["No new episodes to play."]"#, true, "array assignment"),
            (#"        template.emptyViewTitleVariants = ["No Subscriptions"]"#, true, "array assignment"),
            (#"        template.emptyViewSubtitleVariants = ["Add podcasts on your phone"]"#, true, "array assignment"),

            // --- the podcast row
            (#"            detailText: "\(podcast.episodes.count) episodes""#, true,
             "INTERPOLATED count — and the unpluralized one"),

            // --- the Now Playing buttons
            (#"        let silenceButton = CPNowPlayingImageButton(image: labeledImage(systemName: silenceIcon, label: silenceOn ? "Silence On" : "Silence")) { [weak self] _ in"#, true,
             "an all-literal TERNARY: the argument starts with an identifier, so a prefix-anchored scan sees nothing"),
            (#"        let speedDownButton = CPNowPlayingImageButton(image: labeledImage(systemName: "minus", label: "Slower")) { [weak self] _ in"#, true,
             "label: after a systemName: that must NOT be localized"),
            (#"        let speedUpButton = CPNowPlayingImageButton(image: labeledImage(systemName: "plus", label: "Faster")) { [weak self] _ in"#, true, "label:"),
            (#"        let prevChapterButton = CPNowPlayingImageButton(image: labeledImage(systemName: "backward.end.fill", label: "Prev Ch")) { [weak self] _ in"#, true, "label:"),
            (#"        let nextChapterButton = CPNowPlayingImageButton(image: labeledImage(systemName: "forward.end.fill", label: "Next Ch")) { [weak self] _ in"#, true, "label:"),

            // --- shapes that must stay clean
            (#"            text: CarPlayCopy.offlineTitle,"#, false, "the fix: an accessor, no literal"),
            (#"        template.emptyViewTitleVariants = [CarPlayCopy.nowPlayingEmptyTitle]"#, false, "the fix, in array form"),
            (#"            sections.append(CPListSection(items: items, header: CarPlayCopy.librarySection(count: items.count), sectionIndexTitle: nil))"#, false,
             "the fix for the interpolated count"),
            (#"            let item = CPListItem(text: current.title, detailText: detailText)"#, false,
             "episode and podcast names are data, not copy"),
            (#"                sections.append(CPListSection(items: items, header: group.name, sectionIndexTitle: nil))"#, false,
             "a user-named group is data"),
            (#"        let item = CPListItem(text: podcast.title, detailText: CarPlayCopy.episodeCount(podcast.episodes.count))"#, false, "the fix"),
            (#"            title: String(localized: "carplay.recent.title", defaultValue: "Recent", comment: "…"),"#, false,
             "an explicit localized call is always fine, even inlined"),
            (#"    private func labeledImage(systemName: String, label: String) -> UIImage {"#, false,
             "a parameter DECLARATION, not a call — and it must not swallow the lines below it"),
            (#"            let detailText: String"#, false,
             "a local declaration; the real assignment is three lines down and belongs to its own line"),
            (#"                // detailText = "Connecting… — \(name)" is explained here"#, false, "comments are prose about the copy, not the copy"),
            (#"     * header: "Up Next" in a doc comment"#, false, "doc-comment continuation is exempt"),
            (#"        item.setImage(UIImage(systemName: "wifi.slash") ?? UIImage())"#, false,
             "an SF Symbol name is an identifier and must never be localized"),
            (#"            title: template.title ?? "","#, false,
             "an EMPTY fallback in the structural descriptor shouldRebuildRoot diffs on — no copy, and 'fixing' it would put a degenerate empty key in the catalog"),
            (#"            title: template.title ?? "Untitled","#, true,
             "…but the moment that fallback carries a word, it is copy again"),

            // --- the blind spot review found: the marker ENDS its line, with
            // the literal wholly on the next one and no bracket left open.
            // `argument` accumulated nothing and returned "" — not nil — so
            // containsNonEmptyLiteral called it clean AND markerHits counted
            // the site, leaving the floor unmoved. Both directions are pinned
            // so the fix cannot be undone by a "simplification".
            ("""
            sections.append(CPListSection(items: items, header:
                "Up Next", sectionIndexTitle: nil))
            """, true,
             "marker alone at end of line, literal on the next: the shape that could regrow a bare English literal with zero red anywhere"),
            ("""
            let template = CPListTemplate(title:
                "Podcasts", sections: sections)
            """, true,
             "same shape on title:, to prove the fix is in the reader and not special-cased to one marker"),
            ("""
            template.emptyViewTitleVariants =
                ["Nothing Playing"]
            """, true,
             "the assignment form of the same shape — the '=' markers wrap too"),
            ("""
            sections.append(CPListSection(items: items, header:
                CarPlayCopy.upNextSection, sectionIndexTitle: nil))
            """, false,
             "the same wrapped shape, fixed: following onto the next line must not start flagging accessors"),
            ("""
            let detailText: String
            if audioManager?.isBuffering == true {
                detailText = CarPlayCopy.offlineTitle
            }
            """, false,
             "the constraint the leading-blank rule must not break: a declaration reads 'String' on its own line and stops there, rather than running on into the lines below"),
        ]

        for (source, flagged, why) in cases {
            let hit = !Self.violations(in: source).isEmpty
            XCTAssertEqual(hit, flagged, "scanner disagreed on:\n  \(source)\n  because \(why)")
        }
    }

    /// The declaration/assignment pair on lines 524–528 of the original file is
    /// the one place the scanner could report the wrong line and send a reader
    /// three lines up from the real defect.
    func test_violations_reportCorrectLineNumbers() {
        let source = #"""
        if let current = audioManager?.currentItem {
            let detailText: String
            if audioManager?.isBuffering == true {
                detailText = "Connecting… — \(current.podcastTitle)"
            } else {
                detailText = current.podcastTitle
            }
        """#
        let found = Self.violations(in: source)
        XCTAssertEqual(found.count, 1, "expected exactly one violation, got \(found.map(\.line))")
        XCTAssertEqual(found.first?.line, 4,
                       "the violation is the assignment on line 4, not the declaration on line 2")
    }

    // MARK: - Layer 3: the accessors

    /// Ties each accessor to the key this file names.
    ///
    /// A misspelled key still compiles and still returns correct-looking
    /// English, because `String(localized:defaultValue:)` falls back to the
    /// default when the lookup misses — so nothing else here would notice it.
    /// Only comparing the resolved string against the catalog entry for the key
    /// we *claim* it uses can catch that.
    ///
    /// The two count-bearing accessors are resolved with a literal count and
    /// compared against their catalog template formatted with the same count,
    /// so the comparison stays a statement about the key rather than about
    /// number formatting.
    func test_everyAccessorResolvesToTheCatalogEnglishForItsKey() throws {
        let strings = try catalogStrings()
        let resolved: [String: String] = [
            "carplay.offline.title": CarPlayCopy.offlineTitle,
            "carplay.offline.detail": CarPlayCopy.offlineDetail,
            "carplay.nowPlaying.title": CarPlayCopy.nowPlayingTitle,
            "carplay.nowPlaying.section.upNext": CarPlayCopy.upNextSection,
            "carplay.nowPlaying.empty.title": CarPlayCopy.nowPlayingEmptyTitle,
            "carplay.nowPlaying.empty.subtitle": CarPlayCopy.nowPlayingEmptySubtitle,
            "carplay.recent.title": CarPlayCopy.recentTitle,
            "carplay.recent.section": CarPlayCopy.recentSection,
            "carplay.recent.empty.title": CarPlayCopy.recentEmptyTitle,
            "carplay.recent.empty.subtitle": CarPlayCopy.recentEmptySubtitle,
            "carplay.podcasts.title": CarPlayCopy.podcastsTitle,
            "carplay.podcasts.librarySection": CarPlayCopy.librarySection(count: 7),
            "carplay.podcasts.otherSection": CarPlayCopy.otherSection,
            "carplay.podcasts.empty.title": CarPlayCopy.podcastsEmptyTitle,
            "carplay.podcasts.empty.subtitle": CarPlayCopy.podcastsEmptySubtitle,
            "carplay.podcast.episodeCount": CarPlayCopy.episodeCount(7),
            "carplay.button.silenceOn": CarPlayCopy.silenceOn,
            "carplay.button.silence": CarPlayCopy.silenceOff,
            "carplay.button.previousChapter": CarPlayCopy.previousChapter,
            "carplay.button.nextChapter": CarPlayCopy.nextChapter,
            "carplay.button.markPlayed": CarPlayCopy.markPlayed,
            "carplay.button.favorite": CarPlayCopy.favorite,
            "carplay.button.volumeBoost": CarPlayCopy.volumeBoost,
            "carplay.button.sleepTimer": CarPlayCopy.sleepTimer,
            "carplay.more.title": CarPlayCopy.moreTitle,
            "nowPlaying.subtitle.connecting": NowPlayingSubtitleCopy.connecting,
            "nowPlaying.subtitle.noConnection": NowPlayingSubtitleCopy.noConnection,
            "nowPlaying.subtitle.frame": NowPlayingSubtitleCopy.framed(status: "%@", show: "%@"),
        ]

        XCTAssertEqual(Set(resolved.keys), Set(Self.expected.keys),
            "the accessor table and the key table disagree — one of them was edited alone")

        for (key, text) in resolved.sorted(by: { $0.key < $1.key }) {
            let localizations = ((strings[key] as? [String: Any])?["localizations"] as? [String: Any]) ?? [:]
            guard let english = Self.rendering(of: localizations["en"]) else {
                XCTFail("'\(key)' has no English in the catalog")
                continue
            }
            let want = Self.expected[key].map { $0.contains("%lld") ? String(format: english, 7) : english } ?? english
            XCTAssertEqual(text, want,
                "the accessor for '\(key)' does not resolve to that key's catalog English. Either the key is misspelled at the call site — and the defaultValue is masking it — or the catalog English moved.")
        }
    }

    /// The buttons are the only strings here with a hard pixel budget:
    /// `labeledImage(systemName:label:)` rasterises them at 11 pt semibold into
    /// a 54 pt-wide rect, and a label wider than that wraps out of the 18 pt
    /// height and is clipped. Every translation was measured; this keeps them
    /// measured.
    ///
    /// English `"Silence On"` is over budget and is exempt: it is pre-existing,
    /// it is not this change's to alter, and pinning it as a failure would mean
    /// a red suite for something nobody here introduced.
    ///
    /// The exemption **expires by itself**. It is still measured, and the
    /// measurement is asserted to be over budget — so shortening the English
    /// under 54 pt turns the exemption into dead code and says so, instead of
    /// sitting there forever excusing a string that no longer needs excusing.
    /// Every entry must also be matched by a real label, or an exemption for a
    /// value nobody ships would silently excuse nothing.
    func test_everyButtonLabelFitsTheRasterisedButton() throws {
        let strings = try catalogStrings()
        let buttonKeys = Self.expected.keys.filter { $0.hasPrefix("carplay.button.") }.sorted()
        XCTAssertEqual(buttonKeys.count, 8, "the button set changed — remeasure before widening this test")

        let font = UIFont.systemFont(ofSize: 11, weight: .semibold)
        let budget: CGFloat = 54
        let knownOverWideEnglish: Set<String> = ["Silence On"]

        var findings: [String] = []
        var measured = 0
        var exemptionsSeen: Set<String> = []

        for key in buttonKeys {
            let localizations = ((strings[key] as? [String: Any])?["localizations"] as? [String: Any]) ?? [:]
            for language in ["en"] + Self.languages {
                guard let value = Self.rendering(of: localizations[language]) else { continue }
                measured += 1
                let width = (value as NSString).size(withAttributes: [.font: font]).width

                if language == "en", knownOverWideEnglish.contains(value) {
                    exemptionsSeen.insert(value)
                    XCTAssertGreaterThan(width, budget, """
                    \(value.debugDescription) is exempted here as pre-existing over-wide English, \
                    but it now measures \(width) pt — inside the \(budget) pt budget. The exemption \
                    has expired: delete it from knownOverWideEnglish and let this label be measured \
                    like every other one.
                    """)
                    continue
                }

                if width > budget {
                    findings.append(String(format: "%@ [%@] %@ — %.1f pt, budget %.0f pt",
                                           key, language, value.debugDescription, width, budget))
                }
            }
        }

        XCTAssertEqual(measured, buttonKeys.count * (Self.languages.count + 1),
                       "only \(measured) button labels measured — the walk is broken, not the labels short")
        XCTAssertEqual(exemptionsSeen, knownOverWideEnglish,
                       "knownOverWideEnglish excuses \(knownOverWideEnglish.subtracting(exemptionsSeen).sorted()), which no button label carries — a stale exemption excuses nothing while looking deliberate")
        XCTAssertTrue(findings.isEmpty, """
        These CarPlay button labels are wider than the button they are drawn
        into, so they wrap out of an 18 pt-tall rect and are clipped mid-word:

          \(findings.joined(separator: "\n  "))

        Abbreviate, as English already does for 'Prev Ch' / 'Next Ch'.
        """)
    }

    func test_emptyLiteralsAreNotCopy() {
        let cases: [(String, Bool, String)] = [
            (#""No Connection""#, true, "an ordinary literal"),
            (#""""#, false, "the empty literal carries nothing to translate"),
            (#"template.title ?? """#, false, "an empty fallback beside a non-literal"),
            (#"silenceOn ? "Silence On" : "Silence""#, true, "either branch of a ternary counts"),
            (#"isOn ? title : """#, false, "a variable plus an empty fallback is still no copy"),
            (#""\(podcast.episodes.count) episodes""#, true, "an interpolated literal has characters of its own"),
            (#""\(name)""#, true,
             "interpolation-only is still a literal the compiler builds; it carries no English but it is not the empty-fallback shape, and flagging it is the safe side"),
            (#"CarPlayCopy.offlineTitle"#, false, "no literal at all"),
            (#""a \" b""#, true, "an escaped quote does not close the literal"),
        ]
        for (expression, expected, why) in cases {
            XCTAssertEqual(Self.containsNonEmptyLiteral(expression), expected,
                           "disagreed on \(expression) — \(why)")
        }
    }

    /// A floor that can never fail is not a floor. Proves the marker count is
    /// a real measurement of the file rather than a constant the scan happens
    /// to satisfy.
    func test_markerHits_countsRealCallSitesAndNotComments() {
        XCTAssertEqual(Self.markerHits(in: #"        template.emptyViewTitleVariants = [CarPlayCopy.x]"#), 1)
        XCTAssertEqual(Self.markerHits(in: #"        // template.emptyViewTitleVariants = [CarPlayCopy.x]"#), 0,
                       "a commented-out call site is not a call site")
        XCTAssertEqual(Self.markerHits(in: #"            let item = CPListItem(text: a, detailText: b)"#), 2,
                       "two markers on one line are two hits")
        XCTAssertEqual(Self.markerHits(in: #"            sections.append(CPListSection(items: i, header: h, sectionIndexTitle: nil))"#), 1,
                       "sectionIndexTitle: must not be read as title:")

        // The floor counts sites the scanner actually READ. A marker whose
        // argument comes back empty is a failed read, not a call site, and
        // counting it would let the floor certify the very failure it exists
        // to catch.
        XCTAssertEqual(Self.markerHits(in: """
        sections.append(CPListSection(items: items, header:
            "Up Next", sectionIndexTitle: nil))
        """), 1, "a wrapped site is one site, and it is read — the argument is on the next line")
        XCTAssertEqual(Self.markerHits(in: "            header:"), 0,
                       "a marker with nothing after it anywhere is a failed read, not a call site")

        // Dropping the markers' trailing space widened what they match, so the
        // token boundary has to be pinned or `text:` starts being found inside
        // other identifiers and the floor inflates with sites nobody scans.
        XCTAssertEqual(Self.markerHits(in: "        performWork(context: ctx)"), 0,
                       "`text:` must not be found inside `context:`")
        XCTAssertEqual(Self.markerHits(in: "        CPListSection(items: i, header: h, sectionIndexTitle: nil)"), 1,
                       "`title:` must not be found inside `sectionIndexTitle:` — only `header:` counts here")
        XCTAssertEqual(Self.markerHits(in: "            let item = CPListItem(text: a, detailText: b)"), 2,
                       "`text:` inside `detailText:` is not a second hit on the same argument")
    }

    // MARK: - Helpers

    private func catalogStrings() throws -> [String: Any] {
        let parsed = try LocalizationCatalogFixture.load("YourPods/YourPods/Localizable.xcstrings")
        return LocalizationCatalogFixture.strings(in: parsed)
    }

    /// One localization's text, whether it is a flat `stringUnit` or a plural
    /// `variations` block. Plurals answer with their `other` category, which is
    /// the form the English table above pins and the form specifier parity is
    /// judged on.
    static func rendering(of localization: Any?) -> String? {
        guard let localization = localization as? [String: Any] else { return nil }
        if let unit = localization["stringUnit"] as? [String: Any] {
            return unit["value"] as? String
        }
        let plural = (localization["variations"] as? [String: Any])?["plural"] as? [String: Any]
        return ((plural?["other"] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
    }
}
