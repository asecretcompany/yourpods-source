import CryptoKit
import XCTest
@testable import YourPods

final class ChapterServiceTests: XCTestCase {
    
    func test_fetchAllChapters_returnsDescriptionChapters_whenUrlIsNil() async {
        let service = ChapterService.shared
        
        let chapters = await service.fetchAllChapters(
            chaptersUrl: nil,
            description: "(00:00) Chapter 1\n(05:00) Chapter 2"
        )
        
        XCTAssertEqual(chapters.count, 2, "Should fallback to description parsing and find 2 chapters")
    }
    
    func test_fetchAllChapters_returnsEmpty_whenBothNil() async {
        let service = ChapterService.shared

        let chapters = await service.fetchAllChapters(chaptersUrl: nil, description: nil)

        XCTAssertTrue(chapters.isEmpty, "Should return empty when both URL and description are nil")
    }

    // MARK: - Inline Podlove chaptersJSON
    //
    // Coverage gap this closes: every existing `fetchAllChapters` test above
    // omits `chaptersJSON` entirely, so the inline Podlove source — the only
    // source that carries `img` attributes for feeds using `psc:chapter`
    // instead of `podcast:chapters` — had zero coverage at this entry point.
    // CarPlayService and EpisodeDetailSheet route through this exact
    // method specifically to stop skipping this source, so it needs to be
    // pinned here independent of either call site.

    /// Two-chapter inline Podlove JSON, matching the wire shape
    /// `mapParsedEpisodeMetadata` persists (see `ChapterService
    /// .parseInlineChaptersJSON`'s doc comment): `[{"startTime", "title",
    /// "img", "url"}, ...]`.
    private static let inlineJSONFixture = #"""
        [
            {"startTime": 0.0, "title": "From JSON Intro", "img": "https://example.com/1.jpg", "url": null},
            {"startTime": 30.0, "title": "From JSON Segment", "img": null, "url": null}
        ]
        """#

    func test_fetchAllChapters_usesInlineJSON_whenChaptersUrlIsNil() async {
        let chapters = await ChapterService.shared.fetchAllChapters(
            chaptersUrl: nil,
            chaptersJSON: Self.inlineJSONFixture,
            description: nil
        )

        XCTAssertEqual(chapters.count, 2, "Should parse the inline Podlove JSON source")
        XCTAssertEqual(chapters[0].title, "From JSON Intro")
        XCTAssertEqual(chapters[0].img, "https://example.com/1.jpg",
                        "img must survive — it's the only source carrying Podlove chapter art")
    }

    func test_fetchAllChapters_usesInlineJSON_whenChaptersUrlIsEmptyString() async {
        let chapters = await ChapterService.shared.fetchAllChapters(
            chaptersUrl: "",
            chaptersJSON: Self.inlineJSONFixture,
            description: nil
        )

        XCTAssertEqual(chapters.count, 2, "An empty (not nil) chaptersUrl must still fall through to inline JSON")
    }

    func test_fetchAllChapters_prefersInlineJSON_overDescription_whenBothPresent() async {
        let chapters = await ChapterService.shared.fetchAllChapters(
            chaptersUrl: nil,
            chaptersJSON: Self.inlineJSONFixture,
            description: "(00:00) From Description A\n(10:00) From Description B"
        )

        XCTAssertEqual(chapters.count, 2)
        XCTAssertEqual(chapters[0].title, "From JSON Intro",
                        "Inline JSON must win over description parsing when both are present")
        XCTAssertEqual(chapters[1].title, "From JSON Segment")
    }

    func test_fetchAllChapters_fallsBackToDescription_whenInlineJSONParsesToZeroChapters() async {
        let chapters = await ChapterService.shared.fetchAllChapters(
            chaptersUrl: nil,
            chaptersJSON: "[]",
            description: "(00:00) Chapter 1\n(05:00) Chapter 2"
        )

        XCTAssertEqual(chapters.count, 2, "An inline JSON source present but empty must still fall through to description")
        XCTAssertEqual(chapters[0].title, "Chapter 1")
    }

    // MARK: - Regression guard: CarPlayService / EpisodeDetailSheet
    // must not reintroduce the hand-rolled partial chain
    //
    // Both files used to call `ChapterService.shared.fetchChapters(url:)`
    // directly, then fall straight to description parsing — silently
    // skipping the inline `chaptersJSON` source above. That made
    // Podlove-only feeds (psc:chapter, no podcast:chapters) show no chapters
    // at all in CarPlay or the episode detail sheet. Both were fixed to
    // route through `fetchAllChapters(...)` (EpisodeDetailSheet) or
    // `ChapterCoordinator.visibleChapters` (CarPlayService), both of which
    // include the inline source. This is a source-scan guard test, following
    // the pattern established by `AVAssetSyncAccessGuardTests`
    // (`isViolation`/`violations(in:)` extracted into a static function the
    // test calls, rather than reimplementing the scan inline in the test).

    /// True iff `source` calls the partial `ChapterService.shared
    /// .fetchChapters(url:)` entry point directly — the exact hand-rolled
    /// chain that replaced it. Deliberately narrow: it matches only the
    /// `.shared.`-qualified external call. `ChapterService.swift`'s own
    /// `fetchAllChapters(...)` reaches `fetchChapters(url:)` as an UNqualified
    /// instance call, which this pattern does not match, so that file is
    /// scanned like any other with no risk of a false positive — no by-name
    /// exclusion needed.
    ///
    /// Drops any line whose TRIMMED PREFIX starts with `//` before matching
    /// — same rationale as `AVAssetSyncAccessGuardTests.isViolation`: a
    /// banned call named only in EXPLANATORY PROSE (e.g. this very file's
    /// own doc comments on `CarPlayService.swift`'s fix, which name the old
    /// bad call to explain what changed) must never be mistaken for the real
    /// thing. Caught in practice, not just in theory: an earlier version of
    /// this function had no comment-stripping and flagged CarPlayService.swift's
    /// own explanatory `// ... ChapterService.shared.fetchChapters(url:) ...`
    /// doc comment as a violation.
    ///
    /// Deliberately a line-PREFIX check, not the mid-line
    /// `components(separatedBy: "//").first` this function used before:
    /// splitting on the
    /// first `//` ANYWHERE in a line truncates at one inside a string
    /// literal too — a line like `let u = "https://e.g"; await
    /// ChapterService.shared.fetchChapters(url: u)` would have its real
    /// violation silently discarded along with everything after the `//` in
    /// `https://`, a false negative in a guard whose entire job is to not
    /// miss things. The prefix check never truncates mid-line, so that shape
    /// is now caught (see the scanner self-check below). Known, accepted
    /// gap in the other direction, same class `AVAssetSyncAccessGuardTests`
    /// already accepts for its own line scanner: a trailing `//` comment on
    /// an otherwise-real code line, and any `/* … */` block comment, are not
    /// specially handled — not worth a general-purpose parser for a guard
    /// that scans two source directories.
    static func reintroducesPartialChapterChain(_ source: String) -> Bool {
        let codeOnly = source
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        return codeOnly.contains("ChapterService.shared.fetchChapters(url:")
    }

    func test_reintroducesPartialChapterChain_flagsKnownBadCall() {
        XCTAssertTrue(Self.reintroducesPartialChapterChain(
            "chapters = await ChapterService.shared.fetchChapters(url: chaptersUrl)"),
            "must flag the exact hand-rolled call that was removed")
    }

    func test_reintroducesPartialChapterChain_doesNotFlagFullChain() {
        XCTAssertFalse(Self.reintroducesPartialChapterChain(
            "chapters = await ChapterService.shared.fetchAllChapters(chaptersUrl: url, chaptersJSON: json, description: desc)"),
            "must not flag the full-chain call that replaced it")
    }

    func test_reintroducesPartialChapterChain_doesNotFlagExplanatoryComment() {
        XCTAssertFalse(Self.reintroducesPartialChapterChain(
            "    // the old chain called ChapterService.shared.fetchChapters(url:) then description parsing"),
            "a banned call named only in a prose comment explaining the fix must not be flagged")
    }

    func test_reintroducesPartialChapterChain_flagsBannedCallAfterURLLiteralOnSameLine() {
        // The exact false-negative shape that slipped through before: a
        // "https://…" literal appears BEFORE the real violation on the same
        // line. The old `components(separatedBy: "//").first` implementation
        // found the "//" inside "https://" first and discarded everything
        // after it — including the genuine banned call — so this line
        // passed undetected. Verified red against that implementation and
        // green against this one.
        XCTAssertTrue(Self.reintroducesPartialChapterChain(
            #"let u = "https://example.com"; let c = await ChapterService.shared.fetchChapters(url: u)"#),
            "a // inside a string literal earlier on the line must not truncate away a real violation later on the line")
    }

    /// Roots to scan, each paired with a sanity floor for its real `.swift`
    /// file count — set well below the real count and well above "a few,"
    /// so a scanner silently misrooted to one leaf folder (or the wrong root
    /// entirely) can't pass by finding a handful of files instead of zero.
    /// Real counts at the time this test was written: 47 under
    /// YourPods/YourPods/Views, 65 under YourPods/YourPods/Services
    /// (ChapterService.swift is scanned like every other file — the
    /// `.shared.`-qualified pattern never matches its unqualified internal
    /// call, so it needs no exclusion). Widened from the
    /// original two-hard-coded-file list because a
    /// reintroduction in any OTHER view or service —
    /// HomeView.swift, SiriIntentHandler.swift, a new file added later —
    /// was invisible to that list.
    private func chapterChainScanRoots() -> [(root: URL, floor: Int)] {
        var repoRoot = URL(fileURLWithPath: #filePath)  // …/YourPodsTests/ChapterServiceTests.swift
        repoRoot.deleteLastPathComponent()               // …/YourPodsTests
        repoRoot.deleteLastPathComponent()               // repo root
        return [
            (repoRoot.appendingPathComponent("YourPods/YourPods/Views"), 20),
            (repoRoot.appendingPathComponent("YourPods/YourPods/Services"), 30),
        ]
    }

    func test_noViewOrServiceReintroducesPartialChapterChain() throws {
        var violations: [String] = []

        for (root, floor) in chapterChainScanRoots() {
            let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL }
                .filter { $0.pathExtension == "swift" } ?? []

            XCTAssertFalse(files.isEmpty, "source scan found no files under \(root.path) — chapterChainScanRoots() is wrong")
            XCTAssertGreaterThan(files.count, floor,
                "found only \(files.count) .swift files under \(root.path) — implausibly low, chapterChainScanRoots() is likely misrooted")

            for file in files {
                // Non-optional `try`, not `try?`: a file enumerated from disk
                // that then fails to read as UTF-8 should error this test,
                // not be silently skipped.
                let contents = try String(contentsOf: file, encoding: .utf8)
                if Self.reintroducesPartialChapterChain(contents) {
                    violations.append(file.path)
                }
            }
        }

        XCTAssertTrue(violations.isEmpty, """
            Reintroduced the hand-rolled ChapterService.shared.fetchChapters(url:) \
            chain, which skips inline Podlove chaptersJSON. Route through \
            fetchAllChapters(...) or ChapterCoordinator.visibleChapters instead.

