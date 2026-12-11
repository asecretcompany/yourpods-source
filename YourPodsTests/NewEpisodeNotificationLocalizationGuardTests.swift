import XCTest
@testable import YourPods

/// New-episode push notifications rendered English on every device, in every
/// language, because `UNMutableNotificationContent.title`/`.body` are plain
/// `String` — no catalog lookup happens on assignment (found in an audit).
///
/// The same three layers as `PlaybackAndAccountErrorCopyGuardTests` and
/// `CarPlayLocalizationGuardTests`, because each catches something the others
/// cannot:
///
///   1. **Catalog** — both keys exist, carry a translator comment, are
///      translated into all five shipping languages, and carry English's
///      format specifiers — including every plural category, since the count
///      key is pluralized and a language missing `one` reads "1 new
///      episodes".
///   2. **Source** — no bare string literal reaches a localization-blind
///      notification API in `NewEpisodeNotificationService`. This is a
///      **shape** scan (marker + bracket/string-aware argument read, ported
///      from `CarPlayLocalizationGuardTests`), not an exact-bytes pin: an
///      earlier version of this file pinned the two removed literals' exact
///      bytes, and review found two live holes in that — a hand-rolled
///      plural that concatenates instead of interpolating, and any
///      *different* fallback literal — both invisible to a substring check
///      because neither reproduces the removed bytes, only the same bug in
///      the same class. See `test_scannerCases` for both, planted and
///      reverted live before this file shipped.
///   3. **Accessor** — each accessor resolves to the catalog's English for
///      the key this file names.
///
/// Note on layers 1 and 3: they compare a *resolved* string against catalog
/// JSON, so a simulator with `NSDoubleLocalizedStrings` enabled would fail
/// them spuriously (the resolved side doubles, the JSON side does not).
final class NewEpisodeNotificationLocalizationGuardTests: XCTestCase {

    private static let languages = ["de", "es", "fr", "it", "nl"]
    private static let countKey = "notification.newEpisodes.count"
    private static let fallbackKey = "Podcast"

    // MARK: - Layer 1: the catalog

    func test_countKeyIsInTheCatalogWithExpectedEnglish() throws {
        let strings = try catalogStrings()
        let entry = try XCTUnwrap(strings[Self.countKey] as? [String: Any],
            "'\(Self.countKey)' is not in Localizable.xcstrings — the notification renders its English defaultValue in every language")

        let comment = (entry["comment"] as? String) ?? ""
        XCTAssertFalse(comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "'\(Self.countKey)' has no translator comment")

        let localizations = (entry["localizations"] as? [String: Any]) ?? [:]
        XCTAssertEqual(Self.pluralCase("one", in: localizations["en"]), "%lld new episode",
            "'\(Self.countKey)' English 'one' drifted from the literal it replaced")
        XCTAssertEqual(Self.pluralCase("other", in: localizations["en"]), "%lld new episodes",
            "'\(Self.countKey)' English 'other' drifted from the literal it replaced — NewEpisodeNotificationTests:297-298 pins this exact rendering")
    }

    /// Every shipping language needs both plural categories filled in with
    /// two genuinely different strings — `LocalizationPluralGuardTests`
    /// proves the key *has* rules at all, this proves they are not the same
    /// string twice (which would still read "1 new episodes").
    func test_countKeyIsTranslatedIntoEveryShippingLanguageWithARealSingular() throws {
        let strings = try catalogStrings()
        let localizations = ((strings[Self.countKey] as? [String: Any])?["localizations"] as? [String: Any]) ?? [:]
        var findings: [String] = []

        for language in Self.languages {
            let one = Self.pluralCase("one", in: localizations[language])
            let other = Self.pluralCase("other", in: localizations[language])
            guard let one, let other,
                  !one.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !other.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                findings.append("\(language): missing a plural category")
                continue
            }
            if one == other {
                findings.append("\(language): singular and plural are the same string, \(one.debugDescription)")
            }
        }

