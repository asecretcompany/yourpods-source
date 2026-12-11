import XCTest

/// Guards against reaching SwiftData symbols through a transitive import.
///
/// A file that writes `@Environment(\.modelContext)` without `import SwiftData`
/// still compiles today: Swift name lookup considers every module loaded into
/// the module being compiled, and 13 other files in the app target do import
/// SwiftData, so the type is visible to files that never asked for it.
///
/// Swift 6.4 (Xcode 27) forecasts the end of that loophole. It emits, per site:
///
///     warning: cannot use class 'ModelContext' in a property declaration
///     member of a type not marked '@_implementationOnly'; 'SwiftData' was
///     not imported by this file
///
/// It is only a warning under the `SWIFT_VERSION: "5.10"` language mode this
/// project builds in — `** TEST BUILD SUCCEEDED **`, 0 errors — which is
/// exactly why a guard is worth having: nothing goes red, so the pattern can
/// spread silently until a language-mode bump turns every site into an error
/// at once. Adding the missing `import SwiftData` is the whole fix; it changes
/// no behavior.
///
/// Scope: `YourPods/YourPods` (the shipping app target) AND `YourPodsTests`.
/// Both are Swift modules subject to the same lookup rule, and scanning only
/// the app root would make the test root a silent allowlist — the failure mode
/// this repo has already been bitten by, where an unscanned directory hid a
/// real finding through ten reviews. The test root is clean at the time of
/// writing (the compiler confirms it: zero warnings of this class in any
/// `YourPodsTests` file), so including it costs nothing today and catches the
/// next one.
final class SwiftDataImportGuardTests: XCTestCase {

    // MARK: - Scanner
    //
    // Extracted into static functions so the real file scan and the scanner
    // self-checks exercise the same decision logic. A test that re-derives its
    // own copy of "what counts as a violation" can drift from the real scanner
    // and keep passing while the real one rots.

    /// Symbols that only SwiftData vends. Each one, used in code, obliges the
    /// file to `import SwiftData`.
    ///
    /// Deliberately excluded:
    /// - Bare `modelContext` (lowercase, unqualified). It is the name of a
    ///   local, a parameter, and a SwiftUI view modifier argument
    ///   (`.modelContext(modelContext)`) all over this codebase; matching it
    ///   would flag identifiers rather than SwiftData usage. The key-path form
    ///   `\.modelContext` below is unambiguous — that key path resolves into
    ///   SwiftData's `EnvironmentValues` extension and nothing else, and it is
    ///   the exact shape the compiler flagged in all nine real sites.
    /// - `Schema(`. SwiftData vends a `Schema` type, but "schema" is a common
    ///   word in this repo's sync layer, and `ModelContainer` already covers
    ///   every container-construction site a `Schema(` would accompany.
    static let swiftDataMarkers = [
        "\\.modelContext",
        "@Query",
        "@Model",
        "ModelContext",
        "ModelContainer",
        "FetchDescriptor",
        "PersistentModel",
        "PersistentIdentifier",
    ]