            \(violations.joined(separator: "\n"))
            """)
    }

    // MARK: - Regression guard: CarPlayService's connection
    // to ChapterCoordinator must stay wired in the composition root
    //
    // `CarPlayService.chapterCoordinator` is a `weak var ChapterCoordinator?`
    // (CarPlayService.swift) — CarPlayService is a singleton and can't take
    // constructor args, so property injection is the only option, same
    // pattern as its other weak-var dependencies. `YourPodsApp.swift`'s
    // `CarPlayService.shared.chapterCoordinator = chapterCoord` assignment is
    // the ONLY thing that connects the two. Because the property is
    // optional, nothing enforces the wiring at compile time: delete the
    // assignment or rename either side and `chapterCoordinator` stays nil.
    // (Reordering the assignment above `let chapterCoord = ...` is NOT in
    // this set — that one the compiler catches, "use of local variable
    // before its declaration"; the scan is only needed for the failures the
    // compiler can't see.) `seekToPreviousChapter`/`seekToNextChapter`
    // (CarPlayService.swift) then
    // hit their `guard let chapters = chapterCoordinator?.visibleChapters`
    // and return with only a `logger.debug` — CarPlay chapter navigation
    // dies silently, in the car, where nobody reads logs.
    //
    // This is a source-scan guard, not a runtime one: a `@MainActor` test
    // asserting `CarPlayService.shared.chapterCoordinator != nil` after
    // composition was considered, but there is no way to actually exercise
    // `YourPodsApp`'s composition root from a unit test without instantiating
    // the App scene, so such a test could only ever assert that the property
    // is settable (trivially true, already enforced by the type checker) —
    // it would not prove YourPodsApp.swift itself still performs the
    // assignment, and it would mutate `CarPlayService.shared` — a leaked
    // singleton write another test could observe. The source scan proves the
    // one thing that actually matters: the composition-root line still
    // exists in YourPodsApp.swift.

    /// True iff `source` contains the composition-root assignment that wires
    /// `CarPlayService.shared.chapterCoordinator`. See the MARK above for why
    /// this exists and why a runtime test was rejected.
    ///
    /// Drops any line whose trimmed prefix starts with `//` before matching,
    /// same as `reintroducesPartialChapterChain` above — found necessary
    /// empirically, not just for symmetry: a first version did a bare
    /// `.contains(...)` with no comment-stripping, and the red-proof for
    /// this guard commented the real
    /// assignment out rather than deleting it — the commented-out line
    /// still contained the exact substring, so the naive check stayed
    /// green on a config that wires nothing at runtime. Without stripping,
    /// a future edit that comments the assignment out (e.g. "temporarily
    /// disabling CarPlay chapters") would pass this guard while genuinely
    /// breaking CarPlay chapter navigation.
    static func wiresCarPlayChapterCoordinator(_ source: String) -> Bool {
        let codeOnly = source
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        return codeOnly.contains("CarPlayService.shared.chapterCoordinator =")
    }

    func test_wiresCarPlayChapterCoordinator_flagsPresentAssignment() {
        XCTAssertTrue(Self.wiresCarPlayChapterCoordinator(
            "CarPlayService.shared.chapterCoordinator = chapterCoord"),
            "must flag the real composition-root assignment")
    }

    func test_wiresCarPlayChapterCoordinator_doesNotFlagOtherCarPlayWiring() {
        XCTAssertFalse(Self.wiresCarPlayChapterCoordinator(
            "CarPlayService.shared.podcastManager = podcast"),
            "must not flag unrelated CarPlayService property wiring")
    }

    func test_wiresCarPlayChapterCoordinator_doesNotFlagCommentedOutAssignment() {
        XCTAssertFalse(Self.wiresCarPlayChapterCoordinator(
            "        // CarPlayService.shared.chapterCoordinator = chapterCoord"),
            "a commented-out assignment wires nothing at runtime and must not be treated as present")
    }

    func test_carPlayServiceChapterCoordinatorWiring_isPresentInAppComposition() throws {
        var repoRoot = URL(fileURLWithPath: #filePath)  // …/YourPodsTests/ChapterServiceTests.swift
        repoRoot.deleteLastPathComponent()               // …/YourPodsTests
        repoRoot.deleteLastPathComponent()               // repo root

        let file = repoRoot.appendingPathComponent("YourPods/YourPods/YourPodsApp.swift")
        // Non-optional `try`, not `try?`: if this file is ever moved or
        // renamed, the test must error rather than silently pass with an
        // empty/missing contents string.
        let contents = try String(contentsOf: file, encoding: .utf8)

        XCTAssertTrue(Self.wiresCarPlayChapterCoordinator(contents), """
            YourPodsApp.swift no longer wires \
            CarPlayService.shared.chapterCoordinator. That property is a weak \
            var — without this composition-root assignment it stays nil and \
            seekToPreviousChapter/seekToNextChapter (CarPlayService.swift) \
            silently no-op (guard + logger.debug only). CarPlay chapter \
            navigation would die silently, in the car.
            """)
    }

    // MARK: - Parenthesized Timestamps (existing format)
    
    func test_parseChaptersFromDescription_supportsParenTimestamps() {
        let text = "(00:00) Introduction\n(05:48) Main Topic\n(12:00) Wrap Up"
        
        let chapters = ChapterService.parseChaptersFromDescription(text)
        
        XCTAssertEqual(chapters.count, 3)
        XCTAssertEqual(chapters[0].title, "Introduction")
        XCTAssertEqual(chapters[0].startTime, 0)
        XCTAssertEqual(chapters[1].title, "Main Topic")
        XCTAssertEqual(chapters[1].startTime, 348)  // 5*60 + 48
        XCTAssertEqual(chapters[2].title, "Wrap Up")
        XCTAssertEqual(chapters[2].startTime, 720)
    }
    
    func test_parseChaptersFromDescription_supportsBareTimestamps() {
        let text = "00:00 Introduction\n05:30 Main Topic\n12:00 Wrap Up"
        
        let chapters = ChapterService.parseChaptersFromDescription(text)
        
        XCTAssertEqual(chapters.count, 3)
        XCTAssertEqual(chapters[0].title, "Introduction")
        XCTAssertEqual(chapters[1].title, "Main Topic")
        XCTAssertEqual(chapters[1].startTime, 330)
    }
    
    func test_parseChaptersFromDescription_supportsDashSeparator() {
        let text = "00:00 - Introduction\n05:30 - Main Topic\n12:00 - Wrap Up"
        
        let chapters = ChapterService.parseChaptersFromDescription(text)
        
        XCTAssertEqual(chapters.count, 3)
        XCTAssertEqual(chapters[0].title, "Introduction")
        XCTAssertEqual(chapters[1].title, "Main Topic")
    }
    
    func test_parseChaptersFromDescription_supportsHHMMSS() {
        let text = "(0:00:00) Start\n(1:02:30) Part Two\n(2:15:00) Finale"
        
        let chapters = ChapterService.parseChaptersFromDescription(text)
        
        XCTAssertEqual(chapters.count, 3)
        XCTAssertEqual(chapters[1].startTime, 3750)  // 1*3600 + 2*60 + 30
        XCTAssertEqual(chapters[2].startTime, 8100)  // 2*3600 + 15*60
    }
    
    // MARK: - Square Bracket Timestamps (Tim Ferriss format)
    
    func test_parseChaptersFromDescription_supportsBracketTimestamps() {
        // GIVEN: Episode description with [MM:SS] bracket format (Tim Ferriss Show)
        let text = "[00:00] Introduction\n[05:30] Main Topic\n[12:00] Wrap Up"
        
        // WHEN: Parsing chapters
        let chapters = ChapterService.parseChaptersFromDescription(text)
        
        // THEN: All 3 chapters are found with clean titles (no bracket leakage)
        XCTAssertEqual(chapters.count, 3, "Should parse [MM:SS] bracket timestamps")
        XCTAssertEqual(chapters[0].title, "Introduction",
                       "Title must not contain ] bracket prefix")
        XCTAssertEqual(chapters[0].startTime, 0)
        XCTAssertEqual(chapters[1].title, "Main Topic")
        XCTAssertEqual(chapters[1].startTime, 330)  // 5:30
        XCTAssertEqual(chapters[2].title, "Wrap Up")
        XCTAssertEqual(chapters[2].startTime, 720)  // 12:00
        // Explicit check: no bracket contamination
        XCTAssertFalse(chapters[0].title.hasPrefix("]"),
                       "Closing bracket must not leak into chapter title")
    }
    
    func test_parseChaptersFromDescription_supportsMixedBracketAndParenTimestamps() {
        // GIVEN: Mix of bracket and paren formats
        let text = "[00:00] Intro\n(05:00) Middle\n[10:00] End"
        
        // WHEN: Parsing
        let chapters = ChapterService.parseChaptersFromDescription(text)
        
        // THEN: All found
        XCTAssertEqual(chapters.count, 3, "Should handle mixed bracket and paren formats")
    }
    
    func test_parseChaptersFromDescription_supportsHHMMSSBrackets() {
        // GIVEN: Bracketed HH:MM:SS format
        let text = "[0:00:00] Start\n[1:02:30] Part Two\n[2:15:00] Finale"
        
        // WHEN: Parsing
        let chapters = ChapterService.parseChaptersFromDescription(text)
        
        // THEN: Correct times
        XCTAssertEqual(chapters.count, 3)
        XCTAssertEqual(chapters[1].startTime, 3750)  // 1*3600 + 2*60 + 30
    }
    
    // MARK: - Bullet / List Prefix Timestamps
    
    func test_parseChaptersFromDescription_supportsBulletPrefix() {
        // GIVEN: Bullet-prefixed timestamps (common in show notes)
        let text = "• 00:00 Introduction\n• 05:30 Main Topic\n• 12:00 Wrap Up"
        
        let chapters = ChapterService.parseChaptersFromDescription(text)
        
        XCTAssertEqual(chapters.count, 3, "Should parse bullet-prefixed timestamps")
        XCTAssertEqual(chapters[0].title, "Introduction")
        XCTAssertEqual(chapters[1].title, "Main Topic")
    }
    
    func test_parseChaptersFromDescription_supportsDashPrefixedTimestamps() {
        // GIVEN: Dash used as a list marker before the timestamp
        let text = "- 00:00 Introduction\n- 05:30 Main Topic\n- 12:00 Wrap Up"
        
        let chapters = ChapterService.parseChaptersFromDescription(text)
        
        XCTAssertEqual(chapters.count, 3, "Should parse dash-prefixed list timestamps")
        XCTAssertEqual(chapters[0].title, "Introduction")
    }
    
    func test_parseChaptersFromDescription_supportsAsteriskPrefix() {
        // GIVEN: Markdown-style asterisk list
        let text = "* 00:00 Introduction\n* 05:30 Main Topic\n* 12:00 Wrap Up"
        
        let chapters = ChapterService.parseChaptersFromDescription(text)
        
        XCTAssertEqual(chapters.count, 3, "Should parse asterisk-prefixed timestamps")
    }
    
    func test_parseChaptersFromDescription_supportsNumberedList() {
        // GIVEN: Numbered list before timestamps
        let text = "1. 00:00 Introduction\n2. 05:30 Main Topic\n3. 12:00 Wrap Up"
        
        let chapters = ChapterService.parseChaptersFromDescription(text)
        
        XCTAssertEqual(chapters.count, 3, "Should parse numbered list timestamps")
        XCTAssertEqual(chapters[0].title, "Introduction")
    }
    
    // MARK: - Separator Variants
    
    func test_parseChaptersFromDescription_supportsColonSeparator() {
        // GIVEN: Colon between timestamp and title
        let text = "00:00: Introduction\n05:30: Main Topic\n12:00: Wrap Up"
        
        let chapters = ChapterService.parseChaptersFromDescription(text)
        
        XCTAssertEqual(chapters.count, 3, "Should parse colon-separated timestamps")
        XCTAssertEqual(chapters[0].title, "Introduction")
    }
    
    func test_parseChaptersFromDescription_supportsEmDashSeparator() {
        // GIVEN: Em-dash separator
        let text = "00:00 — Introduction\n05:30 — Main Topic\n12:00 — Wrap Up"
        
        let chapters = ChapterService.parseChaptersFromDescription(text)
        
        XCTAssertEqual(chapters.count, 3, "Should parse em-dash-separated timestamps")
        XCTAssertEqual(chapters[0].title, "Introduction")
    }
    
    func test_parseChaptersFromDescription_supportsPipeSeparator() {
        // GIVEN: Pipe separator
        let text = "00:00 | Introduction\n05:30 | Main Topic\n12:00 | Wrap Up"
        
        let chapters = ChapterService.parseChaptersFromDescription(text)
        
        XCTAssertEqual(chapters.count, 3, "Should parse pipe-separated timestamps")
        XCTAssertEqual(chapters[0].title, "Introduction")
    }
    
    // MARK: - Real-world Descriptions
    
    func test_parseChaptersFromDescription_timFerrissFormat() {
        // GIVEN: Real Tim Ferriss Show format with brackets and HH:MM:SS
        let text = """
        Please enjoy this conversation with Dr. Andrew Huberman.
        