        XCTAssertTrue(findings.isEmpty, """
        The new-episode notification reads "1 new episodes" in these languages:

          \(findings.joined(separator: "\n  "))
        """)
    }

    /// A dropped or retyped specifier is a crash, in one language only.
    /// Deliberately calls `LocalizationCatalogGuardTests`' scanner rather than
    /// re-deriving the rule: a second copy of "what counts as parity" drifts
    /// from the first and keeps passing while the first rots.
    func test_countKeyTranslationsCarryEnglishsFormatSpecifiersInEveryCategory() throws {
        let strings = try catalogStrings()
        let localizations = ((strings[Self.countKey] as? [String: Any])?["localizations"] as? [String: Any]) ?? [:]
        var findings: [String] = []
        var comparisons = 0

        for category in ["one", "other"] {
            guard let english = Self.pluralCase(category, in: localizations["en"]) else { continue }
            for language in Self.languages {
                guard let translated = Self.pluralCase(category, in: localizations[language]) else { continue }
                comparisons += 1
                for failure in LocalizationCatalogGuardTests.parityFailures(english: english, translated: translated) {
                    findings.append("\(Self.countKey).\(category) [\(language)]: \(failure)")
                }
            }
        }

        XCTAssertEqual(comparisons, 2 * Self.languages.count,
            "only \(comparisons) comparisons — the walk is broken, not the catalog clean")
        XCTAssertTrue(findings.isEmpty, """
        Format specifiers do not match English. This crashes in that language
        and nowhere else:

          \(findings.joined(separator: "\n  "))
        """)
    }

    /// The reused `Podcast` key has no catalog `en` localization at all — its
    /// English is the key itself, the same shape `AccountCopyLocalizationGuardTests`
    /// exercises for `LocalizedStringResource` keys. So this checks presence,
    /// non-empty translations, and — the reason this task may reuse the key
    /// at all — that its comment was actually extended to name the
    /// notification as a fourth site, not merely left alone.
    func test_fallbackKeyIsInTheCatalogTranslatedAndCommentedForThisUse() throws {
        let strings = try catalogStrings()
        let entry = try XCTUnwrap(strings[Self.fallbackKey] as? [String: Any],
            "'\(Self.fallbackKey)' is not in Localizable.xcstrings")

        let comment = (entry["comment"] as? String) ?? ""
        XCTAssertTrue(comment.localizedCaseInsensitiveContains("notification"),
            "the reused '\(Self.fallbackKey)' key's comment must name the notification-title use, so a translator does not render it as the English loanword where their language has a native term for the medium")

        let localizations = (entry["localizations"] as? [String: Any]) ?? [:]
        for language in Self.languages {
            let value = ((localizations[language] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
            XCTAssertEqual(value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, false,
                "'\(Self.fallbackKey)' [\(language)] is missing or empty")
        }
    }

    // MARK: - Layer 2: the source
    //
    // A **shape** scanner, not an exact-bytes pin. Ported down from
    // `CarPlayLocalizationGuardTests`: markers, a bracket/string-aware
    // argument reader that follows a wrapped call onto the next line, and a
    // literal-emptiness test — ported in full because this file's own first
    // draft, an exact-substring check on the two removed literals, had two
    // live holes (see `test_scannerCases` HOLE A / HOLE B). Kept to the four
    // markers this file actually needs, not CarPlay's twenty-five-site table.

    /// `content.body`/`content.title`/`content.subtitle` are plain `String`
    /// properties, and `??` is how the podcast-title fallback is
    /// built two lines before it reaches `content.title` — a scan of the
    /// assignment alone would miss a literal hiding in the variable it
    /// assigns from.
    ///
    /// Broadened from `"content.body ="` / `"content.title ="` (and
    /// `content.subtitle` added, unused today but not exempt from future
    /// use) to the bare property token — the narrow, assignment-only markers
    /// were blind to `content.body += ...` (a hand-rolled accumulating
    /// plural is exactly the same unlocalized-English bug, just spelled with
    /// a different operator) and to any future `content.subtitle = ...`.
    /// Matching the bare token also matches plain *reads* like
    /// `logger.info("...: \(content.body)")` (the real line 179) — that's
    /// why `argument(after:)` below no longer starts reading right after the
    /// marker itself; `assignmentArgumentStart` requires finding a real `=`
    /// or `+=` first, so a read with no assignment operator correctly yields
    /// no argument (not a hit, not a violation) rather than false-flagging
    /// or silently swallowing a wrapped multi-line assignment (see that
    /// function's doc for why the naive "just drop the trailing ` =`"
    /// broadening would have reintroduced the exact wrapped-call-site hole
    /// this file's own layer 2 doc already claims to have closed).
    static let markers = ["content.body", "content.title", "content.subtitle", "??"]

    /// The one legitimate `??` fallback in this file that is not notification
    /// copy: the `Dictionary(grouping:)` key used when an episode's podcast
    /// has no URL. Never shown to the user — the same reason CarPlay exempts
    /// `sectionIndexTitle:` and an empty-string fallback.
    static let nonCopyFallbackLiterals: Set<String> = ["\"unknown\""]

    struct Violation { let line: Int; let text: String; let marker: String }

    /// Every token-starting occurrence of `marker` on `line`, in order.
    ///
    /// This used to return only the FIRST such occurrence, and
    /// `argument(after:)` bailed to `nil` the instant `assignmentArgumentStart`
    /// said that one occurrence wasn't an assignment — so a bare marker's
    /// first appearance on a line being a *read* (`content.body.isEmpty`)
    /// silently swallowed a real assignment sitting right next to it
    /// (`content.body = "..."`) on the same physical line. Returning every
    /// occurrence lets `argument(after:)` keep trying until one is actually
    /// an assignment, instead of trusting the first hit to be authoritative.
    static func markerRanges(of marker: String, in line: String) -> [Range<String.Index>] {
        var results: [Range<String.Index>] = []
        var searched = line.startIndex..<line.endIndex
        while let found = line.range(of: marker, range: searched) {
            if found.lowerBound == line.startIndex {
                results.append(found)
            } else {
                let preceding = line[line.index(before: found.lowerBound)]
                if !(preceding.isLetter || preceding.isNumber || preceding == "_") {
                    results.append(found)
                }
            }
            searched = found.upperBound..<line.endIndex
        }
        return results
    }

    /// `markers` now matches a bare property token (`content.body`,
    /// `content.title`, `content.subtitle`), which appears at both
    /// assignments (`content.body = ...`, `content.body += ...`) and plain
    /// reads (`\(content.body)` inside a log string) — `??` is different, it
    /// has no operator of its own, the text right after it always IS the
    /// argument. This finds the assignment operator (a real `=`, never `==`,
    /// or `+=`) that must follow a genuine assignment, skips whitespace and
    /// the operator itself, and returns the index the argument walk should
    /// start from — or nil when no assignment operator follows at all,
    /// meaning this occurrence is a read, not a call site with a literal to
    /// scan.
    ///
    /// This is not optional polish: naively broadening the marker by just
    /// dropping the trailing `" ="` (so the walk starts reading immediately
    /// after the bare identifier) breaks the wrapped-call-site case that is
    /// the entire reason this scanner exists — `content.body =\n    "text"`
    /// would have the walk see `" ="` as its own non-empty "argument" the
    /// instant it hits the line-ending `=`, returning immediately instead of
    /// continuing to the next line where the actual literal lives. Skipping
    /// past the operator here, before the walk starts, is what keeps that
    /// case (and `content.body += ...`, and `content.subtitle = ...`)
    /// working the same way single-line assignments already did.
    static func assignmentArgumentStart(for marker: String, upperBound: String.Index, in line: String) -> String.Index? {
        guard marker != "??" else { return upperBound }
        var index = upperBound
        while index < line.endIndex, line[index] == " " {
            index = line.index(after: index)
        }
        guard index < line.endIndex else { return nil }
        if line[index...].hasPrefix("+=") {
            return line.index(index, offsetBy: 2)
        }
        if line[index] == "=" {
            let next = line.index(after: index)
            if next < line.endIndex, line[next] == "=" { return nil } // `==`: a comparison, not an assignment
            return next
        }
        return nil // a bare read (e.g. `\(content.body)`), not an assignment — nothing to scan
    }

    /// The argument expression that follows `marker`, read with string and
    /// bracket awareness, following the marker onto later lines when it ends
    /// its own line — the exact shape review found missing from this guard's first
    /// draft. Ported verbatim from `CarPlayLocalizationGuardTests.argument(after:atLine:in:)`,
    /// then modified to start from `assignmentArgumentStart` rather
    /// than the raw marker end, so a bare property-token marker only reads
    /// an argument when one is actually being assigned.
    /// Tries every token-starting occurrence of `marker` on `lines[index]`
    /// (not just the first) — an earlier occurrence that isn't an assignment
    /// (a bare read, e.g. `content.body.isEmpty`) must not prevent a later
    /// occurrence on the SAME line from being recognized as the real
    /// assignment (`content.body = "..."`). Stops at the first occurrence
    /// `assignmentArgumentStart` accepts.
    static func argument(after marker: String, atLine index: Int, in lines: [String]) -> String? {
        for occurrence in markerRanges(of: marker, in: lines[index]) {
            guard let assignmentStart = assignmentArgumentStart(
                for: marker, upperBound: occurrence.upperBound, in: lines[index]
            ) else { continue }
            return readArgument(startingAt: assignmentStart, atLine: index, in: lines)
        }
        return nil
    }

    /// The bracket/string-aware argument walk itself, factored out of
    /// `argument(after:)` so it can be invoked once per candidate occurrence
    /// rather than only once per line.
    private static func readArgument(startingAt assignmentStart: String.Index, atLine index: Int, in lines: [String]) -> String {
        var argument = ""
        var depth = 0
        var inString = false
        var escaped = false
        var line = index

        while line < lines.count, line < index + 8 {
            let text = line == index ? String(lines[index][assignmentStart...]) : lines[line]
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

    /// True when `expression` contains at least one non-empty string literal.
    /// Ported verbatim from `CarPlayLocalizationGuardTests.containsNonEmptyLiteral`.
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

    /// A finding is a marker's argument that contains a non-empty bare string
    /// literal, does not go through `String(localized:`, and is not the one
    /// documented non-copy fallback.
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
                if Self.nonCopyFallbackLiterals.contains(argument) { continue }
                out.append(Violation(line: index + 1, text: trimmed, marker: marker))
            }
        }
        return out
    }

    /// Every place a marker appears and yields an argument the scanner can
    /// read, violation or not — what the floor below is measured against, so
    /// a renamed API or reformatted call site fails loudly instead of
    /// silently disarming the guard.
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

    /// Re-measured against the real file after the markers were broadened:
    /// still 5 — 2 `content.body` assignment sites (the single-episode
    /// branch and the count branch), 1 `content.title` assignment site, 0
    /// `content.subtitle` sites (this file doesn't set one, marker kept for
    /// when it does), and 2 `??` sites (the podcast-title fallback and the
    /// non-copy grouping key). The count didn't move: the file's one read-only
    /// `content.body` occurrence — `logger.info("... \(content.body)")` at
    /// :179 — matches the broader marker but yields no argument (no `=`
    /// follows it), so `markerHits` correctly does not count it; see
    /// `assignmentArgumentStart`. No slack built in — this file is two
    /// accessors, not twenty-five, so a change to its shape is worth noticing
    /// exactly.
    static let markerFloor = 5

    func test_noBareLiteralReachesANotificationAPI() throws {
        let path = "YourPods/YourPods/Services/NewEpisodeNotificationService.swift"
        let url = LocalizationCatalogFixture.repositoryRoot.appendingPathComponent(path)
        let contents = try XCTUnwrap(try? String(contentsOf: url, encoding: .utf8),
            "\(path) cannot be read — it moved or was renamed, and a scan that cannot open a file reports it clean")

        let hits = Self.markerHits(in: contents)
        XCTAssertGreaterThanOrEqual(hits, Self.markerFloor, """
        \(path): the scanner matched only \(hits) marker sites, below its floor of \(Self.markerFloor). \
        The call sites were reformatted or the API renamed, and a scan that matches nothing passes \
        every assertion below it.
        """)

        let findings = Self.violations(in: contents).map { "\(path):\($0.line) [\($0.marker)]  \($0.text)" }
        XCTAssertTrue(findings.isEmpty, """
        Bare English literal reaching a localization-blind notification API:

          \(findings.joined(separator: "\n  "))

        content.body, content.title and a ?? fallback all take a plain Swift
        String — nothing extracts a literal assigned to any of them, and a
        localized user gets an English notification. Route it through
        NewEpisodeNotificationCopy.
        """)
    }

    // MARK: - Layer 2 self-check: the scanner can actually fire
    //
    // A scanner that matches nothing passes every test in its own file. Every
    // case says why it belongs and must pass for that reason — the shape of
    // `CarPlayLocalizationGuardTests.test_scannerCases`.

    func test_scannerCases() {
        let cases: [(source: String, flagged: Bool, why: String)] = [
            // --- verbatim reverts of the original bug
            (#"                content.body = "\(podcastEpisodes.count) new episodes""#, true,
             "the original hand-rolled interpolated plural, reverted byte-for-byte"),
            (#"            let podcastTitle = podcastEpisodes.first?.podcast?.title ?? "Podcast""#, true,
             "the original raw English fallback, reverted byte-for-byte"),

            // --- HOLE A: same bug, different bytes — review's first finding
            // against this file's earlier exact-substring layer 2.
            (#"                content.body = "\(podcastEpisodes.count) new episode" + (podcastEpisodes.count == 1 ? "" : "s")"#, true,
             "HOLE A: a hand-rolled plural that concatenates instead of interpolating the 's' — an exact match on \"new episodes\\\"\" never fires, because the 's' is its own literal after a '+', but the English is still hard-coded and unlocalized"),

            // --- HOLE B: a different fallback literal — review's second finding.
            (#"            let podcastTitle = podcastEpisodes.first?.podcast?.title ?? "Unknown Podcast""#, true,
             "HOLE B: any other fallback word ships English exactly as unlocalized as \"Podcast\" did"),
            (#"            let podcastTitle = podcastEpisodes.first?.podcast?.title ?? "Untitled""#, true,
             "HOLE B, a second variant, to prove the scanner is not keyed to one particular word"),

            // --- the fix
            (#"                content.body = NewEpisodeNotificationCopy.count(podcastEpisodes.count)"#, false,
             "the fix: an accessor call, no literal"),
            (#"            let podcastTitle = podcastEpisodes.first?.podcast?.title ?? NewEpisodeNotificationCopy.podcastFallback"#, false,
             "the fix: an accessor call, no literal"),

            // --- shapes that must stay clean
            (#"                content.body = episode.title"#, false,
             "the single-episode branch — real episode data, not copy, and out of scope for this task"),
            (#"            content.title = podcastTitle"#, false,
             "assigns a variable, not a literal — whatever podcastTitle holds was already scanned where it was computed"),
            (#"            episode.podcast?.url ?? "unknown""#, false,
             "not notification copy at all — the Dictionary(grouping:) key when an episode has no podcast URL, never shown to the user, documented in nonCopyFallbackLiterals"),
            (#"        // - Background: notify for ALL new episodes (unchanged behavior)."#, false,
             "a comment quoting the words is prose about the copy, not an assignment of it"),

            // --- wrapped call sites: the shape review found a hole in.
            ("""
            content.body =
                "\\(podcastEpisodes.count) new episodes"
            """, true,
             "marker alone at end of line, the literal on the next — must not go invisible to wrapping"),
            ("""
            let podcastTitle = podcastEpisodes.first?.podcast?.title
                ?? "Podcast"
            """, true,
             "the fallback operator itself wrapped onto its own line, with the literal beside it"),
            ("""
            let podcastTitle = podcastEpisodes.first?.podcast?.title
                ?? NewEpisodeNotificationCopy.podcastFallback
            """, false,
             "the same wrapped shape, fixed — following onto the next line must not start flagging accessors"),

            // --- markers broadened from "content.body =" / "content.title ="
            // to bare "content.body" / "content.title" / "content.subtitle", so a
            // read (not just an assignment) is visible to the scanner too. Each
            // shape below is a plant for one thing the narrow assignment-only
            // markers were blind to.
            (#"                content.body += "\(podcastEpisodes.count) more new episodes""#, true,
             "SHAPE: += accumulation — the narrow \"content.body =\" marker never matched this at all, " +
             "so a hand-rolled accumulating plural shipped English exactly as unlocalized as the original bug"),
            (#"                content.body += NewEpisodeNotificationCopy.count(podcastEpisodes.count)"#, false,
             "the += shape, fixed — an accessor call appended, no literal"),
            (#"            content.subtitle = "New episode available""#, true,
             "SHAPE: content.subtitle — a property this file doesn't use today, but a future notification " +
             "adding a subtitle must not go unscanned because \"content.subtitle\" was never in the marker list"),
            (#"            content.subtitle = NewEpisodeNotificationCopy.subtitle"#, false,
             "the subtitle shape, fixed — an accessor call, no literal"),

            // --- a bare read must not false-positive now that the marker
            // dropped its trailing " =". This is the real line 179 shape
            // (`logger.info("... \(content.body)")`) — content.body appearing with
            // no assignment operator following it at all.
            (#"                logger.info("Notification: posted for '\(podcastTitle)': \(content.body)")"#, false,
             "a bare interpolation READ of content.body (the real logger.info line at :179) is not an " +
             "assignment — broadening the marker off \"content.body =\" must not turn every read into a hit"),

            // --- follow-up: an earlier non-assignment occurrence of the same
            // marker on one physical line must not swallow a later real
            // assignment. `markerRange`/`argument(after:)` used to consider only
            // the FIRST token-starting occurrence of a marker per line — a read
            // like `.isEmpty` ahead of the real `= "..."` made
            // `assignmentArgumentStart` see `.` and bail to nil for the whole
            // line, so the scanner never even looked at the assignment sitting
            // right next to it.
            (#"            if content.body.isEmpty { content.body = "No new episodes" }"#, true,
             "content.body is read first (.isEmpty) and assigned second on the same line — the earlier " +
             "read must not mask the later assignment's bare literal"),
            (#"            if content.body.isEmpty { content.body = NewEpisodeNotificationCopy.count(0) }"#, false,
             "the read-then-assign shape, fixed — an accessor call assigned after the earlier read, no literal"),
        ]

        for (source, flagged, why) in cases {
            let hit = !Self.violations(in: source).isEmpty
            XCTAssertEqual(hit, flagged, "scanner disagreed on:\n  \(source)\n  because \(why)")
        }
    }

    /// A floor that can never fail is not a floor.
    func test_markerHits_countsRealCallSitesAndNotComments() {
        XCTAssertEqual(Self.markerHits(in: #"        content.body = NewEpisodeNotificationCopy.count(x)"#), 1)
        XCTAssertEqual(Self.markerHits(in: #"        // content.body = "N new episodes""#), 0,
                       "a commented-out assignment is not a call site")
        XCTAssertEqual(Self.markerHits(in: #"        content.title = podcastTitle"#), 1)
        XCTAssertEqual(Self.markerHits(in: #"        let x = a?.b ?? "fallback""#), 1)
        XCTAssertEqual(Self.markerHits(in: "        content.body ="), 0,
                       "a marker with nothing after it anywhere is a failed read, not a call site")
        XCTAssertEqual(Self.markerHits(in: """
        content.body =
            "text"
        """), 1, "a wrapped site is one site, and it is read — the argument is on the next line")
    }

    // MARK: - Layer 3: the accessors

    /// Ties the count accessor to the key this file names, at both the
    /// category it always renders today (`other`) and the one it does not
    /// yet (`one`).
    ///
    /// Deliberately compares against a **literal pinned here**, not a value
    /// re-read from the catalog: comparing the resolved accessor against a
    /// live re-read of the same catalog entry cannot tell "the catalog
    /// changed and the accessor correctly followed it" apart from "the
    /// catalog drifted out from under the accessor" — both move together and
    /// the assertion passes either way. Verified live: corrupting the
    /// catalog's `other` English to "%lld brand new episodes" while leaving
    /// this accessor untouched left a catalog-re-reading version of this
    /// assertion green. A hardcoded expectation catches that, and is also
    /// the only thing here that can catch a misspelled key whose defaultValue
    /// still happens to read correct English.
    func test_countAccessorResolvesToTheCatalogEnglishInBothCategories() {
        XCTAssertEqual(NewEpisodeNotificationCopy.count(1), "1 new episode",
            "count(1) does not resolve to '\(Self.countKey)'s 'one' English — either the key is misspelled at the call site, or the catalog's English drifted")
        XCTAssertEqual(NewEpisodeNotificationCopy.count(3), "3 new episodes",
            "count(3) does not resolve to '\(Self.countKey)'s 'other' English — NewEpisodeNotificationTests:297-298 asserts this exact rendering in production code")
    }

    /// The reused `Podcast` key has no catalog `en` block — the key IS its
    /// own English, the same way `AppIntents`-extracted keys work. So the
    /// tie here is that the accessor's key literal and its defaultValue
    /// agree with each other and with the constant this file names.
    func test_podcastFallbackAccessorResolvesToTheReusedKey() {
        XCTAssertEqual(NewEpisodeNotificationCopy.podcastFallback, Self.fallbackKey,
            "podcastFallback does not resolve to '\(Self.fallbackKey)' — either the key is misspelled at the call site, or the reused key's own English moved")
    }

    /// A key with no `en` localization at all never resolves through the
    /// catalog for the English locale this suite runs under — there is no
    /// English-language resource for it to be found in, only the five
    /// translations — so `String(localized:defaultValue:)` uses
    /// `defaultValue` regardless of whether the key argument is right,
    /// wrong-but-real, or wrong-and-nonexistent. Verified live: pointing the
    /// call site at `"Podcasst"` (nonexistent) and separately at `"Podcasts"`
    /// (a real, differently-translated key) both left
    /// `test_podcastFallbackAccessorResolvesToTheReusedKey` green, because in
    /// every case the resolved value was `defaultValue`, "Podcast" — not the
    /// catalog's stored value for whatever key was actually named. Runtime
    /// resolution cannot distinguish these for this key, so this reads the
    /// key literal out of the source instead.
    ///
    /// Scoped to `podcastFallback`'s own declaration, not the whole file
    /// (review MINOR 1): a decoy `String(localized: "Podcast",` occurrence
    /// elsewhere in this small file would otherwise satisfy a whole-file
    /// search without the accessor itself being right.
    func test_podcastFallbackAccessorNamesTheReusedKeyInSource() throws {
        let url = LocalizationCatalogFixture.repositoryRoot
            .appendingPathComponent("YourPods/YourPods/Utils/NewEpisodeNotificationCopy.swift")
        let source = try String(contentsOf: url, encoding: .utf8)

        let declarationMarker = "static var podcastFallback: String {"
        guard let declarationStart = source.range(of: declarationMarker) else {
            return XCTFail("'\(declarationMarker)' not found in NewEpisodeNotificationCopy.swift — podcastFallback was renamed or restructured")
        }
        guard let declarationEnd = source.range(of: "\n    }", range: declarationStart.upperBound..<source.endIndex) else {
            return XCTFail("could not find the end of podcastFallback's declaration")
        }
        let body = source[declarationStart.upperBound..<declarationEnd.lowerBound]

        XCTAssertTrue(body.contains("String(localized: \"\(Self.fallbackKey)\","), """
        NewEpisodeNotificationCopy.podcastFallback's own declaration must look up the reused key \
        by exactly '\(Self.fallbackKey)'. A typo here — even into another real key — is invisible \
        to every other test in this file: this key has no 'en' catalog entry, so an English-locale \
        test always resolves it via defaultValue, never via the catalog.
        """)
    }

    // MARK: - Helpers

    private func catalogStrings() throws -> [String: Any] {
        let parsed = try LocalizationCatalogFixture.load("YourPods/YourPods/Localizable.xcstrings")
        return LocalizationCatalogFixture.strings(in: parsed)
    }

    private static func pluralCase(_ category: String, in localization: Any?) -> String? {
        guard let localization = localization as? [String: Any] else { return nil }
        let plural = (localization["variations"] as? [String: Any])?["plural"] as? [String: Any]
        return ((plural?[category] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
    }
}
