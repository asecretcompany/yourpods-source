import XCTest

/// Hard rule: "Respect `syncConflictStrategy` in all code paths — it's the
/// user's source of truth."
///
/// `PodcastManager.refreshAndSync`'s `strategy` parameter is defaulted
/// (`strategy: SyncStrategy = .serverWins` at `PodcastManager.swift:1636`),
/// so a call site that simply omits `strategy:` compiles cleanly and
/// silently overrides whatever conflict strategy the user configured. This
/// exact class of bug has recurred twice already — three call sites fixed
/// first, two more in a later pass — and nothing structural stopped a sixth.
/// This scan is that structure: every `refreshAndSync(` call under
/// `YourPods/YourPods`, outside `PodcastManager.swift` itself (which owns
/// the declaration, not a call site), must pass `strategy:` explicitly.
///
/// No allowlist for "internal forwarding sites" is needed: `grep -rn "func
/// refreshAndSync" YourPods` finds exactly one declaration
/// (`PodcastManager.swift:1632`) and nothing else in the app forwards to it
/// under a different name. Building allowlist machinery for a case that
/// does not occur would be exactly the kind of unnecessary indirection this
/// guard is meant to keep out of the codebase.
final class SyncStrategyCallSiteGuardTests: XCTestCase {

    // MARK: - Scanner
    //
    // Extracted into static functions so the real file scan below and the
    // scanner self-checks exercise the exact same decision logic — a test
    // that re-derives its own copy of "what counts as a violation" can
    // drift from the real scanner and keep passing while the real one rots.

    /// `PodcastManager.swift` owns the declaration (`func refreshAndSync(`,
    /// whose own parameter list legitimately contains `strategy:`) plus two
    /// doc-comment mentions (`/// Extracted from \`refreshAndSync()\` ...`)
    /// that are not call sites at all. Excluded by name rather than relying
    /// on the comment-stripper alone, so the intent — "this file is not in
    /// scope, it's the callee" — is explicit rather than an accident of how
    /// comments happen to get stripped.
    private static let declarationFile = "PodcastManager.swift"

    /// The line with its trailing `//` comment removed. `//` inside a
    /// string literal is not a comment — mirrors
    /// `RawSaveGuardTests.code(in:)` exactly, so a doc-comment mention of
    /// `refreshAndSync()` (as in `PodcastManager.swift`'s own doc comments)
    /// is never mistaken for a real call, and a call token following a URL
    /// on the same line is never hidden by truncating at the first `/`.
    private static func code(in line: String) -> String {
        var code = ""
        var insideStringLiteral = false
        var escaped = false
        var previous: Character?
        for character in line {
            if insideStringLiteral {
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { insideStringLiteral = false }
            } else if character == "\"" {
                insideStringLiteral = true
            } else if character == "/", previous == "/" {
                code.removeLast()   // drop the first slash of the `//`
                break
            }
            code.append(character)
            previous = character
        }
        return code
    }

    /// Character-exact match of `literal` in `chars` starting at `index`.
    private static func matches(_ chars: [Character], at index: Int, _ literal: String) -> Bool {
        let lit = Array(literal)
        guard index + lit.count <= chars.count else { return false }
        for offset in 0..<lit.count where chars[index + offset] != lit[offset] { return false }
        return true
    }