        [00:00] Introduction
        [06:12] The Science of Sleep
        [18:45] Cold Exposure Protocols
        [35:20] Dopamine and Motivation
        [1:02:30] Morning Routine Optimization
        [1:25:00] Closing Thoughts
        """
        
        let chapters = ChapterService.parseChaptersFromDescription(text)
        
        XCTAssertEqual(chapters.count, 6, "Should parse Tim Ferriss bracket format")
        XCTAssertEqual(chapters[0].title, "Introduction")
        XCTAssertEqual(chapters[0].startTime, 0)
        XCTAssertEqual(chapters[4].title, "Morning Routine Optimization")
        XCTAssertEqual(chapters[4].startTime, 3750)  // 1*3600 + 2*60 + 30
        XCTAssertEqual(chapters[5].title, "Closing Thoughts")
        XCTAssertEqual(chapters[5].startTime, 5100)  // 1*3600 + 25*60
    }
    
    func test_parseChaptersFromDescription_lexFridmanFormat() {
        // GIVEN: Lex Fridman style — bare timestamps with dash separators
        let text = """
        0:00 - Introduction
        2:23 - What is consciousness?
        15:40 - The hard problem
        1:05:12 - AI and the future
        2:30:00 - Meaning of life
        """
        
        let chapters = ChapterService.parseChaptersFromDescription(text)
        
        XCTAssertEqual(chapters.count, 5, "Should parse Lex Fridman format")
        XCTAssertEqual(chapters[0].title, "Introduction")
        XCTAssertEqual(chapters[3].title, "AI and the future")
        XCTAssertEqual(chapters[3].startTime, 3912)  // 1*3600 + 5*60 + 12
    }
    
    func test_parseChaptersFromDescription_htmlDescription() {
        // GIVEN: HTML-formatted description with timestamps
        let text = """
        <p>Show notes:</p>
        <p>[00:00] Introduction</p>
        <p>[05:30] Main Topic</p>
        <p>[12:00] Wrap Up</p>
        """
        
        let chapters = ChapterService.parseChaptersFromDescription(text)
        
        XCTAssertEqual(chapters.count, 3, "Should parse timestamps from HTML descriptions")
        XCTAssertEqual(chapters[0].title, "Introduction")
    }
    
    func test_parseChaptersFromDescription_bracketTimestampWithDash() {
        // GIVEN: Brackets with dash separator (hybrid format)
        let text = "[00:00] - Introduction\n[05:30] - Main Topic\n[12:00] - Wrap Up"
        
        let chapters = ChapterService.parseChaptersFromDescription(text)
        
        XCTAssertEqual(chapters.count, 3)
        XCTAssertEqual(chapters[0].title, "Introduction")
    }
    
    // MARK: - Edge Cases
    
    func test_parseChaptersFromDescription_singleTimestamp_returnsEmpty() {
        // A single timestamp isn't useful as chapters
        let text = "[00:00] Introduction"
        
        let chapters = ChapterService.parseChaptersFromDescription(text)
        
        XCTAssertTrue(chapters.isEmpty, "Single timestamp should return empty")
    }
    
    func test_parseChaptersFromDescription_noTimestamps_returnsEmpty() {
        let text = "This is a normal description without timestamps."
        
        let chapters = ChapterService.parseChaptersFromDescription(text)
        
        XCTAssertTrue(chapters.isEmpty)
    }
    
    func test_parseChaptersFromDescription_urlsNotTreatedAsChapters() {
        // URLs after timestamps should be filtered out
        let text = "00:00 Introduction\n05:00 http://example.com\n10:00 Conclusion"
        
        let chapters = ChapterService.parseChaptersFromDescription(text)
        
        // Should skip the URL line
        XCTAssertEqual(chapters.count, 2, "URLs should be filtered out")
        XCTAssertEqual(chapters[0].title, "Introduction")
        XCTAssertEqual(chapters[1].title, "Conclusion")
    }
    
    func test_parseChaptersFromDescription_combinedPrefixAndBrackets() {
        // GIVEN: Bullet + bracket combo
        let text = "• [00:00] Introduction\n• [05:30] Main Topic\n• [12:00] Wrap Up"
        
        let chapters = ChapterService.parseChaptersFromDescription(text)
        
        XCTAssertEqual(chapters.count, 3, "Should handle bullet + bracket combination")
        XCTAssertEqual(chapters[0].title, "Introduction")
    }

    // MARK: - Error responses are never cached

    /// A 503 or a 404 page used to be written to the 24-hour cache as the chapters file,
    /// so "no chapters" outlived the outage by a day: in memory for this launch, on disk
    /// for the next. An error response is neither parsed nor cached, so the first fetch
    /// after the server recovers gets the chapters, and a good response still caches.
    func test_errorResponse_isNotCached_theChaptersArriveOnceTheServerRecovers() async {
        let url = "https://chapters-status.test/\(UUID().uuidString)/chapters.json"
        let chaptersJSON = #"{"version":"1.2.0","chapters":[{"startTime":0,"title":"Intro"},{"startTime":60,"title":"Main"}]}"#
        let session = ScriptedStatusURLProtocol.session()
        let thisLaunch = ChapterService(session: session)

        ScriptedStatusURLProtocol.respond(to: url, status: 503, body: "Service Unavailable")
        let duringOutage = await thisLaunch.fetchChapters(url: url)
        XCTAssertEqual(duringOutage.count, 0, "precondition: the outage has no chapters")

        ScriptedStatusURLProtocol.respond(to: url, status: 200, body: chaptersJSON)
        let nextLaunch = await ChapterService(session: session).fetchChapters(url: url)
        XCTAssertEqual(nextLaunch.map(\.title), ["Intro", "Main"], "the disk cache kept the outage")
        let sameLaunch = await thisLaunch.fetchChapters(url: url)
        XCTAssertEqual(sameLaunch.map(\.title), ["Intro", "Main"], "the memory cache kept the outage")

        // Control: a good response is still cached through a later outage.
        ScriptedStatusURLProtocol.respond(to: url, status: 503, body: "Service Unavailable")
        let cachedInMemory = await thisLaunch.fetchChapters(url: url)
        XCTAssertEqual(cachedInMemory.map(\.title), ["Intro", "Main"], "control: memory cache")
        let cachedOnDisk = await ChapterService(session: session).fetchChapters(url: url)
        XCTAssertEqual(cachedOnDisk.map(\.title), ["Intro", "Main"], "control: disk cache")
    }

    // MARK: - Ultra's chapters file

    // Ultra's chapters URL is a content hash, so the file behind it never changes: it is read from memory and from
    // disk at any age. A feed's chapters file can be corrected at the same address, so `fetchChapters` keeps its
    // day-long expiry, and the two files are parsed by different rules.

    private final class TestClock: @unchecked Sendable {
        // Concurrency-safety: guarded by `lock`; the actor under test reads it from its own executor.
        private let lock = NSLock()
        private var value: Date
        init(_ start: Date) { value = start }
        var now: Date { lock.withLock { value } }
        func advance(by seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
    }

    private func newURL(_ host: String) -> String { "https://\(host).test/\(UUID().uuidString)/chapters.json" }

    /// The disk copy `ChapterService` keeps for `url` (mirrors its private `getCacheFile`). The immutability test
    /// takes it away to prove the memory copy alone serves a hit, and asserts it exists first, so a renamed cache
    /// file fails loudly instead of leaving that test vacuous.
    private func diskCopy(for url: String) -> URL {
        let hash = SHA256.hash(data: Data(url.utf8)).map { String(format: "%02x", $0) }.joined()
        return FileManager.default.temporaryDirectory.appendingPathComponent("chapters_\(hash).json")
    }

    func test_fetchUltraChapters_theWorkerFixture_parsesTwoChapters() async throws {
        let url = newURL("ultra-chapters-fixture")
        ScriptedStatusURLProtocol.respond(to: url, status: 200, body: String(decoding: try UltraFixtures.data("ultra-chapters"), as: UTF8.self))

        let chapters = await ChapterService(session: ScriptedStatusURLProtocol.session()).fetchUltraChapters(url: url)

        XCTAssertEqual(chapters.map(\.startTime), [0, 245])
        XCTAssertEqual(chapters.map(\.title), ["Introduction", "The housing market"])
        XCTAssertEqual(chapters.map(\.isHidden), [false, false])
    }

    /// A row stays only with a finite number `startTime` of 0 or more and a title that is text with something in it.
    /// The file is model output, so the rest is never trusted: `img`, `url` and `endTime` are not read; a `toc` of
    /// `false` drops the row (web `ultraFiles.ts`).
    func test_fetchUltraChapters_dropsBadRows_andSortsStably() async {
        let url = newURL("ultra-chapters-rows")
        let ties = (0..<12).map { #"{"startTime":10,"title":"tie \#($0)"}"# }.joined(separator: ",")
        ScriptedStatusURLProtocol.respond(to: url, status: 200, body: """
        {"version":"1.2.0","chapters":[
          {"startTime":300,"title":"Late"},
          {"startTime":100,"title":"Tied first"},
          {"startTime":50,"title":"Early"},
          {"startTime":100,"title":"Tied second"},
          {"startTime":-1,"title":"Negative"},
          {"startTime":"60","title":"Text time"},
          {"title":"No time"},
          {"startTime":null,"title":"Null time"},
          {"startTime":true,"title":"Boolean time"},
          {"startTime":60,"title":"   "},
          {"startTime":61,"title":""},
          {"startTime":62},
          {"startTime":63,"title":7},
          "a row that is not an object",
          {"startTime":0,"title":"Start"},
          {"startTime":120.5,"title":"  Padded  "},
          {"startTime":250,"title":"Extras","img":"https://cdn.test/a.png","url":"https://example.test","toc":false,"endTime":260},
          {"startTime":251,"title":"Toc true","img":"https://cdn.test/a.png","url":"https://example.test","toc":true,"endTime":260},
          {"startTime":252,"title":"Toc zero","toc":0},
          {"startTime":253,"title":"Toc text","toc":"no"},
          \(ties)
        ]}
        """)

        let chapters = await ChapterService(session: ScriptedStatusURLProtocol.session()).fetchUltraChapters(url: url)

        let expected = ["Start"] + (0..<12).map { "tie \($0)" }
            + ["Early", "Tied first", "Tied second", "Padded", "Toc true", "Toc zero", "Toc text", "Late"]
        XCTAssertEqual(chapters.map(\.title), expected, "bad rows dropped, the rest by time, equal times in declared order")
        XCTAssertEqual(chapters.first { $0.title == "Toc true" }.map { [$0.img ?? "nil", $0.url ?? "nil"] }, ["nil", "nil"], "img and url are never read")
        XCTAssertEqual(chapters.first { $0.title == "Padded" }?.startTime, 120.5, "a fractional time is kept")
        XCTAssertEqual(Set(chapters.map(\.isHidden)), [false])
    }

    /// A chapter whose `toc` is the JSON boolean `false` is hidden on the web, so it is not listed here either, and a
    /// claim under it is not shown. Any other `toc` keeps the row (the rows test covers the variants).
    func test_fetchUltraChapters_dropsTocFalseRows() async {
        let url = newURL("ultra-chapters-toc-false")
        ScriptedStatusURLProtocol.respond(to: url, status: 200, body: """
        {"version":"1.2.0","chapters":[
          {"startTime":0,"title":"Start"},
          {"startTime":245,"title":"Hidden","toc":false},
          {"startTime":600,"title":"Visible"}
        ]}
        """)

        let chapters = await ChapterService(session: ScriptedStatusURLProtocol.session()).fetchUltraChapters(url: url)

        XCTAssertEqual(chapters.map(\.startTime), [0, 600], "the toc:false row at 245 is not listed")
        XCTAssertEqual(chapters.map(\.title), ["Start", "Visible"])
    }

    func test_fetchUltraChapters_isImmutable_andTheFeedLoaderIsNot() async throws {
        let ultraURL = newURL("ultra-chapters-immutable")
        let feedURL = newURL("feed-chapters-aging")
        let body = #"{"version":"1.2.0","chapters":[{"startTime":0,"title":"Intro"},{"startTime":60,"title":"Main"}]}"#
        let session = ScriptedStatusURLProtocol.session()
        let clock = TestClock(Date())
        func freshService() -> ChapterService { ChapterService(session: session, now: { clock.now }, lifetime: { 3600 }) }

        let original = freshService()
        ScriptedStatusURLProtocol.respond(to: ultraURL, status: 200, body: body)
        ScriptedStatusURLProtocol.respond(to: feedURL, status: 200, body: body)
        let ultra = await original.fetchUltraChapters(url: ultraURL)
        let feed = await original.fetchChapters(url: feedURL)
        XCTAssertEqual(ultra.map(\.title), ["Intro", "Main"], "precondition: the Ultra file parsed")
        XCTAssertEqual(feed.map(\.title), ["Intro", "Main"], "precondition: the feed file parsed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: diskCopy(for: ultraURL).path), "precondition: the Ultra fetch wrote its disk copy")

        // Two days on, far past the one-hour lifetime the feed loader was given, and both servers now answer with other bytes.
        clock.advance(by: 48 * 3600)
        let corrected = #"{"version":"1.2.0","chapters":[{"startTime":0,"title":"Corrected"}]}"#
        ScriptedStatusURLProtocol.respond(to: ultraURL, status: 200, body: corrected)
        ScriptedStatusURLProtocol.respond(to: feedURL, status: 200, body: corrected)

        // Disk: a fresh service has no memory copy, and both files are two days old.
        let ultraFromDisk = await freshService().fetchUltraChapters(url: ultraURL)
        XCTAssertEqual(ultraFromDisk.map(\.title), ["Intro", "Main"], "a two-day-old Ultra disk copy is served")
        let feedFromDisk = await freshService().fetchChapters(url: feedURL)
        XCTAssertEqual(feedFromDisk.map(\.title), ["Corrected"], "control: a feed disk copy past its lifetime is refetched")

        // Memory: with the Ultra disk copy gone, only the original service's memory copy can answer.
        try FileManager.default.removeItem(at: diskCopy(for: ultraURL))
        let ultraFromMemory = await original.fetchUltraChapters(url: ultraURL)
        XCTAssertEqual(ultraFromMemory.map(\.title), ["Intro", "Main"], "a two-day-old Ultra memory copy is served")
        XCTAssertEqual(ScriptedStatusURLProtocol.requestCount(for: ultraURL), 1, "Ultra's file is never asked for again, whatever the lifetime")
        let feedFromMemory = await original.fetchChapters(url: feedURL)
        XCTAssertEqual(feedFromMemory.map(\.title), ["Corrected"], "control: a feed memory copy past its lifetime is refetched")
    }

    /// With no expiry, a cached error page would never leave. A non-2xx answer is not cached, here or on disk.
    func test_fetchUltraChapters_anErrorIsNotCached() async {
        let body = #"{"version":"1.2.0","chapters":[{"startTime":0,"title":"Intro"},{"startTime":60,"title":"Main"}]}"#
        let session = ScriptedStatusURLProtocol.session()
        let thisLaunch = ChapterService(session: session)

        // The same service, once the server recovers.
        let sameLaunchURL = newURL("ultra-chapters-status-memory")
        ScriptedStatusURLProtocol.respond(to: sameLaunchURL, status: 503, body: "Service Unavailable")
        let duringOutage = await thisLaunch.fetchUltraChapters(url: sameLaunchURL)
        XCTAssertEqual(duringOutage.count, 0, "precondition: the outage has no chapters")
        ScriptedStatusURLProtocol.respond(to: sameLaunchURL, status: 200, body: body)
        let afterRecovery = await thisLaunch.fetchUltraChapters(url: sameLaunchURL)
        XCTAssertEqual(afterRecovery.map(\.title), ["Intro", "Main"], "the memory cache kept the outage")

        // The next launch.
        let nextLaunchURL = newURL("ultra-chapters-status-disk")
        ScriptedStatusURLProtocol.respond(to: nextLaunchURL, status: 503, body: "Service Unavailable")
        let outageAgain = await thisLaunch.fetchUltraChapters(url: nextLaunchURL)
        XCTAssertEqual(outageAgain.count, 0, "precondition: the second outage has no chapters")
        ScriptedStatusURLProtocol.respond(to: nextLaunchURL, status: 200, body: body)
        let nextLaunch = await ChapterService(session: session).fetchUltraChapters(url: nextLaunchURL)
        XCTAssertEqual(nextLaunch.map(\.title), ["Intro", "Main"], "the disk cache kept the outage")
    }

    /// A 200 that is not the file (a captive portal's HTML, an empty or cut-off body, JSON of another shape) would be
    /// pinned for good, because an Ultra copy never expires. Only a JSON object with a `chapters` array is the file.
    func test_fetchUltraChapters_aBodyThatIsNotAChaptersFile_isNotCached_andTheNextCallRefetches() async {
        let good = #"{"version":"1.2.0","chapters":[{"startTime":0,"title":"Intro"},{"startTime":60,"title":"Main"}]}"#
        let rows: [(name: String, body: String)] = [
            ("a captive portal's HTML page", "<html><body><p>Sign in to the network</p></body></html>"),
            ("an empty body", ""),
            ("a JSON file cut off mid-way", #"{"version":"1.2.0","chapters":[{"startTime":0,"ti"#),
            ("a JSON array", "[]"),
            ("an object with no chapters key", #"{"version":"1.2.0"}"#),
            ("a chapters value that is not an array", #"{"chapters":{"startTime":0,"title":"Intro"}}"#),
        ]
        let session = ScriptedStatusURLProtocol.session()
        for row in rows {
            let url = newURL("ultra-chapters-notafile")
            let service = ChapterService(session: session)

            ScriptedStatusURLProtocol.respond(to: url, status: 200, body: row.body)
            let first = await service.fetchUltraChapters(url: url)
            XCTAssertEqual(first.count, 0, "\(row.name) has no chapters")
            XCTAssertFalse(FileManager.default.fileExists(atPath: diskCopy(for: url).path), "\(row.name) was written to disk")

            ScriptedStatusURLProtocol.respond(to: url, status: 200, body: good)
            let second = await service.fetchUltraChapters(url: url)
            XCTAssertEqual(second.map(\.title), ["Intro", "Main"], "\(row.name) was pinned: the next call did not refetch")
        }
    }

    /// A chapters file with nothing in it is still the file, whatever the row filter keeps, so it is cached like any other.
    func test_fetchUltraChapters_aChaptersFileWithNoUsableRows_isCached() async {
        let good = #"{"version":"1.2.0","chapters":[{"startTime":0,"title":"Intro"}]}"#
        let rows: [(name: String, body: String)] = [
            ("an empty list", #"{"version":"1.2.0","chapters":[]}"#),
            ("rows that are all dropped", #"{"chapters":[{"startTime":-1,"title":"Negative"},{"title":"No time"},{"startTime":5,"title":" "}]}"#),
        ]
        let session = ScriptedStatusURLProtocol.session()
        for row in rows {
            let url = newURL("ultra-chapters-nousablerows")
            let service = ChapterService(session: session)

            ScriptedStatusURLProtocol.respond(to: url, status: 200, body: row.body)
            let first = await service.fetchUltraChapters(url: url)
            XCTAssertEqual(first.count, 0, "\(row.name) has no chapters")

            // The server now answers differently: a cached file means the next call makes no request.
            ScriptedStatusURLProtocol.respond(to: url, status: 200, body: good)
            let sameLaunch = await service.fetchUltraChapters(url: url)
            XCTAssertEqual(sameLaunch.count, 0, "\(row.name): the memory copy was not kept")
            let nextLaunch = await ChapterService(session: session).fetchUltraChapters(url: url)
            XCTAssertEqual(nextLaunch.count, 0, "\(row.name): the disk copy was not kept")
        }
    }

    /// A disk copy that is not a chapters file (damaged, or left by something else) is a miss, not an answer.
    func test_fetchUltraChapters_aDiskCopyThatIsNotAChaptersFile_isRefetched() async throws {
        let url = newURL("ultra-chapters-baddisk")
        try Data("<html>Sign in</html>".utf8).write(to: diskCopy(for: url))
        ScriptedStatusURLProtocol.respond(to: url, status: 200, body: #"{"chapters":[{"startTime":0,"title":"Intro"}]}"#)

        let chapters = await ChapterService(session: ScriptedStatusURLProtocol.session()).fetchUltraChapters(url: url)

        XCTAssertEqual(chapters.map(\.title), ["Intro"], "the damaged disk copy was served")
    }

    /// `clearCache()` drops Ultra's memo along with the publishers' memory cache, so it must reach it.
    func test_clearCache_emptiesTheUltraMemo() async throws {
        let url = newURL("ultra-chapters-clear")
        let service = ChapterService(session: ScriptedStatusURLProtocol.session())
        ScriptedStatusURLProtocol.respond(to: url, status: 200, body: #"{"chapters":[{"startTime":0,"title":"Intro"}]}"#)
        let first = await service.fetchUltraChapters(url: url)
        XCTAssertEqual(first.map(\.title), ["Intro"], "precondition: the file parsed")

        // With the disk copy gone and the server down, only the memo can answer.
        try FileManager.default.removeItem(at: diskCopy(for: url))
        ScriptedStatusURLProtocol.respond(to: url, status: 503, body: "Service Unavailable")
        let fromMemo = await service.fetchUltraChapters(url: url)
        XCTAssertEqual(fromMemo.map(\.title), ["Intro"], "control: the memo answers")

        await service.clearCache()
        let afterClear = await service.fetchUltraChapters(url: url)
        XCTAssertEqual(afterClear.count, 0, "clearCache() left the Ultra memo behind")
    }

    /// What a sign-out drops: Ultra's memo, and only that. The publishers' chapters held in memory are not Ultra's and stay.
    func test_clearUltraMemo_dropsOnlyUltrasMemo_andLeavesThePublishersMemoryCache() async throws {
        let ultraURL = newURL("ultra-chapters-clear-memo")
        let feedURL = newURL("feed-chapters-clear-memo")
        let body = #"{"chapters":[{"startTime":0,"title":"Intro"}]}"#
        let service = ChapterService(session: ScriptedStatusURLProtocol.session())
        ScriptedStatusURLProtocol.respond(to: ultraURL, status: 200, body: body)
        ScriptedStatusURLProtocol.respond(to: feedURL, status: 200, body: body)
        let ultra = await service.fetchUltraChapters(url: ultraURL)
        let feed = await service.fetchChapters(url: feedURL)
        XCTAssertEqual(ultra.map(\.title), ["Intro"], "precondition: the Ultra file parsed")
        XCTAssertEqual(feed.map(\.title), ["Intro"], "precondition: the feed file parsed")

        // With both disk copies gone and the server down, only memory can answer.
        try FileManager.default.removeItem(at: diskCopy(for: ultraURL))
        try FileManager.default.removeItem(at: diskCopy(for: feedURL))
        ScriptedStatusURLProtocol.respond(to: ultraURL, status: 503, body: "Service Unavailable")
        ScriptedStatusURLProtocol.respond(to: feedURL, status: 503, body: "Service Unavailable")
        let ultraFromMemo = await service.fetchUltraChapters(url: ultraURL)
        XCTAssertEqual(ultraFromMemo.map(\.title), ["Intro"], "control: the memo answers")

        await service.clearUltraMemo()

        let ultraAfter = await service.fetchUltraChapters(url: ultraURL)
        let feedAfter = await service.fetchChapters(url: feedURL)
        XCTAssertEqual(ultraAfter.count, 0, "clearUltraMemo() left the Ultra memo behind")
        XCTAssertEqual(feedAfter.map(\.title), ["Intro"], "the publisher's chapters in memory stay")
    }

    /// The same bytes, read by the feed loader and by the Ultra loader: a feed's blank title stays (and `img` with
    /// it), and Ultra's file never shows a chapter with nothing to say.
    func test_theTwoParsers_stayApart() async {
        let body = #"{"chapters":[{"startTime":0,"title":"Intro"},{"startTime":30,"title":""},{"startTime":60,"title":"Main","img":"https://cdn.test/m.png"}]}"#
        let feedURL = newURL("parsers-apart-feed")
        let ultraURL = newURL("parsers-apart-ultra")
        ScriptedStatusURLProtocol.respond(to: feedURL, status: 200, body: body)
        ScriptedStatusURLProtocol.respond(to: ultraURL, status: 200, body: body)
        let service = ChapterService(session: ScriptedStatusURLProtocol.session())

        let feed = await service.fetchChapters(url: feedURL)
        let ultra = await service.fetchUltraChapters(url: ultraURL)

        XCTAssertEqual(feed.map(\.title), ["Intro", "", "Main"], "the feed loader keeps a blank title")
        XCTAssertEqual(feed.map(\.img), [nil, nil, "https://cdn.test/m.png"], "the feed loader keeps img")
        XCTAssertEqual(ultra.map(\.title), ["Intro", "Main"], "the Ultra loader drops a blank title")
        XCTAssertEqual(ultra.map(\.img), [nil, nil], "the Ultra loader never reads img")
    }

    // MARK: - Cache lifetime (Settings › Advanced › Cache Duration) and the offline fall-back

    // A publisher's chapters are used for the lifetime the listener chose, then fetched again. When that fetch fails (offline, an
    // error status, a page that is not a chapters file) the saved copy is served at any age, so chapters do not vanish offline after
    // a day. A chapters file with no chapters in it is the publisher's answer, not a failure. Ultra's chapters never expire (above).

    private final class TestLifetime: @unchecked Sendable {
        // Concurrency-safety: guarded by `lock`; the actor under test reads it from its own executor.
        private let lock = NSLock()
        private var value: TimeInterval
        init(hours: Double) { value = hours * 3600 }
        var seconds: TimeInterval { lock.withLock { value } }
        func set(hours: Double) { lock.withLock { value = hours * 3600 } }
    }

    private static let savedChapters = #"{"version":"1.2.0","chapters":[{"startTime":0,"title":"Intro"},{"startTime":60,"title":"Main"}]}"#
    private static let correctedChapters = #"{"version":"1.2.0","chapters":[{"startTime":0,"title":"Corrected"}]}"#

    /// Fetches `url` once with the saved body scripted, dates its disk copy to `start` (the file system stamps the real time, not the
    /// test clock), then scripts the corrected body, so what a later read returns says whether it asked.
    private func seedChapters(_ url: String, on service: ChapterService, at start: Date) async throws {
        ScriptedStatusURLProtocol.respond(to: url, status: 200, body: Self.savedChapters)
        let first = await service.fetchChapters(url: url)
        XCTAssertEqual(first.map(\.title), ["Intro", "Main"], "precondition: the first fetch parsed")
        try FileManager.default.setAttributes([.modificationDate: start], ofItemAtPath: diskCopy(for: url).path)
        ScriptedStatusURLProtocol.respond(to: url, status: 200, body: Self.correctedChapters)
    }

    func test_feedChapters_withinTheLifetime_areServedWithoutARequest() async throws {
        let url = newURL("feed-chapters-within")
        let start = Date()
        let clock = TestClock(start)
        let session = ScriptedStatusURLProtocol.session()
        func service() -> ChapterService { ChapterService(session: session, now: { clock.now }, lifetime: { 48 * 3600 }) }
        let original = service()
        try await seedChapters(url, on: original, at: start)

        clock.advance(by: 48 * 3600 - 1)
        let fromMemory = await original.fetchChapters(url: url)
        let fromDisk = await service().fetchChapters(url: url)

        XCTAssertEqual(fromMemory.map(\.title), ["Intro", "Main"], "the memory copy is served")
        XCTAssertEqual(fromDisk.map(\.title), ["Intro", "Main"], "the disk copy is served")
        XCTAssertEqual(ScriptedStatusURLProtocol.requestCount(for: url), 1, "no request within the lifetime")
    }

    func test_feedChapters_pastTheLifetime_areFetchedOnce_andTheSavedCopyIsReplaced() async throws {
        let url = newURL("feed-chapters-past")
        let start = Date()
        let clock = TestClock(start)
        let service = ChapterService(session: ScriptedStatusURLProtocol.session(), now: { clock.now }, lifetime: { 2 * 3600 })
        try await seedChapters(url, on: service, at: start)

        clock.advance(by: 2 * 3600 + 1)
        let refetched = await service.fetchChapters(url: url)
        let again = await service.fetchChapters(url: url)

        XCTAssertEqual(refetched.map(\.title), ["Corrected"], "past the lifetime the chapters are fetched again")
        XCTAssertEqual(again.map(\.title), ["Corrected"])
        XCTAssertEqual(ScriptedStatusURLProtocol.requestCount(for: url), 2, "one request, and the new copy starts a new lifetime")
        XCTAssertEqual(try String(contentsOf: diskCopy(for: url), encoding: .utf8), Self.correctedChapters, "the saved copy was replaced")
    }

    func test_EDGE_feedChapters_exactlyAtTheLifetime_areFetchedAgain() async throws {
        let url = newURL("feed-chapters-edge")
        let start = Date()
        let clock = TestClock(start)
        let session = ScriptedStatusURLProtocol.session()
        func service() -> ChapterService { ChapterService(session: session, now: { clock.now }, lifetime: { 3 * 3600 }) }
        let original = service()
        try await seedChapters(url, on: original, at: start)

        clock.advance(by: 3 * 3600 - 1)
        let oneSecondBefore = await original.fetchChapters(url: url)
        let oneSecondBeforeFromDisk = await service().fetchChapters(url: url)
        XCTAssertEqual(oneSecondBefore.map(\.title), ["Intro", "Main"], "a second before the lifetime the memory copy is served")
        XCTAssertEqual(oneSecondBeforeFromDisk.map(\.title), ["Intro", "Main"], "a second before the lifetime the disk copy is served")

        clock.advance(by: 1)
        let atTheLifetime = await original.fetchChapters(url: url)
        XCTAssertEqual(atTheLifetime.map(\.title), ["Corrected"], "a copy exactly as old as the lifetime is fetched again")
        XCTAssertEqual(ScriptedStatusURLProtocol.requestCount(for: url), 2)
    }

    func test_feedChapters_aFailedRefetch_servesTheSavedCopyAtAnyAge_untilTheServerAnswers() async throws {
        let failures: [(name: String, fail: (String) -> Void)] = [
            ("offline", { ScriptedStatusURLProtocol.goOffline($0) }),
            ("a 503", { ScriptedStatusURLProtocol.respond(to: $0, status: 503, body: "Service Unavailable") }),
            ("a 404", { ScriptedStatusURLProtocol.respond(to: $0, status: 404, body: "Not Found") }),
            ("a captive portal's page", { ScriptedStatusURLProtocol.respond(to: $0, status: 200, body: "<html><body>Sign in to the network</body></html>") }),
        ]
        for row in failures {
            let url = newURL("feed-chapters-offline")
            let start = Date()
            let clock = TestClock(start)
            let session = ScriptedStatusURLProtocol.session()
            func service() -> ChapterService { ChapterService(session: session, now: { clock.now }, lifetime: { 2 * 3600 }) }
            let original = service()
            try await seedChapters(url, on: original, at: start)

            clock.advance(by: 30 * 24 * 3600)
            row.fail(url)
            let sameLaunch = await original.fetchChapters(url: url)
            let nextLaunch = await service().fetchChapters(url: url)
            XCTAssertEqual(sameLaunch.map(\.title), ["Intro", "Main"], "\(row.name): the month-old saved copy is served")
            XCTAssertEqual(nextLaunch.map(\.title), ["Intro", "Main"], "\(row.name): the month-old saved copy is served after a relaunch")
            XCTAssertEqual(ScriptedStatusURLProtocol.requestCount(for: url), 3, "\(row.name): each read past the lifetime still asks")

            // The fall-back is not a fresh copy: the first read once the server answers gets the new chapters. Past the short window in
            // which a page that is not a chapters file is not asked for again.
            clock.advance(by: ChapterService.notChaptersRetryInterval)
            ScriptedStatusURLProtocol.respond(to: url, status: 200, body: Self.correctedChapters)
            let recovered = await original.fetchChapters(url: url)
            XCTAssertEqual(recovered.map(\.title), ["Corrected"], "\(row.name): the server answered again")
        }
    }

    /// A 2xx answer that is not a chapters file (a captive portal's page) is not asked for again within a short window, so each item
    /// visit and empty retry does not contact the publisher; the saved good copy is served throughout and never replaced.
    func test_feedChapters_anAnswerThatIsNotAChaptersFile_isNotAskedAgainWithinTheWindow() async throws {
        let url = newURL("feed-chapters-not-a-file")
        let start = Date()
        let clock = TestClock(start)
        let service = ChapterService(session: ScriptedStatusURLProtocol.session(), now: { clock.now }, lifetime: { 2 * 3600 })
        try await seedChapters(url, on: service, at: start)

        clock.advance(by: 3 * 3600)
        ScriptedStatusURLProtocol.respond(to: url, status: 200, body: "<html><body>Sign in to the network</body></html>")
        let first = await service.fetchChapters(url: url)
        clock.advance(by: ChapterService.notChaptersRetryInterval - 1)
        let second = await service.fetchChapters(url: url)
        XCTAssertEqual(first.map(\.title), ["Intro", "Main"], "the saved copy is served")
        XCTAssertEqual(second.map(\.title), ["Intro", "Main"], "the saved copy is served inside the window")
        XCTAssertEqual(ScriptedStatusURLProtocol.requestCount(for: url), 2, "two reads inside the window make one request")

        clock.advance(by: 1)
        let afterTheWindow = await service.fetchChapters(url: url)
        XCTAssertEqual(afterTheWindow.map(\.title), ["Intro", "Main"], "the saved copy is still served")
        XCTAssertEqual(ScriptedStatusURLProtocol.requestCount(for: url), 3, "a read once the window ends asks again")
        XCTAssertEqual(try String(contentsOf: diskCopy(for: url), encoding: .utf8), Self.savedChapters, "the saved copy was never replaced")
    }

    /// A cancelled fetch is the reader leaving, not a failure: no saved copy is served for it, as the transcript and Ultra paths do.
    func test_feedChapters_aCancelledRefetch_servesNothing_andKeepsTheSavedCopy() async throws {
        let url = newURL("feed-chapters-cancelled")
        let start = Date()
        let clock = TestClock(start)
        let service = ChapterService(session: ScriptedStatusURLProtocol.session(), now: { clock.now }, lifetime: { 2 * 3600 })
        try await seedChapters(url, on: service, at: start)

        clock.advance(by: 3 * 3600)
        ScriptedStatusURLProtocol.fail(url, with: .cancelled)
        let cancelled = await service.fetchChapters(url: url)

        XCTAssertEqual(cancelled.count, 0, "a cancelled fetch does not fall back to the saved copy")
        XCTAssertEqual(ScriptedStatusURLProtocol.requestCount(for: url), 2, "precondition: the refetch was made")
        XCTAssertEqual(try String(contentsOf: diskCopy(for: url), encoding: .utf8), Self.savedChapters, "the saved copy stays")
    }

    func test_feedChapters_anAnswerWithNoChapters_isNotAFailure_andReplacesTheSavedCopy() async throws {
        let url = newURL("feed-chapters-none")
        let start = Date()
        let clock = TestClock(start)
        let session = ScriptedStatusURLProtocol.session()
        let service = ChapterService(session: session, now: { clock.now }, lifetime: { 2 * 3600 })
        try await seedChapters(url, on: service, at: start)

        clock.advance(by: 3 * 3600)
        ScriptedStatusURLProtocol.respond(to: url, status: 200, body: #"{"version":"1.2.0","chapters":[]}"#)
        let answered = await service.fetchChapters(url: url)
        XCTAssertEqual(answered.count, 0, "the publisher took the chapters away")

        clock.advance(by: 3 * 3600)
        ScriptedStatusURLProtocol.goOffline(url)
        let offline = await ChapterService(session: session, now: { clock.now }, lifetime: { 2 * 3600 }).fetchChapters(url: url)
        XCTAssertEqual(offline.count, 0, "offline, the saved copy is the empty answer, not the chapters it replaced")
    }

    func test_feedChapters_aChangedLifetime_takesEffectOnTheNextRead() async throws {
        let url = newURL("feed-chapters-changed")
        let start = Date()
        let clock = TestClock(start)
        let lifetime = TestLifetime(hours: 24)
        let service = ChapterService(session: ScriptedStatusURLProtocol.session(), now: { clock.now }, lifetime: { lifetime.seconds })
        try await seedChapters(url, on: service, at: start)

        clock.advance(by: 3 * 3600)
        let underADay = await service.fetchChapters(url: url)
        XCTAssertEqual(underADay.map(\.title), ["Intro", "Main"], "precondition: three hours into a day-long lifetime")

        lifetime.set(hours: 2)
        let underTwoHours = await service.fetchChapters(url: url)
        XCTAssertEqual(underTwoHours.map(\.title), ["Corrected"], "a shorter lifetime makes the next read fetch")
        XCTAssertEqual(ScriptedStatusURLProtocol.requestCount(for: url), 2)

        // The app's setter replaces the source, and a longer lifetime keeps the copy longer.
        service.setLifetime { 48 * 3600 }
        clock.advance(by: 30 * 3600)
        let underTwoDays = await service.fetchChapters(url: url)
        XCTAssertEqual(underTwoDays.map(\.title), ["Corrected"])
        XCTAssertEqual(ScriptedStatusURLProtocol.requestCount(for: url), 2, "30 hours into a two-day lifetime, no request")
    }

    /// The services read their lifetime from Settings only once the app points them at it, so the wiring is pinned by its text.
    func test_theAppPointsBothServicesAtTheCacheDurationSetting() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/YourPodsApp.swift"), encoding: .utf8)
            .filter { !$0.isWhitespace }
        XCTAssertTrue(app.contains("ChapterService.shared.setLifetime(cacheLifetime)"), "the chapter cache never reads Settings")
        XCTAssertTrue(app.contains("TranscriptService.shared.setLifetime(cacheLifetime)"), "the transcript cache never reads Settings")
        XCTAssertTrue(app.contains("TimeInterval(settings.feedCacheDurationHours)*3600"), "the lifetime is not the Cache Duration setting")
    }
}

// MARK: - Stub

/// Serves a scripted status and body per URL, so a test can stage an outage and then the
/// recovery at the same address. Unscripted URLs fail as unreachable.
final class ScriptedStatusURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var responses: [String: (status: Int, body: Data)] = [:]
    /// Requests started per URL, scripted or not.
    // Concurrency-safety: read and written only under `lock`.
    nonisolated(unsafe) private static var requests: [String: Int] = [:]

    static func respond(to url: String, status: Int, body: String) {
        lock.withLock { responses[url] = (status, Data(body.utf8)) }
    }

    /// Unscripts `url`, so the next request to it fails as unreachable: the device is offline.
    static func goOffline(_ url: String) {
        _ = lock.withLock { responses.removeValue(forKey: url) }
    }

    /// How many requests for `url` have started.
    static func requestCount(for url: String) -> Int {
        lock.withLock { requests[url, default: 0] }
    }

    static func respond(to url: String, status: Int, data: Data) {
        lock.withLock { responses[url] = (status, data) }
    }

    /// Scripts `url` to fail with `code`, as a request the reader abandoned fails with `.cancelled`.
    static func fail(_ url: String, with code: URLError.Code) {
        lock.withLock { failures[url] = code }
    }
    // Concurrency-safety: read and written only under `lock`.
    nonisolated(unsafe) private static var failures: [String: URLError.Code] = [:]

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScriptedStatusURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let url = request.url { Self.lock.withLock { Self.requests[url.absoluteString, default: 0] += 1 } }
        if let url = request.url, let code = Self.lock.withLock({ Self.failures[url.absoluteString] }) {
            client?.urlProtocol(self, didFailWithError: URLError(code))
            return
        }
        guard let url = request.url,
              let scripted = Self.lock.withLock({ Self.responses[url.absoluteString] }),
              let response = HTTPURLResponse(url: url, statusCode: scripted.status, httpVersion: nil, headerFields: nil)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: scripted.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