    /// Blanks `//` line comments, nestable `/* */` block comments, and the
    /// *contents* of string literals — replacing each stripped character with a
    /// space and preserving every newline, so line numbers computed from the
    /// result still line up with the original file.
    ///
    /// Comments must go because a marker named in prose is not a use: five app
    /// files and all six initial test-root candidates mention `ModelContext` or
    /// `FetchDescriptor` only to explain a rule, and a comment-blind scan calls
    /// every one of them a violation.
    ///
    /// String literals must go for the same reason, one level less obvious:
    /// `RawSaveGuardTests.swift` holds the literal `"ModelContext+SafeSave.swift"`
    /// in an allowlist, and that file does not import SwiftData. A stripper that
    /// handled only comments would flag it — a category error, not a real hit.
    /// A SwiftData *type* never appears inside a string literal.
    ///
    /// Known limitation, the same tradeoff class `AVAssetSyncAccessGuardTests`
    /// and `BareLiteralCatalogGuardTests` already accept for their own scanners:
    /// multi-line (`"""`) and raw (`#"`) string delimiters are not modelled, so
    /// a marker inside one is blanked only incidentally by the plain-`"` walk,
    /// and a stray escape can desync that walk in either direction — a missed
    /// violation or a flagged literal. Neither root contains such a literal
    /// today (checked, not assumed: zero `"""` and zero `#"` in the one file
    /// this scanner initially mis-flagged), so the gap is currently theoretical.
    static func stripCommentsAndStringLiterals(_ source: String) -> String {
        let chars = Array(source)
        var out = [Character]()
        out.reserveCapacity(chars.count)
        var i = 0
        var inString = false
        var blockDepth = 0

        while i < chars.count {
            let c = chars[i]

            if blockDepth > 0 {
                if c == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                    blockDepth += 1
                    out.append(" "); out.append(" ")
                    i += 2
                    continue
                }
                if c == "*", i + 1 < chars.count, chars[i + 1] == "/" {
                    blockDepth -= 1
                    out.append(" "); out.append(" ")
                    i += 2
                    continue
                }
                out.append(c == "\n" ? "\n" : " ")
                i += 1
                continue
            }

            if inString {
                // Blank the contents; keep the delimiter so the walk stays
                // legible, and honour backslash escapes so a `\"` inside a
                // literal does not look like its end.
                if c == "\\", i + 1 < chars.count {
                    out.append(" "); out.append(" ")
                    i += 2
                    continue
                }
                if c == "\"" {
                    inString = false
                    out.append(c)
                } else {
                    out.append(c == "\n" ? "\n" : " ")
                }
                i += 1
                continue
            }

            if c == "\"" {
                inString = true
                out.append(c)
                i += 1
                continue
            }
            if c == "/", i + 1 < chars.count, chars[i + 1] == "/" {
                out.append(" "); out.append(" ")
                i += 2
                while i < chars.count, chars[i] != "\n" {
                    out.append(" ")
                    i += 1
                }
                continue
            }
            if c == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                blockDepth = 1
                out.append(" "); out.append(" ")
                i += 2
                continue
            }
            out.append(c)
            i += 1
        }
        return String(out)
    }

    /// True iff `source` imports SwiftData directly. Checked against the
    /// comment-stripped text so a commented-out import does not count, and by
    /// substring so attributed forms (`@preconcurrency import SwiftData`) do.
    static func declaresSwiftDataImport(_ source: String) -> Bool {
        stripCommentsAndStringLiterals(source).contains("import SwiftData")
    }

    /// True iff `marker` occurs in `line` as a whole identifier rather than as
    /// a fragment of a longer one.
    ///
    /// Substring matching is not enough, and this is not hypothetical: the
    /// first run of this guard flagged
    /// `EpisodeDetailSheetEnvironmentParityTests.swift:147`, whose only sin is
    /// declaring `func test_everyPresentationSite_injectsModelContext()`.
    /// `injectsModelContext` ends in the marker `ModelContext`, so a bare
    /// `line.contains(marker)` demanded an import that file has no reason to
    /// carry. The compiler emits nothing there, correctly — it is an
    /// identifier that merely reads like the type. That file also holds
    /// `withModelContext`, `withoutModelContext`, and `injectsModelContext`.
    ///
    /// A match counts only when the characters immediately before and after it
    /// are both non-identifier characters. Markers carrying their own leading
    /// sigil (`\.modelContext`, `@Query`, `@Model`) satisfy the leading side
    /// through the sigil itself.
    static func containsAsWholeIdentifier(_ marker: String, in line: String) -> Bool {
        let chars = Array(line)
        let markerChars = Array(marker)
        guard !markerChars.isEmpty, chars.count >= markerChars.count else { return false }

        func isIdentifierCharacter(_ character: Character) -> Bool {
            character.isLetter || character.isNumber || character == "_"
        }

        for start in 0...(chars.count - markerChars.count) {
            var matched = true
            for offset in 0..<markerChars.count where chars[start + offset] != markerChars[offset] {
                matched = false
                break
            }
            guard matched else { continue }

            if start > 0, isIdentifierCharacter(chars[start - 1]) { continue }
            let afterIndex = start + markerChars.count
            if afterIndex < chars.count, isIdentifierCharacter(chars[afterIndex]) { continue }
            return true
        }
        return false
    }

    /// A struct rather than a tuple so it is `Equatable` — `XCTAssertEqual` on
    /// an array of bare tuples does not compile.
    struct Violation: Equatable {
        let line: Int
        let marker: String
    }

    /// Every SwiftData marker used in `source`'s real code, 1-indexed to match
    /// how Xcode reports line numbers. Empty when the file imports SwiftData.
    static func violations(in source: String) -> [Violation] {
        guard !declaresSwiftDataImport(source) else { return [] }
        return stripCommentsAndStringLiterals(source)
            .components(separatedBy: .newlines)
            .enumerated()
            .flatMap { index, line in
                swiftDataMarkers
                    .filter { containsAsWholeIdentifier($0, in: line) }
                    .map { Violation(line: index + 1, marker: $0) }
            }
    }

    // MARK: - Invariant: real app + test sources

    /// This file's own name — excluded from the scan. It embeds every marker as
    /// a string-literal fixture for the self-checks below, and while
    /// `stripCommentsAndStringLiterals` blanks those, the marker list itself is
    /// real code. Scanning it would be a category error.
    static let excludedFileName = "SwiftDataImportGuardTests.swift"

    /// Roots to scan, each paired with a sanity floor for its `.swift` file
    /// count — set well below the real count and well above "a few", so a
    /// scanner silently misrooted to one leaf folder cannot pass by finding a
    /// handful of files instead of zero. Real counts when written: 226 under
    /// `YourPods/YourPods`, 434 under `YourPodsTests`.
    func sourceRoots() -> [(root: URL, floor: Int)] {
        var repoRoot = URL(fileURLWithPath: #filePath)   // …/YourPodsTests/ThisFile.swift
        repoRoot.deleteLastPathComponent()               // …/YourPodsTests
        repoRoot.deleteLastPathComponent()               // repo root
        return [
            (repoRoot.appendingPathComponent("YourPods/YourPods"), 100),
            (repoRoot.appendingPathComponent("YourPodsTests"), 200),
        ]
    }

    func test_everyFileUsingSwiftDataImportsIt() throws {
        var offenders: [String] = []

        for (root, floor) in sourceRoots() {
            let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL }
                .filter { $0.pathExtension == "swift" && $0.lastPathComponent != Self.excludedFileName } ?? []

            XCTAssertFalse(files.isEmpty, "source scan found no files under \(root.path) — sourceRoots() is wrong")
            XCTAssertGreaterThan(files.count, floor,
                "found only \(files.count) .swift files under \(root.path) — implausibly low, sourceRoots() is likely misrooted")

            for file in files {
                guard let contents = try? String(contentsOf: file, encoding: .utf8) else { continue }
                if let first = Self.violations(in: contents).first {
                    offenders.append("\(root.lastPathComponent)/\(file.lastPathComponent):\(first.line): uses \(first.marker)")
                }
            }
        }

        XCTAssertTrue(offenders.isEmpty, """
            SwiftData symbols reached through a transitive import. These compile \
            today only because other files in the same module import SwiftData; \
            Swift 6.4 already warns on every site, and a language-mode bump turns \
            them into errors. Add `import SwiftData` to each file below.

            \(offenders.joined(separator: "\n"))
            """)
    }

    // MARK: - Scanner self-checks (prove the detector can fail)
    //
    // "A guard that cannot fail is not evidence." Table-driven over the real
    // `violations(in:)` the scan above calls, not a re-expressed copy.

    private struct ScannerCase {
        let name: String
        let source: String
        let expectViolation: Bool
    }

    private static let scannerCases: [ScannerCase] = [
        ScannerCase(name: "the real shape from all nine sites, no import",
                    source: """
                    import SwiftUI
                    struct V: View {
                        @Environment(\\.modelContext) private var modelContext
                        var body: some View { EmptyView() }
                    }
                    """,
                    expectViolation: true),
        ScannerCase(name: "same shape, import present",
                    source: """
                    import SwiftUI
                    import SwiftData
                    struct V: View {
                        @Environment(\\.modelContext) private var modelContext
                        var body: some View { EmptyView() }
                    }
                    """,
                    expectViolation: false),
        ScannerCase(name: "marker only in a doc comment (EpisodeDetailSheetEnvironmentParityTests shape)",
                    source: """
                    import SwiftUI
                    /// `EpisodeDetailSheet` never declares `@Environment(\\.modelContext)`, so
                    /// any descendant gaining a `@Query` needs a ModelContainer.
                    let ok = 1
                    """,
                    expectViolation: false),
        ScannerCase(name: "marker only in a block comment",
                    source: """
                    import SwiftUI
                    /* All saves route through ModelContext.safeSave() */
                    let ok = 1
                    """,
                    expectViolation: false),
        ScannerCase(name: "marker only in a string literal (RawSaveGuardTests allowlist shape)",
                    source: """
                    import XCTest
                    let allowed: Set<String> = ["ModelContext+SafeSave.swift", "StoreHealthProbe.swift"]
                    """,
                    expectViolation: false),
        ScannerCase(name: "commented-out import does not satisfy the requirement",
                    source: """
                    import SwiftUI
                    // import SwiftData
                    let c: ModelContainer? = nil
                    """,
                    expectViolation: true),
        ScannerCase(name: "@Query without the import",
                    source: """
                    import SwiftUI
                    struct V: View {
                        @Query private var episodes: [Episode]
                        var body: some View { EmptyView() }
                    }
                    """,
                    expectViolation: true),
        ScannerCase(name: "attributed import counts",
                    source: """
                    import SwiftUI
                    @preconcurrency import SwiftData
                    let c: ModelContainer? = nil
                    """,
                    expectViolation: false),
        ScannerCase(name: "identifier merely ending in a marker is not a use (real: EpisodeDetailSheetEnvironmentParityTests)",
                    source: """
                    import XCTest
                    final class T: XCTestCase {
                        func test_everyPresentationSite_injectsModelContext() throws {}
                        private static func injectsModelContext(_ chain: String) -> Bool {
                            chain.contains(".modelContext(modelContext)")
                        }
                        func test_reportsAChainThatOmitsIt() {
                            let withoutModelContext = "EpisodeDetailSheet(episode: e)"
                            let withModelContext = withoutModelContext + ".modelContext(modelContext)"
                            XCTAssertTrue(Self.injectsModelContext(withModelContext))
                        }
                    }
                    """,
                    expectViolation: false),
        ScannerCase(name: "a file naming none of the markers is clean",
                    source: """
                    import SwiftUI
                    struct V: View { var body: some View { EmptyView() } }
                    """,
                    expectViolation: false),
    ]

    func test_scannerCases() {
        for scannerCase in Self.scannerCases {
            XCTAssertEqual(!Self.violations(in: scannerCase.source).isEmpty,
                           scannerCase.expectViolation,
                           "case: \(scannerCase.name)")
        }
    }

    func test_violationLineNumbersSurviveCommentStripping() {
        let source = """
        import SwiftUI
        /*
        multi
        line
        */
        @Environment(\\.modelContext) private var modelContext
        """
        XCTAssertEqual(Self.violations(in: source).map(\.line), [6],
                       "violation must be reported on its real line, not shifted by the stripped comment")
    }

    func test_excludedFileNameMatchesThisFile() {
        XCTAssertEqual(URL(fileURLWithPath: #filePath).lastPathComponent, Self.excludedFileName,
                       "this file was renamed — update excludedFileName or the scan will flag its own fixtures")
    }
}