    /// One violation per `refreshAndSync(` call whose own argument list does
    /// not contain `strategy:`.
    ///
    /// Every one of the twelve real call sites spans multiple lines — the
    /// call token ends its own line and `strategy:` (when present) appears
    /// 3-5 lines later, right before the closing paren — so a check that
    /// only looks at the line containing the call token would flag all
    /// twelve as violations. This walks the call's own argument list instead
    /// — balanced-paren aware, starting at the `(` that opens the call and
    /// ending at its matching `)` — and inspects only that span. That is
    /// deliberately more precise than a fixed N-lines-after window: a window
    /// can both undershoot a call that happens to wrap wider than usual and
    /// overshoot into unrelated code that also happens to say `strategy:`
    /// (see the `doesNotCreditAnUnrelatedStrategyMentionAfterTheCall` and
    /// `findsStrategyNoMatterHowManyLinesTheCallSpans` rows of
    /// `scannerCases` below) — there is no window width that is
    /// simultaneously safe against both failure modes for every possible
    /// call shape.
    private static func violationLines(in source: String, file: String) -> [String] {
        // Comment-strip each line first (preserving the line count) so a
        // commented-out call, or a call token mentioned only in prose, is
        // never mistaken for real code.
        let strippedLines = source.components(separatedBy: "\n").map(code(in:))
        let chars = Array(strippedLines.joined(separator: "\n"))

        var violations: [String] = []
        var i = 0
        while i < chars.count {
            guard matches(chars, at: i, "refreshAndSync(") else {
                i += 1
                continue
            }
            let callStart = i
            let openParenIndex = i + "refreshAndSync(".count - 1
            var depth = 1
            var j = openParenIndex + 1
            while j < chars.count, depth > 0 {
                if chars[j] == "(" { depth += 1 }
                if chars[j] == ")" { depth -= 1 }
                j += 1
            }
            let argSpanEnd = max(openParenIndex + 1, j - 1)
            let argSpan = String(chars[(openParenIndex + 1)..<argSpanEnd])
            if !argSpan.contains("strategy:") {
                let line = chars[0..<callStart].filter { $0 == "\n" }.count + 1
                violations.append("\(file):\(line)")
            }
            i = j
        }
        return violations
    }

    // MARK: - Source root

    /// Every Swift file under the iOS app target, minus the one file named by `excluded` (the file that owns
    /// the declaration the scan is about), or every file when `excluded` is nil.
    private func appSourceFiles(excluding excluded: String? = nil) throws -> [(name: String, contents: String)] {
        // <repo>/YourPodsTests/SyncStrategyCallSiteGuardTests.swift → <repo>
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceRoot = repoRoot.appendingPathComponent("YourPods/YourPods")
        // NOTE: this unwrap does NOT detect a misrooted path. `enumerator(at:)`
        // returns non-nil even when `sourceRoot` does not exist on disk — it
        // simply yields zero results, which the file-count floor assertion
        // below is what actually catches (confirmed by pointing `sourceRoot`
        // at a nonexistent directory and observing the failure come from
        // `XCTAssertGreaterThan`, not from here). The only thing this guards
        // against is `FileManager` failing to construct an enumerator object
        // at all, which in practice does not happen for a well-formed file
        // URL built locally from `#filePath`.
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(at: sourceRoot, includingPropertiesForKeys: nil),
            "FileManager could not construct an enumerator for \(sourceRoot.path)"
        )
        var files: [(name: String, contents: String)] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            guard url.lastPathComponent != excluded else { continue }
            files.append((url.lastPathComponent, try String(contentsOf: url, encoding: .utf8)))
        }
        XCTAssertGreaterThan(files.count, 100,
                             "Only \(files.count) app sources found at \(sourceRoot.path) — scanner is misrooted, fix the path instead of skipping")
        return files
    }

    // MARK: - Scanner self-checks (prove the detector can fail)
    //
    // "A guard that cannot fail is not evidence." These prove the scanner
    // reports both true positives and true negatives, on shapes that mirror
    // the real call sites, before trusting it against the real tree.
    //
    // Table-driven (one row per shape) rather than one method per shape —
    // mirrors `AVAssetSyncAccessGuardTests.ScannerCase`/`scannerCases` — so
    // adding a new shape is a one-row edit instead of a new near-identical
    // method. `reason` carries forward exactly the rationale that used to
    // live as each method's own doc comment; nothing was dropped in the
    // collapse.
    private struct ScannerCase {
        let name: String
        let source: String
        let expected: [String]
        let reason: String
    }

    private static let scannerCases: [ScannerCase] = [
        ScannerCase(
            name: "flagsSingleLineCallMissingStrategy",
            source: "let c = await podcastManager.refreshAndSync(playerManager: pm, downloadManager: dm, settingsManager: sm)",
            expected: ["fixture:1"],
            reason: "must flag a known-bad single-line call"
        ),
        ScannerCase(
            name: "allowsSingleLineCallWithStrategy",
            source: "let c = await podcastManager.refreshAndSync(playerManager: pm, downloadManager: dm, settingsManager: sm, strategy: strategy)",
            expected: [],
            reason: "must not flag a single-line call that already passes strategy:"
        ),
        ScannerCase(
            name: "flagsMultiLineCallMissingStrategy",
            source: """
            let conflicts = await podcastManager.refreshAndSync(
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager
            )
            """,
            expected: ["fixture:1"],
            reason: "shaped exactly like the twelve real call sites: the call token ends its own line and (if present) strategy: is 3-5 lines later"
        ),
        ScannerCase(
            name: "allowsMultiLineCallWithStrategy",
            source: """
            let conflicts = await podcastManager.refreshAndSync(
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager,
                strategy: strategy
            )
            """,
            expected: [],
            reason: "must not flag the correct multi-line form"
        ),
        ScannerCase(
            name: "allowsCallWithTrailingArgumentAfterStrategy",
            source: """
            _ = await podcastManager.refreshAndSync(
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager,
                strategy: backgroundSafeStrategy,
                isBackground: true
            )
            """,
            expected: [],
            reason: "mirrors BackgroundRefreshService.swift:169's real shape, where strategy: is not the last argument"
        ),
        ScannerCase(
            name: "reportsTheCallTokenLineNotTheClosingParenLine",
            source: """
            // line 1
            // line 2
            let conflicts = await podcastManager.refreshAndSync(
                playerManager: playerManager,
                downloadManager: downloadManager
            )
            """,
            expected: ["fixture:3"],
            reason: "the reported line must be where the call token is, not where the closing paren lands"
        ),
        ScannerCase(
            name: "doesNotCreditAnUnrelatedStrategyMentionAfterTheCall",
            source: """
            let conflicts = await podcastManager.refreshAndSync(
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager
            )
            playerManager.deliverConflicts(conflicts, strategy: strategy)
            """,
            expected: ["fixture:1"],
            reason: """
            a fixed N-lines-after window would see "strategy:" a couple of \
            lines below the closing paren and wrongly clear this call. The \
            real argument list ends at the call's own closing paren; \
            nothing past it counts, which is exactly the shape every real \
            call site has (a deliverConflicts(conflicts, strategy: \
            strategy) line right after the refreshAndSync call in every \
            view call site)
            """
        ),
        ScannerCase(
            name: "findsStrategyNoMatterHowManyLinesTheCallSpans",
            source: """
            let conflicts = await podcastManager.refreshAndSync(
                playerManager: playerManager,
                // a comment line
                // another comment line
                // another comment line
                // another comment line
                // another comment line
                // another comment line
                // another comment line
                downloadManager: downloadManager,
                settingsManager: settingsManager,
                strategy: strategy
            )
            """,
            expected: [],
            reason: """
            documents why this scanner walks balanced parens instead of a \
            fixed N-line window: a window tuned to the twelve real sites \
            (all <=5 lines) would need re-tuning the day a formatter — or \
            a future call site with more arguments — wraps one wider. \
            Balanced-paren matching has no such limit
            """
        ),
        ScannerCase(
            name: "ignoresCallTokenMentionedOnlyInAComment",
            source: """
            // podcastManager.refreshAndSync(playerManager: pm)
            let x = 1
            """,
            expected: [],
            reason: "a call token mentioned only in a line comment must not be flagged"
        ),
        ScannerCase(
            name: "ignoresDocCommentMentionWithEmptyParens",
            source: """
            /// Extracted from `refreshAndSync()` so all 3 orchestrators (Vault,
            /// gPodder, Pro) can call this shared logic.
            func helper() {}
            """,
            expected: [],
            reason: """
            the exact shape of PodcastManager.swift:1456/1552's doc \
            comments (/// Extracted from `refreshAndSync()` so ...) — a \
            real pattern in this codebase, not a hypothetical
            """
        ),
        ScannerCase(
            name: "matchesRegardlessOfReceiverVariableName",
            source: """
            let conflicts = await pm.refreshAndSync(
                playerManager: plm,
                downloadManager: dm,
                settingsManager: sm
            )
            """,
            expected: ["fixture:1"],
            reason: """
            HomeView.swift:127 calls through a locally-renamed pm rather \
            than podcastManager — the rule is about the callee name, not \
            what the receiver variable is called
            """
        ),
    ]

    func test_scannerCases() {
        for scannerCase in Self.scannerCases {
            XCTAssertEqual(
                Self.violationLines(in: scannerCase.source, file: "fixture"),
                scannerCase.expected,
                "[\(scannerCase.name)] \(scannerCase.reason)"
            )
        }
    }

    // MARK: - Invariant: every call site outside PodcastManager passes strategy:

    func test_everyRefreshAndSyncCallSitePassesStrategyExplicitly() throws {
        var violations: [String] = []
        for (name, contents) in try appSourceFiles(excluding: Self.declarationFile) {
            violations.append(contentsOf: Self.violationLines(in: contents, file: name))
        }
        XCTAssertEqual(violations, [], """
        refreshAndSync(...) called without an explicit strategy: — the \
        parameter defaults to .serverWins and silently overrides the \
        user's configured syncConflictStrategy, the user's source of truth \
        for conflict resolution:

          \(violations.sorted().joined(separator: "\n  "))

        Pass strategy: explicitly (typically the view/service's own \
        syncConflictStrategy-derived `strategy` binding).
        """)
    }

    // MARK: - Invariant: no call site spells its own strategy fallback

    // A `PlayerManager` with no `SettingsManager` wired answered `.serverWins` at four
    // call sites and `.ask` at a fifth, so the same missing setting silently adopted the server's
    // position in one path and raised a conflict in the next. The fallback is
    // `SettingsManager.defaultSyncConflictStrategy`, named once, and no file spells its own.
    // `SettingsManager.swift` is scanned like any other: the getter applies the constant to a missing
    // or unknown key, and a file-scope exemption would be an allowlist that hides a future spelling there.

    /// `syncConflictStrategy` followed by `??` and anything but the named default. Matched across
    /// whitespace and line breaks, so a fallback wrapped onto the next line is still found.
    private static let strategyFallbackPattern = try! NSRegularExpression(
        pattern: #"syncConflictStrategy\s*\?\?(?!\s*SettingsManager\.defaultSyncConflictStrategy)"#
    )

    /// One violation per `syncConflictStrategy ?? <anything but the named default>`, reported at the line
    /// where `syncConflictStrategy` is written. Comments are stripped first, as in `violationLines`.
    private static func strategyFallbackViolations(in source: String, file: String) -> [String] {
        let stripped = source.components(separatedBy: "\n").map(code(in:)).joined(separator: "\n")
        let range = NSRange(stripped.startIndex..., in: stripped)
        return strategyFallbackPattern.matches(in: stripped, range: range).compactMap { match in
            guard let matchRange = Range(match.range, in: stripped) else { return nil }
            let line = stripped[..<matchRange.lowerBound].filter { $0 == "\n" }.count + 1
            return "\(file):\(line)"
        }
    }

    private static let strategyFallbackCases: [ScannerCase] = [
        ScannerCase(
            name: "flagsAServerWinsFallback",
            source: "let strategy = settingsManager?.syncConflictStrategy ?? .serverWins",
            expected: ["fixture:1"],
            reason: "the four sites that once spelled `.serverWins`"
        ),
        ScannerCase(
            name: "flagsAnAskFallbackToo",
            source: "let strategy = settingsManager?.syncConflictStrategy ?? .ask",
            expected: ["fixture:1"],
            reason: "the fifth site answered .ask, which is today's default; it still has to name the constant, so a change of default moves every site together"
        ),
        ScannerCase(
            name: "flagsAFallbackWrappedOntoTheNextLine",
            source: """
            let strategy = settingsManager?.syncConflictStrategy
                ?? .deviceWins
            """,
            expected: ["fixture:1"],
            reason: "a line-by-line scan would miss a formatter's wrap"
        ),
        ScannerCase(
            name: "flagsAFallbackWithOtherSpacing",
            source: "let strategy = settingsManager?.syncConflictStrategy??.serverWins",
            expected: ["fixture:1"],
            reason: "the scan is about the tokens, not the spaces between them"
        ),
        ScannerCase(
            name: "allowsTheNamedDefault",
            source: "let strategy = settingsManager?.syncConflictStrategy ?? SettingsManager.defaultSyncConflictStrategy",
            expected: [],
            reason: "the one spelling every call site is meant to use"
        ),
        ScannerCase(
            name: "ignoresAFallbackMentionedOnlyInAComment",
            source: "// was settingsManager?.syncConflictStrategy ?? .serverWins\nlet x = 1",
            expected: [],
            reason: "prose about the old fallback is not a fallback"
        ),
        ScannerCase(
            name: "ignoresAReadWithNoFallback",
            source: "let strategy = settingsManager.syncConflictStrategy",
            expected: [],
            reason: "views hold a non-optional SettingsManager and have nothing to fall back from"
        ),
    ]

    func test_strategyFallbackScannerCases() {
        for scannerCase in Self.strategyFallbackCases {
            XCTAssertEqual(
                Self.strategyFallbackViolations(in: scannerCase.source, file: "fixture"),
                scannerCase.expected,
                "[\(scannerCase.name)] \(scannerCase.reason)"
            )
        }
    }

    func test_noCallSiteSpellsItsOwnStrategyFallback() throws {
        var violations: [String] = []
        for (name, contents) in try appSourceFiles() {
            violations.append(contentsOf: Self.strategyFallbackViolations(in: contents, file: name))
        }
        XCTAssertEqual(violations, [], """
        `syncConflictStrategy ?? <fallback>` spelled in the app sources — each spelling is a \
        place where an unwired SettingsManager can resolve a sync conflict differently from the next \
        call site. Use `SettingsManager.defaultSyncConflictStrategy`:

          \(violations.sorted().joined(separator: "\n  "))
        """)
    }
    // MARK: - The returned conflicts are delivered

    /// The call sites of `refreshAndSync(` in `code` that do not bind the result to a name and hand that name to
    /// `deliverConflicts(` afterwards. `refreshAndSync` is `@discardableResult`, so `_ = await …` and a bare
    /// `await …` compile and both drop the Ask conflicts. Returns one line number per offending call.
    static func undeliveredConflictCalls(in code: String) -> [Int] {
        let pattern = #"(?:\b(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*)?(?:try\s+)?await\s+[A-Za-z_.]*\brefreshAndSync\("#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = code as NSString
        var offenders: [Int] = []
        for match in regex.matches(in: code, range: NSRange(location: 0, length: ns.length)) {
            let line = ns.substring(to: match.range.location).components(separatedBy: "\n").count
            guard match.range(at: 1).location != NSNotFound else { offenders.append(line); continue }
            let name = ns.substring(with: match.range(at: 1))
            let rest = ns.substring(from: match.range.location + match.range.length)
            let delivered = rest.range(of: #"deliverConflicts\(\s*"# + name + #"\b"#, options: .regularExpression)
            // Delivered within the same statement group: before the next refreshAndSync call, if any.
            let nextCall = rest.range(of: "refreshAndSync(")
            if delivered == nil || (nextCall.map { $0.lowerBound < delivered!.lowerBound } ?? false) {
                offenders.append(line)
            }
        }
        return offenders
    }

    /// Under Ask, refreshAndSync only returns the conflicts; a caller that discards the result never shows the sheet.
    /// Every production file under YourPods/YourPods except the declaration's own.
    func test_noCallerDiscardsTheConflictsRefreshAndSyncReturns() throws {
        var offenders: [String] = []
        for file in try SourceScanning.swiftSources(under: ["YourPods/YourPods"])
        where !file.path.hasSuffix("/" + Self.declarationFile) {
            let code = file.text.components(separatedBy: "\n").map(Self.code(in:)).joined(separator: "\n")
            offenders += Self.undeliveredConflictCalls(in: code).map { "\(file.path):\($0)" }
        }
        XCTAssertEqual(offenders, [], "deliver the returned conflicts with playerManager.deliverConflicts(_:strategy:)")
    }

    /// The scanner itself, on the shapes that drop the conflicts and the one that does not.
    func test_undeliveredConflictScanner_table() {
        let rows: [(code: String, offends: Bool)] = [
            ("_ = await pm.refreshAndSync(a: 1)", true),
            ("await pm.refreshAndSync(a: 1)\nfoo()", true),
            ("let c = await pm.refreshAndSync(a: 1)\nfoo()", true),
            ("let c = await pm.refreshAndSync(a: 1)\nplm.deliverConflicts(c, strategy: s)", false),
            ("let c = await refreshAndSync(a: 1)\nplayerManager.deliverConflicts(c, strategy: s)", false),
        ]
        for row in rows {
            XCTAssertEqual(!Self.undeliveredConflictCalls(in: row.code).isEmpty, row.offends, row.code)
        }
    }
}
