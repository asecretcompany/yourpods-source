// YourPodsTests/UltraGuardTests.swift
import os
import XCTest
@testable import YourPods

/// The first guards of YourPods Ultra. Ultra ships dark behind the session `ultra`
/// flag, so what these pin is absence: no Ultra symbol on a hot path, no new reader of the Pro 402, no
/// request to an Ultra route and no tab, row or environment read while the flag is off, and no
/// unfollow call from anywhere but `UltraStore.setFollowing` (and the Ultra-only facade's forward of it).
///
/// The source scans share one file-private scanner, `UltraSourceScan`, in the repo's convention (each guard
/// file carries its own; `YourPodsTests/Support` holds none). It masks comments and string literals BEFORE
/// it counts braces or matches a token, and it attributes every hit to its enclosing function or computed
/// property, because a guard that allowlists a file, or a function name, lets everything else in it through
/// (guard allowlists must be construct-scoped). Every class has positive controls: planted source
/// the scanner must flag, so none of them can pass by finding nothing.

// MARK: - The scanner

/// One production source file: its repo-relative path and its text.
private struct ScannedFile {
    let path: String
    let source: String
}

private enum UltraSourceScan {

    /// Every Swift tree that ships (the roots `UnsafeConcurrencyJustificationGuardTests` scans), `Mac/` included.
    static let productionRoots = ["YourPods/YourPods", "YourPodsWidgets", "YourPodsWatch", "YourPodsComplication"]

    /// The scanned file naming the app root: the one place `UltraStore` is built and seeded into the environment.
    static let appRoot = "YourPods/YourPods/YourPodsApp.swift"

    /// Where a hit sits: its file and the function or computed property around it
    /// (`<type>` outside any function, `<file>` at file scope).
    struct Site: Hashable, CustomStringConvertible {
        let file: String
        let construct: String
        var description: String { "\(file) -> \(construct)" }
    }

    enum ScanError: Error { case cannotEnumerate(String) }

    static var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    static func productionFiles() throws -> [ScannedFile] {
        let repo = repoRoot
        var files: [ScannedFile] = []
        for root in productionRoots {
            guard let walker = FileManager.default.enumerator(
                at: repo.appendingPathComponent(root), includingPropertiesForKeys: nil) else {
                throw ScanError.cannotEnumerate(root)
            }
            for case let url as URL in walker where url.pathExtension == "swift" {
                let relative = url.path.replacingOccurrences(of: repo.path + "/", with: "")
                files.append(ScannedFile(path: relative, source: try String(contentsOf: url, encoding: .utf8)))
            }
        }
        return files.sorted { $0.path < $1.path }
    }

    /// `source` as code only, one entry per source line (index = line number - 1). `//` and `/* */`
    /// comments and literal string text are blanked; executable string interpolations remain code.
    /// Comments and literals are walked together: a quote inside a comment cannot hide adjacent code,
    /// and a comment delimiter inside a literal cannot open a comment. Swift block comments may nest.
    static func codeLines(of source: String) -> [String] {
        enum Region {
            case literal(closer: [Character], escape: [Character])
            case interpolation(depth: Int)
        }
        let chars = Array(source)
        var out = [Character]()
        out.reserveCapacity(chars.count)
        var index = 0
        var blockDepth = 0
        var regions: [Region] = []

        func matches(_ token: [Character]) -> Bool {
            index + token.count <= chars.count && chars[index..<(index + token.count)].elementsEqual(token)
        }

        // Preserve newlines and columns so every offender retains its original source location.
        func mask(_ count: Int) {
            let end = min(index + count, chars.count)
            while index < end {
                out.append(chars[index] == "\n" ? "\n" : " ")
                index += 1
            }
        }

        while index < chars.count {
            if blockDepth > 0 {
                if matches(["/", "*"]) { blockDepth += 1; mask(2) }
                else if matches(["*", "/"]) { blockDepth -= 1; mask(2) }
                else { mask(1) }
                continue
            }
            if case let .literal(closer, escape)? = regions.last {
                if matches(escape), index + escape.count < chars.count,
                   chars[index + escape.count] == "(" {
                    mask(escape.count)
                    out.append("(")
                    index += 1
                    regions.append(.interpolation(depth: 1))
                }
                else if matches(escape) { mask(escape.count + 1) }
                else if matches(closer) { mask(closer.count); regions.removeLast() }
                else { mask(1) }
                continue
            }
            if matches(["/", "/"]) {
                while index < chars.count, chars[index] != "\n" { mask(1) }
                continue
            }
            if matches(["/", "*"]) { blockDepth = 1; mask(2); continue }

            // Plain, raw and multiline literals use the same walk with their own closing/escape tokens.
            var quote = index
            while quote < chars.count, chars[quote] == "#" { quote += 1 }
            if quote < chars.count, chars[quote] == "\"" {
                let hashes = quote - index
                let isMultiline = quote + 2 < chars.count
                    && chars[quote...quote + 2].elementsEqual(["\"", "\"", "\""])
                let quotes = isMultiline ? 3 : 1
                regions.append(.literal(
                    closer: Array(repeating: "\"", count: quotes) + Array(repeating: "#", count: hashes),
                    escape: ["\\"] + Array(repeating: "#", count: hashes)))
                mask(hashes + quotes)
                continue
            }
            // Nested calls and strings may occur inside interpolation; only its matching ')' returns
            // to the surrounding literal. Comments were already masked above, so they cannot close it.
            if case let .interpolation(depth)? = regions.last {
                if chars[index] == "(" {
                    regions[regions.count - 1] = .interpolation(depth: depth + 1)
                } else if chars[index] == ")" {
                    if depth == 1 { regions.removeLast() }
                    else { regions[regions.count - 1] = .interpolation(depth: depth - 1) }
                }
            }
            out.append(chars[index])
            index += 1
        }
        return String(out).components(separatedBy: "\n")
    }

    static func functionName(declaredOn line: String) -> String? {
        line.firstMatch(of: /(?:^|\s)func\s+([A-Za-z_][A-Za-z0-9_]*)/).map { String($0.1) }
    }

    /// `var name: Type {`: a computed property opener. A stored property (`var x = …`) has no `{` after its type.
    static func computedPropertyName(declaredOn line: String) -> String? {
        line.firstMatch(of: /(?:^|\s)var\s+([A-Za-z_][A-Za-z0-9_]*)\s*:[^=]*\{\s*$/).map { String($0.1) }
    }

    static func isTypeDeclaration(_ line: String) -> Bool {
        line.firstMatch(of: /^\s*(?:@\w+(?:\([^)]*\))?\s+|(?:final|public|open|internal|private|fileprivate|indirect)\s+)*(?:class|struct|enum|extension|actor|protocol)\s/) != nil
    }

    private static func indent(of line: String) -> Int { line.prefix { $0 == " " }.count }

    /// The function or computed property around code line `index`, found by climbing the indentation
    /// chain (a `) async {` that closes a multi-line parameter list sits at its `func` line's indent, so the
    /// climb lets that line's own indent through once).
    static func construct(ofLine index: Int, in code: [String]) -> String {
        var limit = indent(of: code[index])
        for i in stride(from: index - 1, through: 0, by: -1) {
            let line = code[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, indent(of: line) < limit else { continue }
            if let name = functionName(declaredOn: line) ?? computedPropertyName(declaredOn: line) { return name }
            if isTypeDeclaration(line) { return "<type>" }
            limit = trimmed.hasPrefix(")") ? indent(of: line) + 1 : indent(of: line)
        }
        return "<file>"
    }

    /// The first `func <name>(` / `func <name><` in `code`, from its declaration line through its closing
    /// brace. Braces inside a parameter list are skipped, and `code` is already masked, so a `}` in a string or
    /// a comment cannot end the body early.
    static func functionBody(named name: String, in code: [String]) -> (lines: ClosedRange<Int>, text: String)? {
        let declaration = "(^|\\s)func\\s+" + NSRegularExpression.escapedPattern(for: name) + "\\s*[(<]"
        guard let start = code.firstIndex(where: { $0.range(of: declaration, options: .regularExpression) != nil }) else {
            return nil
        }
        var parens = 0
        var depth = 0
        var opened = false
        for index in start..<code.count {
            for character in code[index] {
                switch character {
                case "(": parens += 1
                case ")": parens -= 1
                case "{" where parens <= 0: depth += 1; opened = true
                case "}" where parens <= 0 && opened: depth -= 1
                default: break
                }
            }
            if opened, depth == 0 { return (start...index, code[start...index].joined(separator: "\n")) }
        }
        return nil
    }

    /// Every code line matching `pattern` (an ICU regex), keyed by where it sits; the values are 1-based line
    /// numbers. Files whose raw text holds none of the `prefilter` words are skipped unmasked.
    static func hits(of pattern: String, containing prefilter: [String], in files: [ScannedFile]) -> [Site: [Int]] {
        var out: [Site: [Int]] = [:]
        for file in files where prefilter.contains(where: file.source.contains) {
            let code = codeLines(of: file.source)
            for (index, line) in code.enumerated() where line.range(of: pattern, options: .regularExpression) != nil {
                out[Site(file: file.path, construct: construct(ofLine: index, in: code)), default: []].append(index + 1)
            }
        }
        return out
    }

    /// Both directions of an expected-versus-found table, one line per difference.
    static func differences(found: [Site: Int], expected: [Site: Int]) -> [String] {
        Set(found.keys).union(expected.keys)
            .sorted { $0.description < $1.description }
            .compactMap { site in
                let f = found[site, default: 0]
                let e = expected[site, default: 0]
                return f == e ? nil : "\(site): found \(f), expected \(e)"
            }
    }

    // MARK: Class-specific scans

    /// An Ultra symbol: any identifier holding "ultra" in any case, except SwiftUI's `.ultraThinMaterial` family.
    static let ultraSymbol = "(?i)ultra(?!thin|thick)"

    /// The 1-based lines of `function`'s body (declaration through closing brace) that name an Ultra symbol,
    /// and the body's masked text; nil when the function is not in `source`.
    static func hotPathScan(function name: String, in source: String) -> (offenders: [Int], body: String)? {
        let code = codeLines(of: source)
        guard let body = functionBody(named: name, in: code) else { return nil }
        let offenders = body.lines
            .filter { code[$0].range(of: ultraSymbol, options: .regularExpression) != nil }
            .map { $0 + 1 }
        return (offenders, body.text)
    }

    /// Every reader of `YourPodsProError.isSubscriptionRequired`, as (file, construct) -> count. The
    /// `var isSubscriptionRequired` declaration is not a reader.
    static func subscriptionRequiredReaders(in files: [ScannedFile]) -> [Site: Int] {
        hits(of: #"(?<!var )\bisSubscriptionRequired\b"#, containing: ["isSubscriptionRequired"], in: files)
            .mapValues(\.count)
    }

    /// The files declaring `var isSubscriptionRequired`.
    static func subscriptionRequiredDeclarations(in files: [ScannedFile]) -> [String] {
        hits(of: #"\bvar\s+isSubscriptionRequired\b"#, containing: ["isSubscriptionRequired"], in: files)
            .keys.map(\.file).sorted()
    }

    /// Where the two Ultra 402 cases are declared or pattern-matched: `.ultraRequired`, `.ultraCreditsExhausted`
    /// or `case ultraRequired` / `case ultraCreditsExhausted`. `SyncErrorCopy.ultraRequired` (the sentence)
    /// is a different symbol and is not a match.
    static func ultraErrorCaseSites(in files: [ScannedFile]) -> Set<Site> {
        let pattern = #"(?<!SyncErrorCopy)\.(?:ultraRequired|ultraCreditsExhausted)\b|\bcase\s+(?:ultraRequired|ultraCreditsExhausted)\b"#
        return Set(hits(of: pattern, containing: ["ultraRequired", "ultraCreditsExhausted"], in: files).keys)
    }

    /// Where `.unfollow(` is called (a `func unfollow(` declaration has no dot and is not a call).
    static func unfollowCallSites(in files: [ScannedFile]) -> [Site: Int] {
        hits(of: #"\.unfollow\s*\("#, containing: [".unfollow"], in: files).mapValues(\.count)
    }

    /// The vote book's owed writers (`UltraVoteBook`: each stamps the vote, marks it pending and fires `onWrite`), each
    /// with the call shape it is matched by: dotted (`votes.cast(`) or bare (from inside the book); a `func` declaration is not a call.
    /// `clear` is a common name, so only its one-unlabelled-argument shape is the book's (`votes.clear(target)`, or a call whose
    /// argument starts on the next line): `clear()`, `clear(owner:…)` and `clear(a, b)` belong to other types.
    static let voteWriterCalls: [String: String] = [
        "chooseUp": #"(?<!func\s)\bchooseUp\s*\("#,
        "setReason": #"(?<!func\s)\bsetReason\s*\("#,
        "cast": #"(?<!func\s)\bcast\s*\("#,
        "clear": #"(?<!func\s)\bclear\s*\(\s*(?:[A-Za-z_][A-Za-z0-9_.]*\s*\)|$)"#,
    ]

    /// A writer firing the book's `onWrite`: what makes a write owed to the server.
    static let voteWriteFired = #"\bonWrite\?\(\)"#

    /// Where each vote writer is called, per writer, as (file, construct) -> count.
    static func voteWriteSites(in files: [ScannedFile]) -> [String: [Site: Int]] {
        voteWriterCalls.reduce(into: [:]) { out, writer in
            out[writer.key] = hits(of: writer.value, containing: [writer.key], in: files).mapValues(\.count)
        }
    }

    /// Where Ultra's transcript and chapters files are requested, as (file, construct) -> count: every call of
    /// `fetchUltraChapters` (a call or an unapplied reference such as `loader: ChapterService.shared.fetchUltraChapters`; the
    /// `func fetchUltraChapters(` declaration is neither; comments and string literals are masked) and every `immutable: true`, the loader
    /// argument that only Ultra's reader passes (Ultra's JSON never changes at its address).
    static func ultraFileFetchSites(in files: [ScannedFile]) -> [Site: Int] {
        let chapters = hits(of: #"(?<!func\s)\bfetchUltraChapters\b"#, containing: ["fetchUltraChapters"], in: files)
        let transcript = hits(of: #"immutable:\s*true"#, containing: ["immutable"], in: files)
        return chapters.mapValues(\.count).merging(transcript.mapValues(\.count), uniquingKeysWith: +)
    }

    /// The only fragments in which the app root may name `ultraStore` (it builds the store, so it must): its
    /// `@State` property, the iOS scene-phase calls (a `switch newPhase`), the launch seed that opens the root `.task`
    /// (the scheduler is told the phase the scene connects in, before the handler reports a transition), and the
    /// environment seed. The root is exempt per construct, not per file:
    /// any other line there that names `ultraStore` is a violation. The chapter coordinator is handed the store as
    /// `chapterCoord.setUltraProvider(ultra)` through the root's `ultra` local, so it adds no `ultraStore` form here, and
    /// `ChapterCoordinator.swift` itself must not name `ultraStore` (it holds an `UltraChapterSourceProviding`).
    static let appRootForms = [
        #"@State\s+private\s+var\s+ultraStore\s*:\s*UltraStore\b"#,
        #"\bultraStore\.scheduler\.setForeground\(\s*(?:true|false)\s*\)"#,
        #"\bultraStore\.scheduler\.setForeground\(\s*scenePhase\s*==\s*\.active\s*\)"#,
        #"\.environment\(\s*\\\.ultraStore\s*,\s*ultraStore\s*\)"#,
    ]

    /// The ways `file` gets at the Ultra store that the dark gate forbids, one sentence each.
    /// - Anywhere: `@Environment(UltraStore.self)` (a required environment object traps in a Mac sheet window),
    ///   `@Environment(<anything but \.ultraStore>) var ultraStore`, and `.environment(ultraStore)` (the
    ///   object form; the seed is `.environment(\.ultraStore, ultraStore)`). The run player is held the same way, by the
    ///   optional key `\.ultraRun`: `@Environment(UltraRunPlayer.self)` traps in a sheet window just as the store's does, and
    ///   `.environment(ultraRun)` is the object form.
    /// - In the app root: `ultraStore` only in the `appRootForms`.
    /// - Outside `State/Ultra/`, `Views/Ultra/UltraEnvironment.swift` and the app root: a file that names
    ///   `ultraStore` must read it with `@Environment(\.ultraStore)`, and must not declare or receive it as
    ///   a typed value or a labelled argument (`ultraStore:`).
    static func environmentViolations(in file: ScannedFile) -> [String] {
        guard ["ultraStore", "UltraStore", "UltraMomentPlayer", "UltraRunPlayer", "ultraRun"].contains(where: file.source.contains)
        else { return [] }
        let text = codeLines(of: file.source).joined(separator: "\n")
        var out: [String] = []
        if text.firstMatch(of: /@Environment\(\s*(?:UltraStore|UltraMomentPlayer|UltraRunPlayer)\.self\s*\)/) != nil {
            out.append("reads @Environment(UltraStore.self), (UltraMomentPlayer.self) or (UltraRunPlayer.self): a required environment object")
        }
        for match in text.matches(of: /@Environment\(\s*([^)]*?)\s*\)\s*(?:(?:private|fileprivate)\s+)?var\s+ultraStore\b/)
        where String(match.1) != #"\.ultraStore"# {
            out.append("declares `ultraStore` from @Environment(\(match.1)), not @Environment(\\.ultraStore)")
        }
        if text.firstMatch(of: /\.environment\(\s*ultraStore\s*\)/) != nil {
            out.append("injects the store as an object with .environment(ultraStore); seed it as .environment(\\.ultraStore, ultraStore)")
        }
        if text.firstMatch(of: /\.environment\(\s*ultraRun\s*\)/) != nil {
            out.append("injects the run player as an object with .environment(ultraRun); seed it as .environment(\\.ultraRun, ultraRun)")
        }
        if file.path == appRoot {
            for (index, line) in codeLines(of: file.source).enumerated() {
                let rest = appRootForms.reduce(line) { $0.replacingOccurrences(of: $1, with: "", options: .regularExpression) }
                if rest.range(of: #"\bultraStore\b"#, options: .regularExpression) != nil {
                    out.append("line \(index + 1) names `ultraStore` outside the app root's allowed forms: \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        let isStoreCode = file.path.hasPrefix("YourPods/YourPods/State/Ultra/")
            || file.path == "YourPods/YourPods/Views/Ultra/UltraEnvironment.swift"
        if !isStoreCode, file.path != appRoot, text.firstMatch(of: /\bultraStore\b/) != nil {
            if text.firstMatch(of: /@Environment\(\s*\\\.ultraStore\s*\)/) == nil {
                out.append("names `ultraStore` without @Environment(\\.ultraStore)")
            }
            if text.firstMatch(of: /\bultraStore\s*:/) != nil {
                out.append("declares or receives `ultraStore` as a typed value or labelled argument")
            }
        }
        return out
    }

    /// The argument of every `RenderContext(ultra: …)` in `file`, whitespace-normalised.
    static func renderContextArguments(in file: ScannedFile) -> [String] {
        guard file.source.contains("RenderContext(") else { return [] }
        let text = codeLines(of: file.source).joined(separator: " ")
        return text.matches(of: /RenderContext\(\s*ultra:\s*([^)]*)\)/)
            .map { String($0.1).split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    }
}

// MARK: - 1. No Ultra symbol on a hot path

/// `AudioManager.handlePlayerTick`, `ChapterCoordinator.updatePosition`, and the stats segment open and
/// close run while audio plays, several times a second. Nothing Ultra runs inside them.
/// One level only: callees are not followed, so a change that routes an Ultra call through a helper they
/// call needs its own review.
final class UltraHotPathGuardTests: XCTestCase {

    /// `anchor` is a token that must appear in the extracted body, so a scanner that drifted onto the wrong
    /// block fails instead of passing by finding nothing.
    static let hotPaths: [(file: String, function: String, anchor: String)] = [
        ("YourPods/YourPods/Audio/AudioManager.swift", "handlePlayerTick", "recordObservedPlaybackTime"),
        ("YourPods/YourPods/State/ChapterCoordinator.swift", "updatePosition", "setCurrentIndex"),
        ("YourPods/YourPods/State/PlayerManager.swift", "beginSegment", "segmentStartPosition"),
        ("YourPods/YourPods/State/PlayerManager.swift", "closeAndRecordSegment", "statsBuffer"),
    ]

    func test_noUltraSymbol_insideTheHotPathBodies() throws {
        let files = try UltraSourceScan.productionFiles()
        var offenders: [String] = []
        for entry in Self.hotPaths {
            guard let file = files.first(where: { $0.path == entry.file }) else {
                XCTFail("\(entry.file) is not under the production roots, so this guard is misrooted")
                continue
            }
            guard let scan = UltraSourceScan.hotPathScan(function: entry.function, in: file.source) else {
                XCTFail("\(entry.function) not found in \(entry.file): this guard is pinned to a name that no longer exists, so it can no longer fail. Re-point it.")
                continue
            }
            XCTAssertTrue(scan.body.contains(entry.anchor),
                          "the body found for \(entry.function) lacks `\(entry.anchor)`: the scanner is looking at the wrong block")
            offenders += scan.offenders.map { "\(entry.file):\($0) (\(entry.function))" }
        }
        XCTAssertEqual(offenders, [], "an Ultra symbol sits inside a hot path. These run while audio plays; Ultra work belongs on the scheduler's own task")
    }

    // MARK: Positive controls

    func test_scanner_findsAnUltraSymbolInsideAFunctionBodyAndNowhereElse() throws {
        let rows: [(name: String, source: String, offenders: [Int]?)] = [
            ("a symbol in the body", "func tick() {\n    let s = ultraStore\n}\n", [2]),
            ("a lowercase prefix", "func tick() {\n    ultraScheduler?.kick()\n}\n", [2]),
            ("an uppercase type", "func tick() {\n    _ = UltraMomentPlayer.self\n}\n", [2]),
            ("a trailing-word symbol", "func tick() {\n    if session.isUltra { }\n}\n", [2]),
            ("only the offending lines", "func tick() {\n    a()\n    ultraStore?.x()\n    b()\n    ultraStore?.y()\n}\n", [3, 5]),
            ("a neighbour is not the body", "func other() {\n    ultraStore?.x()\n}\nfunc tick() {\n    a()\n}\n", []),
            ("a material is not a symbol", "func tick() {\n    view.background(.ultraThinMaterial)\n}\n", []),
            ("a comment is not a symbol", "func tick() {\n    // ultraStore\n    /// UltraStore\n    a()\n}\n", []),
            ("a string is not a symbol", "func tick() {\n    log(\"ultra tick\")\n}\n", []),
            ("a brace in a string does not end the body", "func tick() {\n    let s = \"}\"\n    ultraStore?.x()\n}\n", [3]),
            ("a same-line block comment does not end the body", "func tick() {\n    /* } */\n    ultraStore?.x()\n}\n", [3]),
            ("an inline block comment does not end the body", "func tick() {\n    a() /* } */; b()\n    ultraStore?.x()\n}\n", [3]),
            ("nested block comments stay masked until the outer close", "func tick() {\n    /* outer\n       /* inner */\n       } ultraStore\n    */\n    ultraStore?.x()\n}\n", [6]),
            ("code after a block comment close is retained", "func tick() {\n    /* comment\n       ignored\n    */ ultraStore?.x()\n}\n", [4]),
            ("a quote inside a comment does not hide adjacent code", "func tick() {\n    /* \" */ ultraStore?.x(); log(\"done\")\n}\n", [2]),
            ("a block comment is not a symbol", "func tick() {\n    a() /* ultraStore */; b()\n}\n", []),
            ("comment delimiters in a string do not hide code", "func tick() {\n    log(\"/*\")\n    ultraStore?.x()\n}\n", [3]),
            ("comment delimiters in a raw string do not hide code", "func tick() {\n    log(#\"/* \\\" }\"#)\n    ultraStore?.x()\n}\n", [3]),
            ("comment delimiters in a multiline string do not hide code", "func tick() {\n    let s = \"\"\"\n    /* } ultraStore\n    \"\"\"\n    ultraStore?.x()\n}\n", [5]),
            ("an interpolated symbol is executable code", "func tick() {\n    log(\"\\(ultraStore?.isEnabled ?? false)\")\n}\n", [2]),
            ("a raw-string interpolation is executable code", "func tick() {\n    log(#\"\\#(ultraStore)\"#)\n}\n", [2]),
            ("nested strings can interpolate executable code", "func tick() {\n    log(\"\\(label(\"\\(ultraStore)\"))\")\n}\n", [2]),
            ("a comment inside interpolation cannot close it early", "func tick() {\n    log(\"\\( /* ) } */ ultraStore)\")\n}\n", [2]),
            ("nested parentheses keep interpolation open", "func tick() {\n    log(\"\\(value((1 + 2), ultraStore))\")\n}\n", [2]),
            ("multiline raw strings can interpolate executable code", "func tick() {\n    let s = #\"\"\"\n    \\#(ultraStore)\n    \"\"\"#\n}\n", [3]),
            ("an escaped interpolation marker remains literal text", "func tick() {\n    log(\"\\\\(ultraStore)\")\n}\n", []),
            ("a raw string needs its hash to interpolate", "func tick() {\n    log(#\"\\(ultraStore)\"#)\n}\n", []),
            ("a comment in interpolation is not executable code", "func tick() {\n    log(\"\\( /* ultraStore */ value)\")\n}\n", []),
            ("a closure default in the signature does not end the body", "func tick(done: () -> Void = {}) {\n    ultraStore?.x()\n}\n", [2]),
            ("a missing function", "func other() {\n}\n", nil),
        ]
        for row in rows {
            let scan = UltraSourceScan.hotPathScan(function: "tick", in: row.source)
            XCTAssertEqual(scan?.offenders, row.offenders, row.name)
        }
    }

    func test_scanner_doesNotMistakeBeginSegmentSessionForBeginSegment() throws {
        let source = "func beginSegmentSession() {\n    ultraStore?.x()\n}\nfunc beginSegment() {\n    a()\n}\n"
        XCTAssertEqual(UltraSourceScan.hotPathScan(function: "beginSegment", in: source)?.offenders, [])
    }
}

// MARK: - 2. The Pro 402 readers, and where the Ultra 402 cases live

/// Ten functions hold the 14 `isSubscriptionRequired` reader sites, four of them two each, so the
/// allowlist counts per (file, enclosing function) and compares the whole table in both directions: a new
/// reader in an allowed function raises its count, a deleted one lowers it, and either fails. The two Ultra
/// 402 cases are matched only in the constructs listed below, per construct as well as per file.
final class UltraSubscriptionRequiredAllowlistGuardTests: XCTestCase {

    private typealias Site = UltraSourceScan.Site

    private static let proSync = "YourPods/YourPods/Services/Sync/ProSyncOrchestrator.swift"
    private static let playerManager = "YourPods/YourPods/State/PlayerManager.swift"
    private static let podcastManager = "YourPods/YourPods/State/PodcastManager.swift"
    private static let actionSync = "YourPods/YourPods/Services/Sync/EpisodeActionSyncService.swift"
    private static let proClient = "YourPods/YourPods/Networking/YourPodsProClient.swift"
    private static let ultraStore = "YourPods/YourPods/State/Ultra/UltraStore.swift"
    private static let playedOutbox = "YourPods/YourPods/State/Ultra/UltraPlayedOutbox.swift"

    /// After the 26.10 playlist removal: 13 reader sites in 9 functions; the Ultra done-mark outbox adds one, deliberately: a Pro 402 on `POST /ultra/clips/played` means Pro has lapsed, so nothing the phone sends
    /// can land and the queued mark is dropped (not retried at every sync). It reads only the Pro 402, never an Ultra one.
    /// Translations: a Pro 402 on the pull or the push means the account is not Pro; the records wait,
    /// as notes do.
    /// Groups: the read before the push (a device's first full read, or the read that
    /// folds a genre folder made here) is a third reader in `syncGroupsPushThenPull`; a Pro 402 there means the account is not
    /// Pro, exactly as on the push and the pull.
    private static let expectedReaders: [Site: Int] = [
        Site(file: proSync, construct: "syncSettings"): 2,
        Site(file: proSync, construct: "reconcileGlobalProfileSettings"): 2,
        Site(file: proSync, construct: "syncPlaybackChain"): 1,
        Site(file: proSync, construct: "syncAnnotations"): 1,
        Site(file: proSync, construct: "pullAnnotationPages"): 1,
        Site(file: proSync, construct: "pullTranslationPages"): 1,
        Site(file: proSync, construct: "pushTranslationBatch"): 1,
        Site(file: playerManager, construct: "syncQueueWithServer"): 1,
        Site(file: podcastManager, construct: "setFavoriteFromUser"): 1,
        Site(file: podcastManager, construct: "syncGroupsPushThenPull"): 3,
        Site(file: actionSync, construct: "drainPendingFavorites"): 2,
        Site(file: playedOutbox, construct: "isTerminal"): 1,
    ]

    /// The only constructs that declare or pattern-match `.ultraRequired` / `.ultraCreditsExhausted`.
    /// `<type>` is the enum body itself (the two `case` declarations). In `UltraStore`, `handle` interprets a
    /// failure; `serverAnswered` only asks whether the server saw the call, to decide whether the
    /// scheduler should catch up, and interprets nothing.
    private static let ultraCaseHomes: [String: Set<String>] = [
        proClient: ["<type>", "userMessage", "discriminant", "validateResponse"],
        ultraStore: ["handle", "serverAnswered"],
    ]

    // MARK: The repo

    func test_isSubscriptionRequired_isReadAtExactlyTheRemainingSitesOfSpecSection2_5() throws {
        let found = UltraSourceScan.subscriptionRequiredReaders(in: try UltraSourceScan.productionFiles())
        XCTAssertEqual(UltraSourceScan.differences(found: found, expected: Self.expectedReaders), [],
                       "isSubscriptionRequired is read somewhere the allowlist does not name, or no longer where it did. Only the Pro 402 may enter these arms: a new reader must be deliberate, so add it here with the reason, never widen the scan")
    }

    func test_isSubscriptionRequired_isDeclaredOnceInTheProClient() throws {
        XCTAssertEqual(UltraSourceScan.subscriptionRequiredDeclarations(in: try UltraSourceScan.productionFiles()),
                       [Self.proClient])
    }

    func test_theTable_countsSeventeenSitesInTwelveFunctions() {
        XCTAssertEqual(Self.expectedReaders.values.reduce(0, +), 17)
        XCTAssertEqual(Self.expectedReaders.count, 12)
    }

    /// A scan that never opened `Mac/` or most of the app would pass by finding nothing.
    func test_theScan_coversTheWholeProductionTree() throws {
        let paths = try UltraSourceScan.productionFiles().map(\.path)
        XCTAssertGreaterThan(paths.count, 150, "implausibly few production files: the scanner is misrooted")
        XCTAssertTrue(paths.contains { $0.hasPrefix("YourPods/YourPods/Mac/") }, "Mac/ is not scanned")
        XCTAssertTrue(paths.contains { $0.hasPrefix("YourPodsWatch/") }, "the Watch target is not scanned")
        XCTAssertTrue(paths.contains(Self.proClient), "the Pro client is not scanned")
    }

    func test_theUltra402Cases_areMatchedOnlyWhereSpecSection2_4PutsThem() throws {
        let sites = UltraSourceScan.ultraErrorCaseSites(in: try UltraSourceScan.productionFiles())
        let unexpected = sites
            .filter { !(Self.ultraCaseHomes[$0.file]?.contains($0.construct) ?? false) }
            .map(\.description).sorted()
        XCTAssertEqual(unexpected, [],
                       ".ultraRequired / .ultraCreditsExhausted are matched outside their allowed constructs. Only UltraStore.handle interprets an Ultra failure; every other site keeps catching isSubscriptionRequired and must never see these")
        for file in Self.ultraCaseHomes.keys.sorted() {
            XCTAssertTrue(sites.contains { $0.file == file }, "\(file) no longer matches an Ultra 402 case: the scan or the allowlist is stale")
        }
    }

    // MARK: Positive controls (planted source the scanner must flag)

    private func planted(_ path: String, _ source: String) -> [ScannedFile] { [ScannedFile(path: path, source: source)] }

    private static let multiLineReader = """
    struct ProSyncOrchestrator {
        func syncSettings(
            settingsManager: SettingsManager,
            podcastManager: PodcastManager
        ) async {
            do {
                try await push()
            } catch let error as YourPodsProError where error.isSubscriptionRequired {
                return
            }
            if let again = try? await pull(), again.isSubscriptionRequired { return }
        }
    }
    """

    func test_scanner_attributesAReaderToItsEnclosingFunction_acrossAMultiLineSignature() {
        let found = UltraSourceScan.subscriptionRequiredReaders(in: planted(Self.proSync, Self.multiLineReader))
        XCTAssertEqual(found, [Site(file: Self.proSync, construct: "syncSettings"): 2])
    }

    func test_scanner_failsAnExtraReaderInAnAllowedFunction_aNewReaderElsewhere_andAMissingOne() {
        let expected = [Site(file: Self.proSync, construct: "syncSettings"): 3]
        // 2 found, 3 expected: a reader was removed.
        XCTAssertEqual(UltraSourceScan.differences(
            found: UltraSourceScan.subscriptionRequiredReaders(in: planted(Self.proSync, Self.multiLineReader)),
            expected: expected).count, 1)
        // 2 found, 1 expected: a reader was added to an allowed function.
        XCTAssertEqual(UltraSourceScan.differences(
            found: UltraSourceScan.subscriptionRequiredReaders(in: planted(Self.proSync, Self.multiLineReader)),
            expected: [Site(file: Self.proSync, construct: "syncSettings"): 1]).count, 1)
        // A reader in a function the table does not name.
        let rogue = "struct V {\n    func loadAnything() async {\n        if e.isSubscriptionRequired { return }\n    }\n}\n"
        XCTAssertEqual(UltraSourceScan.differences(
            found: UltraSourceScan.subscriptionRequiredReaders(in: planted("YourPods/YourPods/Views/Rogue.swift", rogue)),
            expected: [:]),
                       ["YourPods/YourPods/Views/Rogue.swift -> loadAnything: found 1, expected 0"])
        // The same function name in another file is another site.
        XCTAssertEqual(UltraSourceScan.differences(
            found: UltraSourceScan.subscriptionRequiredReaders(in: planted("YourPods/YourPods/Views/Rogue.swift", Self.multiLineReader)),
            expected: [Site(file: Self.proSync, construct: "syncSettings"): 2]).count, 2)
    }

    func test_scanner_ignoresTheDeclarationCommentsAndStrings_butCountsTheDeclarationOnce() {
        let source = """
        enum YourPodsProError {
            /// Convenience: true when this error is a 402. Read as `error.isSubscriptionRequired`.
            var isSubscriptionRequired: Bool {
                if case .subscriptionRequired = self { return true }
                return false
            }
        }
        func note() {
            // error.isSubscriptionRequired
            log("isSubscriptionRequired")
        }
        """
        let files = planted(Self.proClient, source)
        XCTAssertEqual(UltraSourceScan.subscriptionRequiredReaders(in: files), [:])
        XCTAssertEqual(UltraSourceScan.subscriptionRequiredDeclarations(in: files), [Self.proClient])
    }

    func test_scanner_findsTheUltraCasesByConstruct_andSkipsTheSentence() {
        let source = """
        enum YourPodsProError: Error {
            case ultraRequired(PaymentRequiredInfo)
            case ultraCreditsExhausted(UltraCreditsRefusal)
            var userMessage: String {
                switch self {
                case .ultraRequired: return SyncErrorCopy.ultraRequired
                case .ultraCreditsExhausted: return SyncErrorCopy.ultraAllowance
                }
            }
        }
        func rogue(_ error: YourPodsProError) {
            if case .ultraRequired = error { return }
        }
        func prose() {
            // case .ultraRequired
            let s = SyncErrorCopy.ultraRequired
        }
        """
        XCTAssertEqual(UltraSourceScan.ultraErrorCaseSites(in: planted(Self.proClient, source)), [
            Site(file: Self.proClient, construct: "<type>"),
            Site(file: Self.proClient, construct: "userMessage"),
            Site(file: Self.proClient, construct: "rogue"),
        ])
    }
}

// MARK: - 3. Unfollow is reachable only from setFollowing, the facade's forward of it, and the Ultra-only unfollow outbox

/// `DELETE /ultra/follows` ends a follow on the server. Under a YourPods profile the *app* must not send it when a podcast is
/// unsubscribed (the server's own library rule ends the follow then), so nothing may call
/// `UltraAPI.unfollow(feedUrl:)` except `UltraStore.setFollowing`, which the follow control reaches and the library does not. The
/// Ultra-only facade (`UltraAccountClient`) forwards that same call to the client it wraps. In Ultra-only mode the server cannot see
/// the library, so `UltraUnfollowOutbox.drain` ends a follow after a removal event, only for a feed the
/// server's own follows list names.
final class UltraUnfollowScopeGuardTests: XCTestCase {

    private typealias Site = UltraSourceScan.Site

    private static let store = "YourPods/YourPods/State/Ultra/UltraStore.swift"
    private static let facade = "YourPods/YourPods/Networking/UltraAccountClient.swift"
    private static let outbox = "YourPods/YourPods/State/Ultra/UltraUnfollowOutbox.swift"

    /// The named sites: `UltraStore.setFollowing` (the listener's own toggle), `UltraAccountClient.unfollow`, the Ultra-only
    /// facade's forward to the client it wraps, which is the same call reaching the wire, not a new site, and
    /// `UltraUnfollowOutbox.drain`, the Ultra-only mode's removal events.
    func test_unfollow_isCalledOnlyAtTheThreeNamedSites() throws {
        let found = UltraSourceScan.unfollowCallSites(in: try UltraSourceScan.productionFiles())
        XCTAssertEqual(UltraSourceScan.differences(found: found, expected: [
            Site(file: Self.store, construct: "setFollowing"): 1,
            Site(file: Self.facade, construct: "unfollow"): 1,
            Site(file: Self.outbox, construct: "drain"): 1,
        ]), [], "unfollow must be called only from UltraStore.setFollowing, the facade's forward and the unfollow outbox's drain: no other unsubscribe path may end a follow")
    }

    func test_scanner_flagsAnUnfollowCallOutsideSetFollowing() {
        let source = """
        actor Fake: UltraAPI {
            func unfollow(feedUrl: String) async throws -> Bool { true }
        }
        final class UltraStore {
            func setFollowing(feedUrl: String, on: Bool) async {
                _ = try? await api.unfollow(feedUrl: feedUrl)
            }
            func removeSubscription(_ url: String) async {
                _ = try? await api.unfollow(feedUrl: url)
                // api.unfollow(feedUrl: url)
                let s = ".unfollow("
            }
        }
        """
        XCTAssertEqual(UltraSourceScan.unfollowCallSites(in: [ScannedFile(path: Self.store, source: source)]), [
            Site(file: Self.store, construct: "setFollowing"): 1,
            Site(file: Self.store, construct: "removeSubscription"): 1,
        ])
    }
}

// MARK: - 4. The dark gate

/// With the flag off nothing Ultra exists on a surface: no tab, no editor row, and no way for a view to hold
/// the store except through the optional environment key. The source scans pin how the store is reached; the
/// pure assertions pin that `NavLayout` and the tab bar editor draw nothing with `ultra: false`.
///
/// Interpretation recorded for the spec's "every file that names `ultraStore` reads it as `\.ultraStore`":
/// the app root necessarily names the store (it builds it, wires its hooks and seeds the key), so the rule
/// applies to every other file outside `State/Ultra/` and `Views/Ultra/UltraEnvironment.swift`: if it names
/// `ultraStore` it reads `@Environment(\.ultraStore)`, never a typed property, argument or object injection.
@MainActor
final class UltraDarkGuardTests: XCTestCase {

    private static let contentView = "YourPods/YourPods/Views/ContentView.swift"

    private func file(_ path: String) throws -> ScannedFile {
        try XCTUnwrap(try UltraSourceScan.productionFiles().first { $0.path == path }, "\(path) is not scanned")
    }

    private func squeezed(_ file: ScannedFile) -> String {
        UltraSourceScan.codeLines(of: file.source).joined().filter { !$0.isWhitespace }
    }

    // MARK: The scans

    func test_noFileReachesTheStoreOtherThanThroughTheOptionalEnvironmentKey() throws {
        let files = try UltraSourceScan.productionFiles()
        let problems = files.flatMap { file in
            UltraSourceScan.environmentViolations(in: file).map { "\(file.path): \($0)" }
        }
        XCTAssertEqual(problems, [], "a view must read the store as @Environment(\\.ultraStore), an optional, so a missing key hides Ultra instead of trapping a Mac sheet window")
        let naming = files.filter { $0.source.contains("ultraStore") }.map(\.path)
        XCTAssertTrue(naming.contains(Self.contentView), "ContentView no longer names ultraStore: the scan or the nav entry moved")
        XCTAssertTrue(naming.contains(UltraSourceScan.appRoot), "the app root no longer names ultraStore: the store is not wired")
    }

    func test_theAppRoot_seedsTheKeyedStore() throws {
        XCTAssertTrue(squeezed(try file(UltraSourceScan.appRoot)).contains(".environment(\\.ultraStore,ultraStore)"),
                      "YourPodsApp must seed .environment(\\.ultraStore, ultraStore): without the seed every Ultra read is nil and Ultra never draws")
    }

    /// The done-mark outbox sends nothing while Ultra is off, and the flag reaches it as an `isEnabled` closure.
    /// A default for that parameter would let a construction leave it out and send with the flag off, so the initializer
    /// declares none and every construction in the shipped code passes it.
    func test_theDoneMarkOutbox_cannotBeBuiltWithoutTheFlag_inAnyProductionFile() throws {
        let outbox = try file("YourPods/YourPods/State/Ultra/UltraPlayedOutbox.swift")
        let declaration = squeezed(outbox)
        XCTAssertTrue(declaration.contains("isEnabled:@escaping()->Bool){"), "the initializer must declare isEnabled as its last parameter")
        XCTAssertFalse(declaration.contains("isEnabled:@escaping()->Bool="), "isEnabled must have no default value")
        var constructions = 0
        var missing: [String] = []
        for file in try UltraSourceScan.productionFiles() {
            let found = Self.outboxConstructions(in: file)
            constructions += found.count
            missing += found.filter { !$0.contains("isEnabled:") }.map { "\(file.path): UltraPlayedOutbox(\($0))" }
        }
        XCTAssertGreaterThanOrEqual(constructions, 1, "the scan found no UltraPlayedOutbox( construction: the app root is not wiring it, or the scan stopped matching")
        XCTAssertEqual(missing, [], "an UltraPlayedOutbox is built without its isEnabled closure")
    }

    /// The vote outbox sends nothing while Ultra is off, and the flag reaches it the same way: an `isEnabled` closure that
    /// is the initializer's last parameter and has no default, passed by every construction in the shipped code.
    func test_theVoteOutbox_cannotBeBuiltWithoutTheFlag_inAnyProductionFile() throws {
        let outbox = try file("YourPods/YourPods/State/Ultra/UltraVoteOutbox.swift")
        let declaration = squeezed(outbox)
        XCTAssertTrue(declaration.contains("isEnabled:@escaping()->Bool){"), "the UltraVoteOutbox initializer must declare isEnabled as its last parameter")
        XCTAssertFalse(declaration.contains("isEnabled:@escaping()->Bool="), "the UltraVoteOutbox isEnabled must have no default value")
        var constructions = 0
        var missing: [String] = []
        for file in try UltraSourceScan.productionFiles() {
            let found = Self.outboxConstructions(in: file, named: "UltraVoteOutbox(")
            constructions += found.count
            missing += found.filter { !$0.contains("isEnabled:") }.map { "\(file.path): UltraVoteOutbox(\($0))" }
        }
        XCTAssertGreaterThanOrEqual(constructions, 1, "the scan found no UltraVoteOutbox( construction: the app root is not wiring it, or the scan stopped matching")
        XCTAssertEqual(missing, [], "an UltraVoteOutbox is built without its isEnabled closure")
    }

    /// The unfollow outbox sends nothing while Ultra is off (the same gate as its done-mark and vote twins): an `isEnabled`
    /// closure that is the initializer's last parameter and has no default, passed by every construction in the shipped code.
    func test_theUnfollowOutbox_cannotBeBuiltWithoutTheFlag_inAnyProductionFile() throws {
        let outbox = try file("YourPods/YourPods/State/Ultra/UltraUnfollowOutbox.swift")
        let declaration = squeezed(outbox)
        XCTAssertTrue(declaration.contains("isEnabled:@escaping()->Bool){"), "the UltraUnfollowOutbox initializer must declare isEnabled as its last parameter")
        XCTAssertFalse(declaration.contains("isEnabled:@escaping()->Bool="), "the UltraUnfollowOutbox isEnabled must have no default value")
        var constructions = 0
        var missing: [String] = []
        for file in try UltraSourceScan.productionFiles() {
            let found = Self.outboxConstructions(in: file, named: "UltraUnfollowOutbox(")
            constructions += found.count
            missing += found.filter { !$0.contains("isEnabled:") }.map { "\(file.path): UltraUnfollowOutbox(\($0))" }
        }
        XCTAssertGreaterThanOrEqual(constructions, 1, "the scan found no UltraUnfollowOutbox( construction: the app root is not wiring it, or the scan stopped matching")
        XCTAssertEqual(missing, [], "an UltraUnfollowOutbox is built without its isEnabled closure")
    }

    /// The argument text of every `named` construction in `file` (the done-mark outbox's by default), comments and string literals masked.
    private static func outboxConstructions(in file: ScannedFile, named name: String = "UltraPlayedOutbox(") -> [String] {
        let text = Array(UltraSourceScan.codeLines(of: file.source).joined(separator: "\n"))
        let needle = Array(name)
        var found: [String] = []
        var index = 0
        while index + needle.count <= text.count {
            guard text[index..<(index + needle.count)].elementsEqual(needle) else { index += 1; continue }
            var depth = 1
            var end = index + needle.count
            while end < text.count, depth > 0 {
                if text[end] == "(" { depth += 1 } else if text[end] == ")" { depth -= 1 }
                end += 1
            }
            found.append(String(text[(index + needle.count)..<max(index + needle.count, end - 1)]))
            index = end
        }
        return found
    }

    func test_scanner_findsAnOutboxBuiltWithoutTheFlag_andOneBuiltWithIt() {
        func missing(_ source: String) -> Int {
            Self.outboxConstructions(in: ScannedFile(path: "YourPods/YourPods/Some.swift", source: source))
                .filter { !$0.contains("isEnabled:") }.count
        }
        XCTAssertEqual(missing("let o = UltraPlayedOutbox(defaults: .standard, account: { nil })"), 1)
        XCTAssertEqual(missing("let o = UltraPlayedOutbox(defaults: .standard, account: { f() }, isEnabled: { g() })"), 0)
        XCTAssertEqual(missing("// UltraPlayedOutbox(defaults: .standard)\nlet s = \"UltraPlayedOutbox(x)\""), 0, "a comment and a string are not constructions")
        XCTAssertEqual(missing("final class UltraPlayedOutbox { init(defaults: D) {} }"), 0, "the declaration is not a construction")
    }

    func test_everyRenderContext_comesFromTheStoresFlag_exceptTheColdSeed() throws {
        var offenders: [String] = []
        var constructions = 0
        for file in try UltraSourceScan.productionFiles() {
            for argument in UltraSourceScan.renderContextArguments(in: file) {
                constructions += 1
                let fromTheFlag = argument == "ultraStore?.isEnabled ?? false"
                let coldSeed = argument == "false" && file.path == UltraSourceScan.appRoot
                if !fromTheFlag && !coldSeed { offenders.append("\(file.path): RenderContext(ultra: \(argument))") }
            }
        }
        XCTAssertGreaterThanOrEqual(constructions, 2, "the scan found almost no RenderContext: it has stopped matching")
        XCTAssertEqual(offenders, [], "a RenderContext must be built from ultraStore?.isEnabled; only the app's cold-launch seed may pass false")
    }

    func test_contentView_buildsItsContextFromTheStoresFlag_andRepublishesWhenItFlips() throws {
        let text = squeezed(try file(Self.contentView))
        XCTAssertTrue(text.contains("NavLayout.RenderContext(ultra:ultraStore?.isEnabled??false)"),
                      "ContentView must build its RenderContext from ultraStore?.isEnabled")
        XCTAssertTrue(text.contains(".onChange(of:ultraStore?.isEnabled)"),
                      "ContentView must republish its tabs when ultraStore?.isEnabled flips")
    }

    // MARK: The episode sheet

    private static let episodeSheet = "YourPods/YourPods/Views/EpisodeDetailSheet.swift"

    /// The only constructs of `EpisodeDetailSheet` that may name an Ultra symbol (`ultra…`/`Ultra…`). The sheet is the one
    /// production file that both draws results and starts Ultra reads, so the set is closed: a new construct that names Ultra
    /// is added here deliberately, with its flag check.
    private static let sheetUltraConstructs: Set<String> = [
        "<type>",                 // `@Environment(\.ultraStore) private var ultraStore`
        "body",                   // the two keyed `.task(id:)` modifiers
        "ultraSubject", "ultraResults", "resultsOrDescription", "ultraTaskKey", "ultraRetryKey",
        "loadUltraResults", "rereadWhileRetrying",
        "ultraUnlockCard", "ultraCardFeed",   // the unlock card's slot (enabled and connected) and the feed value it is told
        "ultraShowcaseCard",      // the free example card's slot: drawn only for a showcase podcast, and it sends nothing
        // Ultra's chapters: the key of their keyed task, their load, the shown list, the tracking helper that
        // alone reads the store's source state, and the Chapters row, which joins only to read the `@State` list of them.
        "ultraChaptersKey", "ultraChapters", "ultraShownChapters", "trackChapterSourceInputs", "chaptersTranscriptSection",
        // The seen record's registration: the open branch asks `isEnabled` before it calls the store
        // (`registrationViolations`); the close branch is exempt on purpose.
        "registerUltraSheet",
        // Translate: both read Ultra's results only through `ultraResults(for:)`, which checks the flag first, and
        // `ultraShownChapters(for:)`, which reads the tracked inputs; they send nothing.
        "translationTaskKey", "loadTranslation",
    ]

    /// The constructs that send an Ultra read.
    private static let sheetSendingConstructs = ["loadUltraResults", "rereadWhileRetrying"]

    /// The gate a read construct of the sheet may check (showcase podcasts): the flag, or `showsResults(for:)`, which is the flag
    /// or the podcast being a showcase podcast. Only the read constructs take it: the sending check, `ultraResults`, the chapter constructs,
    /// the measured length and the chapters fetch. The unlock card and the seen record's registration keep `\bisEnabled\b`.
    private static let readGate = #"\b(?:isEnabled|showsResults)\b"#

    /// The masked code lines of `file`, grouped by the function or computed property around them.
    private static func sheetConstructs(in file: ScannedFile) -> [String: [String]] {
        let code = UltraSourceScan.codeLines(of: file.source)
        var constructs: [String: [String]] = [:]
        for (index, line) in code.enumerated() {
            constructs[UltraSourceScan.construct(ofLine: index, in: code), default: []].append(line)
        }
        return constructs
    }

    /// Where `file` (the episode sheet) breaks the dark gate, one sentence each: a construct outside the closed set names Ultra;
    /// a sending construct asks the store before it has checked `isEnabled`; the results are built anywhere but behind
    /// `ultraResults(for:)`, which itself checks the flag before it reads the store.
    private static func sheetViolations(in file: ScannedFile) -> [String] {
        let constructs = sheetConstructs(in: file)
        var out: [String] = []
        for (name, lines) in constructs.sorted(by: { $0.key < $1.key })
        where lines.contains(where: { $0.range(of: UltraSourceScan.ultraSymbol, options: .regularExpression) != nil })
            && !sheetUltraConstructs.contains(name) {
            out.append("`\(name)` names Ultra but is not one of the sheet's flag-gated constructs")
        }
        // A one-line computed property or a stored property sits at the type's level, and so does the header line of every
        // construct, so the type level is held to its one form: the header lines of the allowed constructs are skipped.
        for line in constructs["<type>"] ?? []
        where line.range(of: UltraSourceScan.ultraSymbol, options: .regularExpression) != nil
            && UltraSourceScan.functionName(declaredOn: line) == nil
            && UltraSourceScan.computedPropertyName(declaredOn: line) == nil
            && line.range(of: #"^\s*@Environment\(\\\.ultraStore\)\s+private\s+var\s+ultraStore\b"#, options: .regularExpression) == nil
            && line.range(of: Self.chapterListForm, options: .regularExpression) == nil {
            out.append("the type level names Ultra outside the `@Environment(\\.ultraStore)` read and the Ultra chapter list: \(line.trimmingCharacters(in: .whitespaces))")
        }
        func firstIndex(_ pattern: String, in lines: [String]) -> Int? {
            lines.firstIndex { $0.range(of: pattern, options: .regularExpression) != nil }
        }
        for name in sheetSendingConstructs {
            guard let lines = constructs[name] else { out.append("`\(name)` is missing"); continue }
            guard let send = firstIndex(#"\.(loadFeed|loadEpisode)\("#, in: lines) else {
                out.append("`\(name)` sends nothing: the guard scans nothing")
                continue
            }
            guard let gate = firstIndex(Self.readGate, in: lines), gate < send else {
                out.append("`\(name)` asks the store before it checks isEnabled")
                continue
            }
        }
        // No other construct (the body above all) may call an Ultra sender, through the optional or not: a call in a view body
        // would run for every listener, on every update, with no flag in front of it.
        let sender = #"\bultra\w*\??\.(load\w*|unlock|setFollowing|refresh|follow|unfollow|play|press|pause|resume|stop|keepListening|seek\w*)\b|\bstore\??\.(load\w*|unlock|setFollowing|refresh)\b"#
        for (name, lines) in constructs.sorted(by: { $0.key < $1.key }) where !sheetSendingConstructs.contains(name) {
            if let line = lines.first(where: { $0.range(of: sender, options: .regularExpression) != nil }) {
                out.append("`\(name)` calls an Ultra sender outside the two flag-gated constructs: \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        if let lines = constructs["ultraResults"] {
            if let read = firstIndex(#"\.episode\(for"#, in: lines) {
                let gated = firstIndex(Self.readGate, in: lines).map { $0 <= read } ?? false
                if !gated { out.append("`ultraResults` reads the store's episodes before it checks isEnabled") }
            } else {
                out.append("`ultraResults` no longer reads the store: the scan has nothing to check")
            }
        } else {
            out.append("`ultraResults` is missing")
        }
        // The unlock card is built in its slot only, and only after the flag and connectivity are checked (offline, the
        // card draws nothing). The slot sends nothing: the sender scan above covers it, as it covers every construct but two.
        let cardBuilders = constructs.filter { $0.value.contains { $0.contains("UltraUnlockCard(") } }.keys.sorted()
        if cardBuilders != ["ultraUnlockCard"] {
            out.append("UltraUnlockCard is built in \(cardBuilders), not only in `ultraUnlockCard`")
        } else if let lines = constructs["ultraUnlockCard"] {
            let build = firstIndex(#"UltraUnlockCard\("#, in: lines)
            let enabled = firstIndex(#"\bisEnabled\b"#, in: lines)
            let online = firstIndex(#"\bisConnected\b"#, in: lines)
            if let build, let enabled, let online, max(enabled, online) < build {
                // gated
            } else {
                out.append("`ultraUnlockCard` builds the card before it has checked isEnabled and isConnected")
            }
        }
        // The free example card (a showcase podcast's) is built in its slot only, and only after the podcast is checked against
        // the session's list. It is drawn for every account, so it is not behind the flag, and the slot sends nothing: the sender scan
        // above covers it. A sheet with no such construct is not flagged here (the real sheet's presence is pinned by the test that
        // scans it), so the clean sheets of the older rows stay clean.
        let showcaseBuilders = constructs.filter { $0.value.contains { $0.contains("UltraShowcaseCard(") } }.keys.sorted()
        if !showcaseBuilders.isEmpty {
            if showcaseBuilders != ["ultraShowcaseCard"] {
                out.append("UltraShowcaseCard is built in \(showcaseBuilders), not only in `ultraShowcaseCard`")
            } else if let lines = constructs["ultraShowcaseCard"] {
                let build = firstIndex(#"UltraShowcaseCard\("#, in: lines)
                let listed = firstIndex(#"\bisShowcase\("#, in: lines)
                if let build, let listed, listed < build {
                    // gated
                } else {
                    out.append("`ultraShowcaseCard` builds the card before it has checked isShowcase")
                }
            }
        }
        let builders = constructs.filter { $0.value.contains { $0.contains("UltraEpisodeResultsView(") } }.keys.sorted()
        if builders != ["resultsOrDescription"] {
            out.append("UltraEpisodeResultsView is built in \(builders), not only in `resultsOrDescription`")
        } else if let lines = constructs["resultsOrDescription"] {
            let build = firstIndex(#"UltraEpisodeResultsView\("#, in: lines)
            let ask = firstIndex(#"\bultraResults\(for"#, in: lines)
            let askedFirst = build.flatMap { built in ask.map { $0 < built } } ?? false
            if !askedFirst { out.append("`resultsOrDescription` builds the results without asking `ultraResults(for:)` first") }
        }
        out += chapterViolations(constructs)
        out += registrationViolations(constructs)
        return out
    }

    // MARK: The sheet's registration with the seen record

    /// The constructs that write the seen record's open-sheet state. They are not senders (they call neither `loadFeed` nor
    /// `loadEpisode`), so the sending check does not see them and this rule does.
    private static let sheetStoreWriteConstructs = ["registerUltraSheet"]

    /// Where a store-writing construct breaks the dark gate: it must check `isEnabled` before the first `sheetOpened` or `markOpened`.
    /// `sheetClosed` is exempt on purpose: it only removes the token the sheet itself registered, sends nothing, and must still run when
    /// the store went off while the sheet was open, or the stale token would suppress that episode's notice after Ultra comes back.
    /// A construct that is not there is not flagged; the sheet test pins `registerUltraSheet`'s presence.
    private static func registrationViolations(_ constructs: [String: [String]]) -> [String] {
        var out: [String] = []
        for name in sheetStoreWriteConstructs {
            guard let lines = constructs[name] else { continue }
            func firstIndex(_ pattern: String) -> Int? { lines.firstIndex { $0.range(of: pattern, options: .regularExpression) != nil } }
            guard let write = firstIndex(#"\.(sheetOpened|markOpened)\("#) else {
                out.append("`\(name)` registers nothing: the guard scans nothing")
                continue
            }
            guard let gate = firstIndex(#"\bisEnabled\b"#), gate < write else {
                out.append("`\(name)` writes the seen record before it checks isEnabled")
                continue
            }
        }
        return out
    }

    // MARK: Ultra's chapters on the sheet

    /// The form in which the type level may name Ultra for the chapters: the `@State` list the Chapters row and the shown list read.
    /// (The tracked inputs, `@State private var chapterSourceInputs = TrackedValue<TranscriptSourceInputs>()`, name no Ultra symbol.)
    private static let chapterListForm = #"^\s*@State\s+private\s+var\s+ultraChapterList\s*:\s*\[Chapter\]\s*=\s*\[\]\s*$"#

    /// The reads of the store's per-episode source state: the one-off pick, the two settings levels, Ultra's file address, and the
    /// episode row they come from.
    private static let sourceStateRead = #"\.(ultraFileURL|sourceChoice|sourceSettings|episode|ultraMeasuredDurationSec)\("#

    /// The constructs that may touch the store's source state at all, each with its flag check ahead of the first read. Only the
    /// helper reads it (a `TrackedValue` recomputes it on each real change); the other three read the tracked value.
    private static let chapterGatedConstructs = ["ultraChaptersKey", "ultraChapters", "ultraShownChapters", "trackChapterSourceInputs"]

    /// Where the sheet's Ultra chapters break the gate, one sentence each.
    /// - Each of the four gated constructs is present, and asks the store for source state only after `isEnabled`; the helper does read
    ///   it (a helper that reads nothing leaves the rule checking nothing).
    /// - `ultraChapters` fetches the file only after `isEnabled`, and sends no read of the store (`.load…(`).
    /// - The Chapters row names Ultra only as the `ultraChapterList` token: no store, no other symbol.
    private static func chapterViolations(_ constructs: [String: [String]]) -> [String] {
        var out: [String] = []
        for name in chapterGatedConstructs {
            guard let lines = constructs[name] else { out.append("`\(name)` is missing"); continue }
            let text = lines.joined(separator: "\n")
            guard let read = text.range(of: sourceStateRead, options: .regularExpression) else {
                if name == "trackChapterSourceInputs" { out.append("`\(name)` reads no source state: the guard scans nothing") }
                continue
            }
            guard let gate = text.range(of: readGate, options: .regularExpression), gate.lowerBound < read.lowerBound else {
                out.append("`\(name)` asks the store for source state before it checks isEnabled")
                continue
            }
        }
        // The length Ultra measured is tracked in the helper too, in a closure of its own that checks the flag before its one
        // store read, and the sheet's own appearance restarts the tracking `onDisappear` stopped.
        if let lines = constructs["trackChapterSourceInputs"] {
            let text = lines.joined(separator: "\n")
            if let track = text.range(of: #"\bchapterMeasured\.track\b"#, options: .regularExpression) {
                let closure = String(text[track.upperBound...])
                if let read = closure.range(of: #"\bultraMeasuredDurationSec\("#, options: .regularExpression) {
                    let gated = closure.range(of: readGate, options: .regularExpression).map { $0.lowerBound < read.lowerBound } ?? false
                    if !gated { out.append("`chapterMeasured` reads the measured length before it checks isEnabled") }
                } else {
                    out.append("`chapterMeasured` reads no measured length: the guard scans nothing")
                }
            } else {
                out.append("`chapterMeasured` is no longer tracked in `trackChapterSourceInputs`")
            }
        }
        if let lines = constructs["body"] {
            let text = squeezedText(lines)
            let restart = #"\.onAppear\{isVisible=true[^{}]*ifchapterSourceInputs\.value==nil\{trackChapterSourceInputs\(for:subject\)\}\}"#
            if text.range(of: restart, options: .regularExpression) == nil {
                out.append("`body` does not restart the chapter tracking when the sheet appears again (its `.onAppear` must do it)")
            }
            if !text.contains("chapterMeasured.stop()") { out.append("`body` never stops the tracked measured length") }
        }
        if let lines = constructs["ultraChapters"] {
            let text = lines.joined(separator: "\n")
            if let fetch = text.range(of: #"\bfetchUltraChapters\("#, options: .regularExpression) {
                let gated = text.range(of: readGate, options: .regularExpression).map { $0.lowerBound < fetch.lowerBound } ?? false
                if !gated { out.append("`ultraChapters` fetches the file before it checks isEnabled") }
            } else {
                out.append("`ultraChapters` fetches nothing: the guard scans nothing")
            }
            if text.range(of: #"\.load\w*\("#, options: .regularExpression) != nil {
                out.append("`ultraChapters` sends a read of the store: it fetches the chapters file and nothing else")
            }
        }
        if let lines = constructs["chaptersTranscriptSection"] {
            for line in lines {
                let rest = line.replacingOccurrences(of: #"\bultraChapterList\b"#, with: "", options: .regularExpression)
                if rest.range(of: UltraSourceScan.ultraSymbol, options: .regularExpression) != nil {
                    out.append("`chaptersTranscriptSection` names Ultra beyond the `ultraChapterList` token: \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
            if !lines.contains(where: { $0.range(of: #"\bultraChapterList\b"#, options: .regularExpression) != nil }) {
                out.append("`chaptersTranscriptSection` no longer reads `ultraChapterList`: an episode with only Ultra chapters shows no Chapters button")
            }
        } else {
            out.append("`chaptersTranscriptSection` is missing")
        }
        return out
    }

    /// The constructs that re-run on every playback tick while this episode plays: `body` (the Chapters sheet's content is built in it
    /// and reads the position), the key of the chapters task, and the shown list. None may read the store's source state; they read the
    /// tracked value, which recomputes only when one of its inputs changes.
    private static let perTickConstructs = ["ultraChaptersKey", "ultraShownChapters", "body"]
    private static let perTickSourceRead = #"\b(?:sourceChoice|sourceSettings|ultraFileURL|ultraMeasuredDurationSec)\("#
    /// The store's episode row (`store.episode(for:)`), where the source state's other reads come from. Banned in the key and the shown
    /// list only: the body builds the subject for its keyed tasks and is not held to this token (it holds none today).
    private static let perTickEpisodeRead = #"\.episode\("#
    private static let perTickEpisodeConstructs = ["ultraChaptersKey", "ultraShownChapters"]

    /// Where `file` reads the store's source settings in a construct that runs per tick, one sentence each.
    private static func perRenderSourceReads(in file: ScannedFile) -> [String] {
        let constructs = sheetConstructs(in: file)
        var out: [String] = []
        for name in perTickConstructs {
            guard let lines = constructs[name] else { out.append("`\(name)` is missing"); continue }
            let patterns = perTickEpisodeConstructs.contains(name) ? [perTickSourceRead, perTickEpisodeRead] : [perTickSourceRead]
            for line in lines where patterns.contains(where: { line.range(of: $0, options: .regularExpression) != nil }) {
                out.append("`\(name)` reads the store's source state on every render: \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        return out
    }

    /// Nothing on the episode sheet draws, loads or sends Ultra unless the store says it is enabled. (The render half, the sheet
    /// built over a disabled store with no Ultra element in its accessibility tree, needs the app host.)
    func test_theEpisodeSheet_drawsAndLoadsUltraOnlyBehindTheStoresFlag() throws {
        let sheet = try file(Self.episodeSheet)
        XCTAssertEqual(Self.sheetViolations(in: sheet), [])
        // An absent construct is not flagged by the rule (the planted controls have none), so its presence is pinned here: without it the
        // gate rule would check nothing on the real sheet.
        let construct = try XCTUnwrap(Self.sheetConstructs(in: sheet)["registerUltraSheet"], "the sheet lost registerUltraSheet: the registration rule checks nothing")
        XCTAssertTrue(construct.contains { $0.contains(".sheetOpened(") } && construct.contains { $0.contains(".markOpened(") },
                      "and it still registers and marks")
        XCTAssertEqual(Self.registrationViolations(Self.sheetConstructs(in: sheet)), [])
        XCTAssertTrue(UltraSourceScan.environmentViolations(in: sheet).isEmpty,
                      "the sheet reaches the store through the optional key only")
        // The showcase rule above flags nothing for a sheet with no card, so the real sheet's slot is pinned here: without it the rule
        // would check nothing on the real file.
        let slot = try XCTUnwrap(Self.sheetConstructs(in: sheet)["ultraShowcaseCard"], "the sheet lost `ultraShowcaseCard`: the showcase card rule checks nothing")
        XCTAssertTrue(slot.contains { $0.contains("UltraShowcaseCard(") }, "the slot builds the card")
        XCTAssertTrue(slot.contains { $0.range(of: #"\bisShowcase\("#, options: .regularExpression) != nil }, "after checking isShowcase")
        let cardBuilders = Self.sheetConstructs(in: sheet).filter { $0.value.contains { $0.contains("UltraShowcaseCard(") } }.keys.sorted()
        XCTAssertEqual(cardBuilders, ["ultraShowcaseCard"], "and nothing else builds it")
    }

    /// A clean episode sheet, as planted source: every gated construct of the dark gate, with Ultra's chapters in their current shape.
    private static let goodSheet = """
        struct EpisodeDetailSheet: View {
            @Environment(\\.ultraStore) private var ultraStore
            @State private var ultraChapterList: [Chapter] = []
            @State private var chapterSourceInputs = TrackedValue<TranscriptSourceInputs>()
            @State private var chapterMeasured = TrackedValue<Int>()
            var body: some View {
                let subject = ultraStore?.isEnabled == true ? ultraSubject : nil
                ultraUnlockCard(for: subject)
                Text("x").task(id: ultraTaskKey(for: subject)) { await loadUltraResults(for: subject) }
                    .task(id: ultraRetryKey(for: subject)) { await rereadWhileRetrying(for: subject) }
                    .task(id: ultraChaptersKey(for: subject)) { await ultraChapters(for: subject) }
                    .onChange(of: subject?.keys.first?.raw, initial: true) { trackChapterSourceInputs(for: subject) }
                    .onAppear {
                        isVisible = true
                        if chapterSourceInputs.value == nil { trackChapterSourceInputs(for: subject) }
                    }
                    .onDisappear {
                        chapterSourceInputs.stop()
                        chapterMeasured.stop()
                    }
                    .sheet(isPresented: $showChapters) {
                        ChapterListSheet(chapters: chapters, ultraCaveat: UltraCaveatView(times: true, approximate: UltraTimelineShift.isShifted(
                            loadedDuration: playerManager.currentDuration, measuredDurationSec: chapterMeasured.value, loadedMatches: playing)))
                    }
                chaptersTranscriptSection
                resultsOrDescription(for: subject)
            }
            private var ultraSubject: UltraSubject? {
                UltraSubject(episode: episode)
            }
            private func ultraTaskKey(for subject: UltraSubject?) -> String {
                "\\(ultraStore?.isEnabled == true)"
            }
            private func ultraRetryKey(for subject: UltraSubject?) -> String {
                "\\(ultraStore?.isEnabled == true)"
            }
            @ViewBuilder
            private func ultraUnlockCard(for subject: UltraSubject?) -> some View {
                if let store = ultraStore, store.isEnabled, store.isConnected, let subject {
                    UltraUnlockCard(subject: subject, durationSec: nil, feed: ultraCardFeed(for: subject, in: store))
                        .id(subject.keys.first?.raw ?? "")
                }
            }
            private func ultraCardFeed(for subject: UltraSubject, in store: UltraStore) -> UltraFeedInfo? {
                store.feed(forFeedUrl: subject.podcastUrl)?.feed
            }
            private func ultraResults(for subject: UltraSubject) -> UltraEpisodeState? {
                guard let store = ultraStore, store.isEnabled,
                      let held = store.episode(for: subject) else { return nil }
                return held
            }
            @ViewBuilder
            private func resultsOrDescription(for subject: UltraSubject?) -> some View {
                if let subject, let result = ultraResults(for: subject) {
                    UltraEpisodeResultsView(episode: episode, subject: subject, result: result) { descriptionSection }
                } else { descriptionSection }
            }
            private func loadUltraResults(for subject: UltraSubject?) async {
                guard let store = ultraStore, store.isEnabled, let subject else { return }
                await store.loadFeed(feedUrl: "x", fresh: true)
            }
            private func rereadWhileRetrying(for subject: UltraSubject?) async {
                guard let store = ultraStore, store.isEnabled, let subject else { return }
                await store.loadEpisode(subject, fresh: true)
            }
            private var chaptersTranscriptSection: some View {
                HStack(spacing: 12) {
                    if !chapters.isEmpty || !ultraChapterList.isEmpty {
                        ActionButton(title: "Chapters", icon: "book.pages") { showChapters = true }
                    }
                }
            }
            private func ultraChaptersKey(for subject: UltraSubject?) -> String {
                guard let subject, let url = chapterSourceInputs.value?.ultraURL else { return "off" }
                return "\\(subject.keys.first?.raw ?? "")|\\(url)"
            }
            @MainActor
            private func ultraChapters(for subject: UltraSubject?) async {
                guard let store = ultraStore, store.isEnabled, subject != nil,
                      let url = chapterSourceInputs.value?.ultraURL else {
                    ultraChapterList = []
                    return
                }
                ultraChapterList = await ChapterService.shared.fetchUltraChapters(url: url)
            }
            @MainActor
            private func trackChapterSourceInputs(for subject: UltraSubject?) {
                chapterSourceInputs.track { [weak store = ultraStore] in
                    guard let s = store, s.isEnabled, let subject else { return nil }
                    let settings = s.sourceSettings(kind: .chapters, feedUrl: subject.podcastUrl)
                    return TranscriptSourceInputs(episodeChoice: s.sourceChoice(kind: .chapters, subject: subject),
                                                  podcastOverride: settings.podcastOverride, global: settings.global,
                                                  ultraURL: s.ultraFileURL(kind: .chapters, subject: subject))
                }
                chapterMeasured.track { [weak store = ultraStore] in
                    guard let s = store, s.isEnabled, let subject else { return nil }
                    return s.ultraMeasuredDurationSec(subject: subject)
                }
            }
            private func ultraShownChapters(for subject: UltraSubject?) -> (chapters: [Chapter], isUltra: Bool, sourceSwitch: UltraSourceSwitchModel?) {
                guard let subject, let inputs = chapterSourceInputs.value else { return (chapters, false, nil) }
                return Self.ultraShownChapters(publisher: chapters, ultra: ultraChapterList, inputs: inputs) { [weak store = ultraStore] pick in
                    store?.chooseSource(kind: .chapters, subject: subject, source: pick)
                }
            }
        }
        """

    /// A clean registration construct, as planted source.
    private static let goodRegistration = """
        struct EpisodeDetailSheet: View {
            private func registerUltraSheet(open: Bool, for subject: UltraSubject?) {
                guard let subject else { return }
                if open {
                    guard let store = ultraStore, store.isEnabled else { return }
                    store.sheetOpened(subject, token: ultraSheetToken)
                    store.markOpened(subject)
                } else {
                    ultraStore?.sheetClosed(token: ultraSheetToken)
                }
            }
        }
        """

    /// The clean sheet of the dark gate with a clean registration added and called from its appearance, as the real sheet has it.
    private static var goodSheetWithRegistration: String {
        let registration = """
            @State private var sheetToken = UUID()
            private func registerUltraSheet(open: Bool, for subject: UltraSubject?) {
                guard open else {
                    ultraStore?.sheetClosed(token: sheetToken)
                    return
                }
                guard let subject, let store = ultraStore, store.isEnabled else { return }
                store.sheetOpened(subject, token: sheetToken)
                store.markOpened(subject)
            }
        """
        // The scan reads structure from indentation, so each insertion keeps the indentation of the line it sits beside.
        return goodSheet
            .replacingOccurrences(of: "isVisible = true\n", with: "isVisible = true\n                registerUltraSheet(open: true, for: subject)\n")
            .replacingOccurrences(of: ".onDisappear {\n", with: ".onDisappear {\n                registerUltraSheet(open: false, for: subject)\n")
            .replacingOccurrences(of: "    private var ultraSubject: UltraSubject? {",
                                  with: registration + "\n    private var ultraSubject: UltraSubject? {")
    }

    /// The clean sheet of the dark gate in its showcase shape: the body builds its subject through `resultsSubject`, and each read
    /// construct gates on `showsResults(for:)` in the production form. The unlock card keeps `isEnabled`. Each needle keeps the indentation of
    /// the planted line, because the scan reads structure from it.
    private static var goodShowcaseSheet: String {
        let swaps: [(old: String, new: String)] = [
            ("let subject = ultraStore?.isEnabled == true ? ultraSubject : nil",
             "let subject = ultraStore?.resultsSubject(ultraSubject)"),
            (#"""
                private func ultraTaskKey(for subject: UltraSubject?) -> String {
                    "\(ultraStore?.isEnabled == true)"
                }
            """#,
             #"""
                private func ultraTaskKey(for subject: UltraSubject?) -> String {
                    guard let store = ultraStore, let subject, store.showsResults(for: subject) else { return "off" }
                    return "\(store.isEnabled)|\(subject.keys.first?.raw ?? "")|\(store.isConnected)|\(store.episode(for: subject)?.state == .ready)"
                }
            """#),
            (#"""
                private func ultraRetryKey(for subject: UltraSubject?) -> String {
                    "\(ultraStore?.isEnabled == true)"
                }
            """#,
             #"""
                private func ultraRetryKey(for subject: UltraSubject?) -> String {
                    guard let store = ultraStore, let subject, store.showsResults(for: subject),
                          store.episode(for: subject)?.topicsRetrying == true else { return "off" }
                    return "retrying|\(subject.keys.first?.raw ?? "")"
                }
            """#),
            ("guard let store = ultraStore, store.isEnabled,\n              let held = store.episode(for: subject) else { return nil }",
             "guard let store = ultraStore, store.showsResults(for: subject),\n              let held = store.episode(for: subject), held.state == .ready, held.generation != nil else { return nil }"),
            ("guard let store = ultraStore, store.isEnabled, let subject else { return }\n        await store.loadFeed",
             "guard let store = ultraStore, let subject, store.showsResults(for: subject), store.isConnected else { return }\n        await store.loadFeed"),
            ("guard let store = ultraStore, store.isEnabled, let subject else { return }\n        await store.loadEpisode",
             "guard let store = ultraStore, let subject, store.showsResults(for: subject) else { return }\n        await store.loadEpisode"),
            ("guard let store = ultraStore, store.isEnabled, subject != nil,\n              let url = chapterSourceInputs.value?.ultraURL else {",
             "guard let store = ultraStore, let subject, store.showsResults(for: subject),\n              let url = chapterSourceInputs.value?.ultraURL else {"),
            ("guard let s = store, s.isEnabled, let subject else { return nil }",
             "guard let s = store, let subject, s.showsResults(for: subject) else { return nil }"),
        ]
        return swaps.reduce(goodSheet) { $0.replacingOccurrences(of: $1.old, with: $1.new) }
    }

    /// The showcase sheet with the free example card drawn above the unlock card and `slot` (the card's slot and its About action) set
    /// beside the unlock card's slot. The scan reads structure from indentation, so `slot` keeps the members' four spaces.
    private static func showcaseSheet(withSlot slot: String) -> String {
        goodShowcaseSheet
            .replacingOccurrences(of: "ultraUnlockCard(for: subject)\n", with: "ultraShowcaseCard(for: subject)\n        ultraUnlockCard(for: subject)\n")
            .replacingOccurrences(of: "    @ViewBuilder\n    private func ultraUnlockCard(", with: slot + "\n    @ViewBuilder\n    private func ultraUnlockCard(")
    }

    /// The card's slot and its About action in the production shape: a `@ViewBuilder` beside the unlock card's, with the About action
    /// naming no Ultra symbol.
    private static let plantedShowcaseSlot = """
            @ViewBuilder
            private func ultraShowcaseCard(for subject: UltraSubject?) -> some View {
                if let store = ultraStore, let subject, store.isShowcase(feedKey: subject.feedKey) {
                    UltraShowcaseCard(lines: UltraShowcaseCopy.lines(hasUltra: store.isEnabled, isReady: store.showcaseEpisodeIsReady(subject),
                                                                     title: store.showcaseTitle(feedKey: subject.feedKey)),
                                      onAbout: { aboutPodcast() })
                }
            }
            private func aboutPodcast() {
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    Task { await navigationState.openPodcastPage(feedUrl: episode.podcastUrl ?? "", subscriptions: podcastManager.subscriptions,
                                                                 router: .live(podcastManager: podcastManager)) }
                }
            }
        """

    /// The registration rule, through the whole sheet scan rather than the registration rule alone: the full scan accepts a clean
    /// registration, and flags one whose open branch reaches the store before `isEnabled`.
    func test_theWholeSheetScan_flagsARegistrationThatSkipsTheFlag_andAcceptsACleanOne() {
        let good = Self.goodSheetWithRegistration
        func violations(_ source: String) -> [String] {
            Self.sheetViolations(in: ScannedFile(path: Self.episodeSheet, source: source))
        }
        XCTAssertNotNil(Self.sheetConstructs(in: ScannedFile(path: Self.episodeSheet, source: good))["registerUltraSheet"],
                        "the planted sheet holds the construct: a control that finds nothing proves nothing")
        XCTAssertEqual(violations(good), [], "the control: a sheet whose registration checks the flag first is clean")

        let bad = good.replacingOccurrences(of: "guard let subject, let store = ultraStore, store.isEnabled else { return }",
                                            with: "guard let subject, let store = ultraStore else { return }")
        XCTAssertNotEqual(bad, good, "the planted edit must change the source")
        let found = violations(bad)
        XCTAssertTrue(found.contains { $0.contains("registerUltraSheet") && $0.contains("before it checks isEnabled") }, "\(found)")

        let unlisted = good.replacingOccurrences(of: "registerUltraSheet(open: Bool", with: "registerSheetNoLongerListed(open: Bool")
            .replacingOccurrences(of: "registerUltraSheet(open:", with: "registerSheetNoLongerListed(open:")
        XCTAssertTrue(violations(unlisted).contains { $0.contains("names Ultra but is not one of the sheet's flag-gated constructs") },
                      "the closed set matters: a registration construct under a name that is not listed is flagged")
    }

    func test_scanner_flagsARegistrationThatWritesTheSeenRecordBeforeTheFlag() {
        let good = Self.goodRegistration
        func violations(_ source: String) -> [String] {
            Self.registrationViolations(Self.sheetConstructs(in: ScannedFile(path: Self.episodeSheet, source: source)))
        }
        XCTAssertNotNil(Self.sheetConstructs(in: ScannedFile(path: Self.episodeSheet, source: good))["registerUltraSheet"],
                        "the scan finds the planted construct: a control that finds nothing proves nothing")
        XCTAssertEqual(violations(good), [], "the control: a registration that checks the flag first is clean")
        XCTAssertEqual(violations("struct EpisodeDetailSheet: View {}"), [], "no registration construct yet: nothing to check")

        let rows: [(name: String, source: String, mentions: String)] = [
            ("the open is registered before the flag check",
             good.replacingOccurrences(of: "guard let store = ultraStore, store.isEnabled else { return }\n            store.sheetOpened",
                                       with: "guard let store = ultraStore else { return }\n            store.sheetOpened"),
             "before it checks isEnabled"),
            ("the flag is checked only after the mark",
             good.replacingOccurrences(of: "guard let store = ultraStore, store.isEnabled else { return }\n            store.sheetOpened(subject, token: ultraSheetToken)\n            store.markOpened(subject)",
                                       with: "guard let store = ultraStore else { return }\n            store.markOpened(subject)\n            guard store.isEnabled else { return }\n            store.sheetOpened(subject, token: ultraSheetToken)"),
             "before it checks isEnabled"),
            ("the construct no longer registers or marks anything",
             good.replacingOccurrences(of: "store.sheetOpened(subject, token: ultraSheetToken)\n            store.markOpened(subject)", with: "_ = subject"),
             "registers nothing"),
        ]
        for row in rows {
            XCTAssertNotEqual(row.source, good, "\(row.name): the planted edit must change the source")
            let found = violations(row.source)
            XCTAssertFalse(found.isEmpty, row.name)
            XCTAssertTrue(found.contains { $0.contains(row.mentions) }, "\(row.name): \(found)")
        }
    }

    func test_scanner_flagsASheetThatBreaksTheGate() {
        let good = Self.goodSheet
        func violations(_ source: String) -> [String] {
            Self.sheetViolations(in: ScannedFile(path: Self.episodeSheet, source: source))
        }
        XCTAssertEqual(violations(good), [], "the control: a sheet that keeps the gate is clean")

        let rows: [(name: String, source: String, mentions: String)] = [
            ("a load before the flag check",
             good.replacingOccurrences(of: "guard let store = ultraStore, store.isEnabled, let subject else { return }\n        await store.loadFeed",
                                       with: "guard let store = ultraStore, let subject else { return }\n        await store.loadFeed"),
             "loadUltraResults"),
            ("a read of the store before the flag check",
             good.replacingOccurrences(of: "guard let store = ultraStore, store.isEnabled,\n              let held",
                                       with: "guard let store = ultraStore,\n              let held"),
             "ultraResults"),
            ("a new construct that names Ultra",
             good.replacingOccurrences(of: "private var ultraSubject",
                                       with: "private var sneaky: Bool {\n        ultraStore != nil\n    }\n    private var ultraSubject"),
             "sneaky"),
            ("a one-line property at the type's level that names Ultra",
             good.replacingOccurrences(of: "private var ultraSubject",
                                       with: "private var sneaky: Bool { ultraStore != nil }\n    private var ultraSubject"),
             "sneaky"),
            ("the results built outside the slot",
             good.replacingOccurrences(of: "private func loadUltraResults(for subject: UltraSubject?) async {",
                                       with: "private func loadUltraResults(for subject: UltraSubject?) async {\n        _ = UltraEpisodeResultsView(episode: episode)"),
             "UltraEpisodeResultsView"),
            ("the slot builds the results without asking",
             good.replacingOccurrences(of: "if let subject, let result = ultraResults(for: subject) {",
                                       with: "if let subject, let result = Optional(x) {"),
             "resultsOrDescription"),
            // The body (and every construct but the two) cannot call an Ultra sender.
            ("the body unlocks through the optional store",
             good.replacingOccurrences(of: "        resultsOrDescription(for: subject)\n",
                                       with: "        resultsOrDescription(for: subject)\n        Button(\"x\") { Task { await ultraStore?.unlock(subject) } }\n"),
             "body"),
            ("the body loads a feed through the optional store",
             good.replacingOccurrences(of: "        resultsOrDescription(for: subject)\n",
                                       with: "        resultsOrDescription(for: subject)\n            .onAppear { Task { await ultraStore?.loadFeed(feedUrl: \"x\", fresh: true) } }\n"),
             "body"),
            ("the body plays a run",
             good.replacingOccurrences(of: "        resultsOrDescription(for: subject)\n",
                                       with: "        resultsOrDescription(for: subject)\n            .onAppear { ultraRun?.play(run, source: source) }\n"),
             "body"),
            ("the slot sends",
             good.replacingOccurrences(of: "if let subject, let result = ultraResults(for: subject) {",
                                       with: "if let subject, let result = ultraResults(for: subject), let store = ultraStore, store.loadEpisodeInline(subject) {"),
             "resultsOrDescription"),
            // The unlock card: built in its slot only, after the flag and connectivity; the slot and its feed helper send nothing.
            ("the card built outside its slot",
             good.replacingOccurrences(of: "private func loadUltraResults(for subject: UltraSubject?) async {",
                                       with: "private func loadUltraResults(for subject: UltraSubject?) async {\n        _ = UltraUnlockCard(subject: subject, durationSec: nil, feed: nil)"),
             "UltraUnlockCard"),
            ("the card built before the connectivity check",
             good.replacingOccurrences(of: "if let store = ultraStore, store.isEnabled, store.isConnected, let subject {",
                                       with: "if let store = ultraStore, store.isEnabled, let subject {"),
             "ultraUnlockCard"),
            ("the card's slot unlocks",
             good.replacingOccurrences(of: ".id(subject.keys.first?.raw ?? \"\")",
                                       with: ".id(subject.keys.first?.raw ?? \"\")\n                .onAppear { Task { await ultraStore?.unlock(subject) } }"),
             "ultraUnlockCard"),
            ("the card's feed helper loads",
             good.replacingOccurrences(of: "store.feed(forFeedUrl: subject.podcastUrl)?.feed",
                                       with: "Task { await store.loadFeed(feedUrl: subject.podcastUrl, fresh: true) }\n        return nil"),
             "ultraCardFeed"),
            ("a new helper that names the card",
             good.replacingOccurrences(of: "private var ultraSubject",
                                       with: "private var sneakyCard: Bool {\n        UltraUnlockCard.self != nil\n    }\n    private var ultraSubject"),
             "sneakyCard"),
            ("the results lookup sends",
             good.replacingOccurrences(of: "        return held\n",
                                       with: "        Task { await store.loadEpisode(subject) }\n        return held\n"),
             "ultraResults"),
            // Ultra's chapters. The tracking helper alone reads the store's source state, and only after the flag.
            ("the tracking helper reads Ultra's file address before the flag check",
             good.replacingOccurrences(of: "guard let s = store, s.isEnabled, let subject else { return nil }",
                                       with: "guard let s = store, let subject else { return nil }\n            let early = s.ultraFileURL(kind: .chapters, subject: subject)\n            guard s.isEnabled else { return nil }"),
             "`trackChapterSourceInputs`"),
            ("the tracking helper never checks the flag",
             good.replacingOccurrences(of: "guard let s = store, s.isEnabled, let subject else { return nil }",
                                       with: "guard let s = store, let subject else { return nil }"),
             "`trackChapterSourceInputs`"),
            ("the tracking helper is gone",
             good.replacingOccurrences(of: "private func trackChapterSourceInputs(", with: "private func trackSomething("),
             "`trackChapterSourceInputs`"),
            ("the key reads the store's file address",
             good.replacingOccurrences(of: "guard let subject, let url = chapterSourceInputs.value?.ultraURL else { return \"off\" }",
                                       with: "guard let subject, let url = ultraStore?.ultraFileURL(kind: .chapters, subject: subject) else { return \"off\" }"),
             "`ultraChaptersKey`"),
            ("the shown list reads the one-off pick",
             good.replacingOccurrences(of: "guard let subject, let inputs = chapterSourceInputs.value else { return (chapters, false, nil) }",
                                       with: "guard let subject, let pick = ultraStore?.sourceChoice(kind: .chapters, subject: subject), let inputs = chapterSourceInputs.value else { return (chapters, false, nil) }"),
             "`ultraShownChapters`"),
            ("the chapters load fetches before the flag check",
             good.replacingOccurrences(of: "guard let store = ultraStore, store.isEnabled, subject != nil,\n              let url = chapterSourceInputs.value?.ultraURL else {",
                                       with: "let early = await ChapterService.shared.fetchUltraChapters(url: \"x\")\n        guard let store = ultraStore, store.isEnabled, subject != nil,\n              let url = chapterSourceInputs.value?.ultraURL else {"),
             "`ultraChapters`"),
            ("the chapters load never fetches",
             good.replacingOccurrences(of: "ultraChapterList = await ChapterService.shared.fetchUltraChapters(url: url)",
                                       with: "ultraChapterList = []"),
             "`ultraChapters`"),
            ("the chapters load asks the store for the episode's results",
             good.replacingOccurrences(of: "ultraChapterList = await ChapterService.shared.fetchUltraChapters(url: url)",
                                       with: "await store.loadEpisode(subject!)\n        ultraChapterList = await ChapterService.shared.fetchUltraChapters(url: url)"),
             "`ultraChapters`"),
            ("the Chapters row asks the store for the episode",
             good.replacingOccurrences(of: "if !chapters.isEmpty || !ultraChapterList.isEmpty {",
                                       with: "if !chapters.isEmpty || !ultraChapterList.isEmpty || ultraStore?.episode(for: subject) != nil {"),
             "`chaptersTranscriptSection`"),
            ("the Chapters row names another Ultra symbol beside the list",
             good.replacingOccurrences(of: "if !chapters.isEmpty || !ultraChapterList.isEmpty {",
                                       with: "if !chapters.isEmpty || !ultraChapterList.isEmpty || ultraChapterListFlag {"),
             "`chaptersTranscriptSection`"),
            ("the Chapters row stops reading the Ultra list",
             good.replacingOccurrences(of: "if !chapters.isEmpty || !ultraChapterList.isEmpty {", with: "if !chapters.isEmpty {"),
             "`chaptersTranscriptSection`"),
            ("the type level holds another Ultra state",
             good.replacingOccurrences(of: "@State private var ultraChapterList: [Chapter] = []",
                                       with: "@State private var ultraChapterList: [Chapter] = []\n    @State private var ultraChapterCache: [Chapter] = []"),
             "ultraChapterCache"),
            // Times are approximate. The tracked measured length follows the tracking helper's rule: the flag first, then the read.
            ("the measured length is read before the flag check",
             good.replacingOccurrences(of: "guard let s = store, s.isEnabled, let subject else { return nil }\n            return s.ultraMeasuredDurationSec",
                                       with: "guard let s = store, let subject else { return nil }\n            let early = s.ultraMeasuredDurationSec(subject: subject)\n            guard s.isEnabled else { return nil }\n            return s.ultraMeasuredDurationSec"),
             "`chapterMeasured`"),
            ("the measured length never checks the flag",
             good.replacingOccurrences(of: "guard let s = store, s.isEnabled, let subject else { return nil }\n            return s.ultraMeasuredDurationSec",
                                       with: "guard let s = store, let subject else { return nil }\n            return s.ultraMeasuredDurationSec"),
             "`chapterMeasured`"),
            ("the measured length is no longer tracked",
             good.replacingOccurrences(of: "chapterMeasured.track {", with: "chapterMeasured.other {"),
             "`chapterMeasured`"),
            ("the sheet no longer restarts the tracking when it appears again",
             good.replacingOccurrences(of: "if chapterSourceInputs.value == nil { trackChapterSourceInputs(for: subject) }", with: ""),
             "`body`"),
            ("the sheet restarts the tracking on appear only for the measured length",
             good.replacingOccurrences(of: "if chapterSourceInputs.value == nil { trackChapterSourceInputs(for: subject) }",
                                       with: "if chapterMeasured.value == nil { trackChapterSourceInputs(for: subject) }"),
             "`body`"),
            ("the sheet never stops the measured length",
             good.replacingOccurrences(of: "chapterMeasured.stop()", with: ""),
             "`body`"),
            ("the type level's chapter list is not an empty array",
             good.replacingOccurrences(of: "@State private var ultraChapterList: [Chapter] = []",
                                       with: "@State private var ultraChapterList: [Chapter] = UltraStore.shared.chapters"),
             "ultraChapterList"),
        ]
        for row in rows {
            let found = violations(row.source)
            XCTAssertFalse(found.isEmpty, row.name)
            XCTAssertTrue(found.contains { $0.contains(row.mentions) }, "\(row.name): \(found)")
        }
    }

    /// Showcase podcasts: the read constructs may gate on `showsResults(for:)`; the flag-only constructs (the unlock card, the
    /// seen record's registration) may not, and a read construct still needs a gate. The clean showcase sheet passes the whole scan.
    func test_scanner_acceptsTheShowcaseRuleOnTheReadConstructsOnly() {
        let good = Self.goodShowcaseSheet
        func violations(_ source: String) -> [String] {
            Self.sheetViolations(in: ScannedFile(path: Self.episodeSheet, source: source))
        }
        // The scan accepts `isEnabled` too, so a needle that missed would leave goodSheet's gate in place and pass for the wrong reason.
        XCTAssertTrue(good.contains("let subject = ultraStore?.resultsSubject(ultraSubject)"), "the planted body builds its subject through resultsSubject")
        XCTAssertEqual(good.components(separatedBy: "showsResults(for: subject)").count - 1, 8,
                       "both keys, the results, the load, the re-read, the chapters load and both tracked closures gate on showsResults")
        XCTAssertEqual(good.components(separatedBy: "isEnabled").count - 1, 2, "only the unlock card's gate and the task key's term name the flag")
        XCTAssertEqual(violations(good), [], "the control: a sheet whose read constructs gate on showsResults is clean")

        let registered = Self.goodSheetWithRegistration
        let rows: [(name: String, base: String, source: String, mentions: String)] = [
            ("the unlock card gated by the showcase rule", good,
             good.replacingOccurrences(of: "if let store = ultraStore, store.isEnabled, store.isConnected, let subject {",
                                       with: "if let store = ultraStore, let subject, store.showsResults(for: subject), store.isConnected {"),
             "ultraUnlockCard"),
            ("the registration gated by the showcase rule", registered,
             registered.replacingOccurrences(of: "guard let subject, let store = ultraStore, store.isEnabled else { return }",
                                             with: "guard let subject, let store = ultraStore, store.showsResults(for: subject) else { return }"),
             "before it checks isEnabled"),
            ("the load with its gate removed", good,
             good.replacingOccurrences(of: "guard let store = ultraStore, let subject, store.showsResults(for: subject), store.isConnected else { return }",
                                       with: "guard let store = ultraStore, let subject, store.isConnected else { return }"),
             "loadUltraResults"),
            ("the results gated by the showcase list alone", good,
             good.replacingOccurrences(of: "guard let store = ultraStore, store.showsResults(for: subject),\n              let held",
                                       with: "guard let store = ultraStore, store.isShowcase(feedKey: subject.feedKey),\n              let held"),
             "ultraResults"),
        ]
        for row in rows {
            XCTAssertNotEqual(row.source, row.base, "\(row.name): the planted edit did not apply")
            let found = violations(row.source)
            XCTAssertTrue(found.contains { $0.contains(row.mentions) }, "\(row.name): \(found)")
        }
    }

    /// The free example card is built in its slot only, after the podcast is checked against the list, and the slot sends
    /// nothing. Each row plants a break the rule must name; the control is the clean showcase sheet with the card in its slot.
    func test_scanner_flagsAShowcaseCardBuiltOutsideItsSlot_orBeforeItsCheck_orWithASend() {
        let slot = Self.plantedShowcaseSlot
        let good = Self.showcaseSheet(withSlot: slot)
        func violations(_ source: String) -> [String] {
            Self.sheetViolations(in: ScannedFile(path: Self.episodeSheet, source: source))
        }
        let gate = "if let store = ultraStore, let subject, store.isShowcase(feedKey: subject.feedKey) {"
        XCTAssertTrue(good.contains(gate), "precondition: the planted slot has the production gate")
        XCTAssertTrue(good.contains("ultraShowcaseCard(for: subject)\n        ultraUnlockCard(for: subject)"),
                      "precondition: the planted body draws the card directly above the unlock card")
        XCTAssertTrue(good.contains("UltraShowcaseCard(lines:"), "precondition: the slot builds the card")
        XCTAssertEqual(violations(good), [], "the control: the card is built in its slot, behind isShowcase, and the slot sends nothing")

        let inBody = good.replacingOccurrences(of: "        ultraUnlockCard(for: subject)\n",
                                               with: "        UltraShowcaseCard(lines: [], onAbout: nil)\n        ultraUnlockCard(for: subject)\n")
        let alsoElsewhere = good.replacingOccurrences(of: "    private var ultraSubject: UltraSubject? {",
                                                      with: "    private var rogueCard: UltraShowcaseCard {\n        UltraShowcaseCard(lines: [], onAbout: nil)\n    }\n    private var ultraSubject: UltraSubject? {")
        let buildFirst = Self.showcaseSheet(withSlot: slot.replacingOccurrences(
            of: gate + "\n",
            with: "if let store = ultraStore, let subject {\n"))
            .replacingOccurrences(of: "onAbout: { aboutPodcast() })\n", with: "onAbout: { aboutPodcast() })\n            _ = store.isShowcase(feedKey: subject.feedKey)\n")
        let noCheck = Self.showcaseSheet(withSlot: slot.replacingOccurrences(of: gate, with: "if let store = ultraStore, let subject {"))
        let sends = Self.showcaseSheet(withSlot: slot.replacingOccurrences(
            of: gate + "\n", with: gate + "\n            Task { await ultraStore?.loadFeed(feedUrl: subject.podcastUrl, fresh: true) }\n"))
        let rows: [(name: String, source: String, mentions: String)] = [
            ("built outside its slot, in the body", inBody, "UltraShowcaseCard is built in"),
            ("built in its slot and in another construct", alsoElsewhere, "UltraShowcaseCard is built in"),
            ("built before the isShowcase check", buildFirst, "builds the card before it has checked isShowcase"),
            ("built with no isShowcase check at all", noCheck, "builds the card before it has checked isShowcase"),
            ("the slot sends a read", sends, "`ultraShowcaseCard` calls an Ultra sender"),
        ]
        for row in rows {
            XCTAssertNotEqual(row.source, good, "\(row.name): the planted edit did not apply")
            let found = violations(row.source)
            XCTAssertTrue(found.contains { $0.contains(row.mentions) }, "\(row.name): \(found)")
        }

        // The older rows' clean sheets carry no card and stay clean: the rule flags a wrong build, never an absent one.
        XCTAssertEqual(violations(Self.goodSheet), [], "a sheet with no showcase card is not flagged by this rule")
    }

    // MARK: Ultra's chapters on the sheet

    /// Ultra's chapters file is fetched behind the flag, from the address the tracked inputs hold, and the load sends nothing to Ultra: it
    /// reads one file by its address, as the transcript's does. The sending constructs are exactly the two they were.
    func test_theEpisodeSheet_loadsUltraChapters_behindTheFlag_andSendsNothing() throws {
        let sheet = try file(Self.episodeSheet)
        let constructs = Self.sheetConstructs(in: sheet)
        XCTAssertEqual(Self.sheetSendingConstructs, ["loadUltraResults", "rereadWhileRetrying"], "the chapters load is not a sending construct")
        let load = (constructs["ultraChapters"] ?? []).joined(separator: "\n")
        let fetch = try XCTUnwrap(load.range(of: "fetchUltraChapters("), "`ultraChapters` fetches Ultra's chapters file")
        let gate = try XCTUnwrap(load.range(of: Self.readGate, options: .regularExpression), "`ultraChapters` checks the flag")
        XCTAssertLessThan(gate.lowerBound, fetch.lowerBound, "the flag is checked before the file is fetched")
        XCTAssertNil(load.range(of: #"\.load\w*\("#, options: .regularExpression), "the load asks the store for no results")
        XCTAssertTrue(load.contains("chapterSourceInputs.value"), "the address comes from the tracked inputs, not from a store read")
        let fetchers = constructs.filter { $0.value.contains { $0.contains("fetchUltraChapters(") } }.keys.sorted()
        XCTAssertEqual(fetchers, ["ultraChapters"], "Ultra's chapters file is fetched in one place")

        // The tracking starts in the helper, behind the flag (the closure checks it first, so enabling Ultra recomputes), from the
        // sheet's body when the subject's identity changes, and ends with the sheet.
        let helper = Self.squeezedText(constructs["trackChapterSourceInputs"] ?? [])
        let track = try XCTUnwrap(helper.range(of: "chapterSourceInputs.track{"), "the helper starts the tracking")
        XCTAssertTrue(helper[track.upperBound...].contains("inguardlets=store,letsubject,s.showsResults(for:subject)else{returnnil}"),
                      "the tracked closure checks the flag first and returns nil without it: \(helper)")
        let body = Self.squeezedText(constructs["body"] ?? [])
        XCTAssertTrue(body.contains(".task(id:ultraChaptersKey(for:subject)){awaitultraChapters(for:subject)}"), "the chapters load runs in its own keyed task")
        XCTAssertTrue(body.contains(".onChange(of:subject?.keys.first?.raw,initial:true){trackChapterSourceInputs(for:subject)}"),
                      "the tracking starts from the subject's identity, and again when it changes")
        XCTAssertTrue(body.contains("chapterSourceInputs.stop()"), "the tracking ends with the sheet")
        XCTAssertTrue(body.contains("chapterMeasured.stop()"), "and so does the measured length's")
        XCTAssertTrue(body.contains("ifchapterSourceInputs.value==nil{trackChapterSourceInputs(for:subject)}"),
                      "a sheet that appears again (a Mac window that comes back) restarts the tracking `onDisappear` stopped")
    }

    /// The Chapters sheet is built while the episode plays and reads the position, so the sheet's body, the key of the chapters task and the
    /// shown list run on every playback tick. None may read the store's source state (the one-off pick, the two settings levels, Ultra's
    /// file address): they read the tracked value, which recomputes only when one of those changes.
    func test_theEpisodeSheet_neverReadsSourceSettingsPerRender() throws {
        let sheet = try file(Self.episodeSheet)
        XCTAssertEqual(Self.perRenderSourceReads(in: sheet), [])
        let constructs = Self.sheetConstructs(in: sheet)
        // The control on the real file: the scan sees the reads where they are allowed, in the tracking helper alone.
        let helper = (constructs["trackChapterSourceInputs"] ?? []).joined(separator: "\n")
        for read in ["sourceChoice(", "sourceSettings(", "ultraFileURL(", "ultraMeasuredDurationSec("] {
            XCTAssertTrue(helper.contains(read), "the helper reads \(read): the scan would see it in a per-tick construct")
        }
        XCTAssertTrue((constructs["body"] ?? []).contains { $0.contains("chapterMeasured.value") },
                      "the body (the Chapters sheet's content) reads the tracked measured length, never the store")
        for name in ["ultraChaptersKey", "ultraShownChapters"] {
            XCTAssertTrue((constructs[name] ?? []).contains { $0.contains("chapterSourceInputs.value") }, "`\(name)` reads the tracked value")
        }

        func violations(_ source: String) -> [String] {
            Self.perRenderSourceReads(in: ScannedFile(path: Self.episodeSheet, source: source))
        }
        let good = Self.goodSheet
        XCTAssertEqual(violations(good), [], "the control: a sheet whose per-tick constructs read the tracked value only is clean")
        let rows: [(name: String, source: String, mentions: String)] = [
            ("the body reads the one-off pick",
             good.replacingOccurrences(of: "        resultsOrDescription(for: subject)\n",
                                       with: "        resultsOrDescription(for: subject)\n        let pick = ultraStore?.sourceChoice(kind: .chapters, subject: s)\n"),
             "`body`"),
            ("the body reads Ultra's file address",
             good.replacingOccurrences(of: "        resultsOrDescription(for: subject)\n",
                                       with: "        resultsOrDescription(for: subject)\n        let url = ultraStore?.ultraFileURL(kind: .chapters, subject: s)\n"),
             "`body`"),
            ("the key reads the settings levels",
             good.replacingOccurrences(of: "guard let subject, let url = chapterSourceInputs.value?.ultraURL else { return \"off\" }",
                                       with: "guard let subject, let url = ultraStore?.sourceSettings(kind: .chapters, feedUrl: subject.podcastUrl).global else { return \"off\" }"),
             "`ultraChaptersKey`"),
            ("the shown list reads the one-off pick",
             good.replacingOccurrences(of: "guard let subject, let inputs = chapterSourceInputs.value else { return (chapters, false, nil) }",
                                       with: "guard let subject, let pick = ultraStore?.sourceChoice(kind: .chapters, subject: subject), let inputs = chapterSourceInputs.value else { return (chapters, false, nil) }"),
             "`ultraShownChapters`"),
            // The length Ultra measured is a source-state read too: the body, the key and the shown list read the tracked value.
            ("the body reads the measured length",
             good.replacingOccurrences(of: "        resultsOrDescription(for: subject)\n",
                                       with: "        resultsOrDescription(for: subject)\n        let measured = ultraStore?.ultraMeasuredDurationSec(subject: s)\n"),
             "`body`"),
            ("the key reads the measured length",
             good.replacingOccurrences(of: "guard let subject, let url = chapterSourceInputs.value?.ultraURL else { return \"off\" }",
                                       with: "guard let subject, let url = chapterSourceInputs.value?.ultraURL, ultraStore?.ultraMeasuredDurationSec(subject: subject) != nil else { return \"off\" }"),
             "`ultraChaptersKey`"),
            ("the shown list reads the measured length",
             good.replacingOccurrences(of: "guard let subject, let inputs = chapterSourceInputs.value else { return (chapters, false, nil) }",
                                       with: "guard let subject, ultraStore?.ultraMeasuredDurationSec(subject: subject) != nil, let inputs = chapterSourceInputs.value else { return (chapters, false, nil) }"),
             "`ultraShownChapters`"),
            ("the shown list is gone",
             good.replacingOccurrences(of: "private func ultraShownChapters(for subject: UltraSubject?)", with: "private func somethingElse(for subject: UltraSubject?)"),
             "`ultraShownChapters` is missing"),
            // The episode row is a source-state read too: the key and the shown list may not look it up directly.
            ("the key reads the store's episode row",
             good.replacingOccurrences(of: "guard let subject, let url = chapterSourceInputs.value?.ultraURL else { return \"off\" }",
                                       with: "guard let subject, let url = chapterSourceInputs.value?.ultraURL, ultraStore?.episode(for: subject) != nil else { return \"off\" }"),
             "`ultraChaptersKey`"),
            ("the shown list reads the store's episode row",
             good.replacingOccurrences(of: "guard let subject, let inputs = chapterSourceInputs.value else { return (chapters, false, nil) }",
                                       with: "guard let subject, ultraStore?.episode(for: subject) != nil, let inputs = chapterSourceInputs.value else { return (chapters, false, nil) }"),
             "`ultraShownChapters`"),
        ]
        for row in rows {
            XCTAssertNotEqual(row.source, good, "\(row.name): the planted edit did not apply")
            let found = violations(row.source)
            XCTAssertFalse(found.isEmpty, row.name)
            XCTAssertTrue(found.contains { $0.contains(row.mentions) }, "\(row.name): \(found)")
        }
        // A comment or a string that names a read is not a read.
        XCTAssertEqual(violations(good.replacingOccurrences(of: "        resultsOrDescription(for: subject)\n",
                                                           with: "        resultsOrDescription(for: subject)\n        // ultraStore?.sourceChoice(kind: .chapters, subject: s)\n")), [])
    }

    /// `lines` as one string with the whitespace removed.
    private static func squeezedText(_ lines: [String]) -> String {
        lines.joined().filter { !$0.isWhitespace }
    }

    // MARK: Settings

    private static let settingsView = "YourPods/YourPods/Views/SettingsView.swift"
    private static let topicSection = "YourPods/YourPods/Views/Ultra/UltraTopicSettingsSection.swift"
    private static let topicHelper = "YourPods/YourPods/Views/Ultra/UltraTopicSettings.swift"

    /// The only forms in which `SettingsView` may name an Ultra symbol, as whole code lines: the optional key it reads, the flag's
    /// `if` (the one gate), the five sections it builds inside that `if` (the allowance, Topics, the unlock switch, the gauge switch and the
    /// source pickers), the Ultra pane's own `if pane.shows(.ultra)` (the pane is not the flag: the flag's `if` sits inside it), the one-line
    /// `.onChange` that pops a pushed Ultra pane when the flag turns off, and the re-seed on the sheet that leads to the data-transparency screen (a Mac sheet inherits no environment), the
    /// two lines that load the Ultra offer when Settings appears (the optional read of `UltraOfferModel`, and the one `.task` that calls its
    /// `settingsAppeared()`: both are outside the flag on purpose, because an account without Ultra needs the offer too, and neither draws anything), the
    /// Ultra offer row (`UltraOfferRow()`, bare, built once and outside the flag's braces: it is the first
    /// deliberate Ultra surface for an account WITHOUT Ultra, the one place it may buy Ultra or read the web-billed line; the row decides for
    /// itself, from the offer model's policy, whether it draws), Delete Ultra history in its two
    /// placements (the one build line, `UltraHistorySettingsSection(purger: playerManager.ultraHistoryPurger)`, last in the flag's block as on
    /// the web, and again under the lapsed account's own `if`: the store off and this launch's `GET /account/ultra` saying `ultraHistory`,
    /// because the server lets any tier delete its Ultra history), and the
    /// one argument that hands the account header the flag (`isUltra: ultraStore?.isEnabled ?? false`; the badge itself is drawn by
    /// `AccountHeaderTitle`, which names no store).
    private static let settingsUltraForms = [
        #"^\s*@Environment\(\\\.ultraStore\)\s+private\s+var\s+ultraStore\s*$"#,
        #"^\s*if\s+ultraStore\?\.isEnabled\s*==\s*true\s*\{\s*$"#,
        #"^\s*Ultra(?:Topic|Unlock|Source|Gauge)SettingsSection\(\)\s*$"#,
        #"^\s*\.environment\(\\\.ultraStore,\s*ultraStore\)\s*$"#,
        #"^\s*if\s+pane\.shows\(\.ultra\)\s*\{\s*$"#,
        #"^\s*UltraAllowanceSettingsSection\(\)\s*$"#,
        #"^\s*\.onChange\(of:\s*ultraStore\?\.isEnabled\)\s*\{\s*_,\s*enabled\s+in\s+if\s+enabled\s*!=\s*true,\s*pane\s*==\s*\.ultra\s*\{\s*dismiss\(\)\s*\}\s*\}\s*$"#,
        #"^\s*@Environment\(UltraOfferModel\.self\)\s+private\s+var\s+ultraOfferModel:\s*UltraOfferModel\?\s*$"#,
        #"^\s*\.task\s*\{\s*await\s+ultraOfferModel\?\.settingsAppeared\(\)\s*\}\s*$"#,
        // The offer row, bare (it reads the model itself). `settingsViolations` holds it to one build, outside the flag.
        #"^\s*UltraOfferRow\(\)\s*$"#,
        // The section of the account used for Ultra only, bare (it reads the coordinator itself). Outside
        // the flag like the offer row: with the session gone the store is off, and this section is where the listener finds out why.
        #"^\s*UltraAccountSettingsSection\(\)\s*$"#,
        // Delete Ultra history's one build, and the lapsed account's gate. `settingsViolations` holds
        // the build to two: one between the flag's braces, one between this gate's.
        #"^\s*UltraHistorySettingsSection\(purger:\s*playerManager\.ultraHistoryPurger\)\s*$"#,
        #"^\s*if\s+ultraStore\?\.isEnabled\s*!=\s*true,\s*ultraOfferModel\?\.activeAccountOffer\?\.ultraHistory\s*==\s*true\s*\{\s*$"#,
        #"^\s*isUltra:\s*ultraStore\?\.isEnabled\s*\?\?\s*false,?\s*$"#,
    ]

    /// Where `file` (Settings) breaks the dark gate, one sentence each: a line names Ultra in a form other than the fourteen above, or
    /// any of the five sections is built anywhere but between the braces of the flag's `if`, or not exactly once, or the offer row is
    /// built anywhere but outside those braces, or not exactly once, or Delete Ultra history is not built exactly twice, once between the
    /// flag's braces and once between the lapsed account's `if`'s braces.
    private static func settingsViolations(in file: ScannedFile) -> [String] {
        let code = UltraSourceScan.codeLines(of: file.source)
        var out: [String] = []
        // The header argument is an allowlist form only between the parentheses of `SettingsAccountHeader.resolve(`:
        // the same text anywhere else is a different read of the flag.
        var insideResolve = Set<Int>()
        var resolveDepth = 0
        var inResolve = false
        for (index, line) in code.enumerated() {
            if !inResolve, line.contains("SettingsAccountHeader.resolve(") { inResolve = true; resolveDepth = 0 }
            guard inResolve else { continue }
            insideResolve.insert(index)
            for character in line {
                if character == "(" { resolveDepth += 1 } else if character == ")" { resolveDepth -= 1 }
            }
            if resolveDepth <= 0 { inResolve = false }
        }
        let headerForm = settingsUltraForms.count - 1
        for (index, line) in code.enumerated()
        where line.range(of: UltraSourceScan.ultraSymbol, options: .regularExpression) != nil
            && !settingsUltraForms.enumerated().contains(where: { form in
                (form.offset != headerForm || insideResolve.contains(index)) && line.range(of: form.element, options: .regularExpression) != nil
            }) {
            out.append("line \(index + 1) names Ultra outside the fourteen forms Settings may use: \(line.trimmingCharacters(in: .whitespaces))")
        }
        let gates = code.indices.filter { code[$0].range(of: settingsUltraForms[1], options: .regularExpression) != nil }
        for section in ["UltraTopicSettingsSection", "UltraUnlockSettingsSection", "UltraSourceSettingsSection", "UltraAllowanceSettingsSection",
                        "UltraGaugeSettingsSection"] {
            let builds = code.indices.filter { code[$0].range(of: "\\b\(section)\\s*\\(", options: .regularExpression) != nil }
            guard builds.count == 1, let build = builds.first else {
                out.append("\(section) is built \(builds.count) times, not once")
                continue
            }
            var inside = false
            for gate in gates {
                var depth = 0
                for index in gate..<code.count {
                    for character in code[index] {
                        if character == "{" { depth += 1 } else if character == "}" { depth -= 1 }
                    }
                    if depth == 0 {
                        if gate < build && build < index { inside = true }
                        break
                    }
                }
            }
            if !inside { out.append("\(section) is built outside the braces of `if ultraStore?.isEnabled == true`") }
        }
        // The offer row is for an account WITHOUT Ultra: built once, and never inside the flag's braces, where a
        // buyer would never see it. The Ultra-only account's section the same: with its session gone the store is off.
        for name in ["UltraOfferRow", "UltraAccountSettingsSection"] {
            let rows = code.indices.filter { code[$0].range(of: "\\b\(name)\\s*\\(", options: .regularExpression) != nil }
            guard rows.count == 1, let row = rows.first else {
                out.append("\(name) is built \(rows.count) times, not once")
                continue
            }
            for gate in gates {
                var depth = 0
                for index in gate..<code.count {
                    for character in code[index] {
                        if character == "{" { depth += 1 } else if character == "}" { depth -= 1 }
                    }
                    if depth == 0 {
                        if gate < row && row < index { out.append("\(name) is built inside the braces of `if ultraStore?.isEnabled == true`") }
                        break
                    }
                }
            }
        }
        // Delete Ultra history: built twice, each build between the braces of exactly one of its two
        // gates, and one build in each: the flag's (the Ultra pane, while the account has Ultra) and the lapsed account's.
        func inside(_ gateLines: [Int], _ line: Int) -> Bool {
            gateLines.contains { gate in
                var depth = 0
                for index in gate..<code.count {
                    for character in code[index] {
                        if character == "{" { depth += 1 } else if character == "}" { depth -= 1 }
                    }
                    if depth == 0 { return gate < line && line < index }
                }
                return false
            }
        }
        let lapsedGates = code.indices.filter { code[$0].range(of: settingsUltraForms[settingsUltraForms.count - 2], options: .regularExpression) != nil }
        let histories = code.indices.filter { code[$0].range(of: #"\bUltraHistorySettingsSection\s*\("#, options: .regularExpression) != nil }
        if histories.count != 2 { out.append("UltraHistorySettingsSection is built \(histories.count) times, not twice") }
        var inFlag = 0
        var inLapsed = 0
        for build in histories {
            switch (inside(gates, build), inside(lapsedGates, build)) {
            case (true, false): inFlag += 1
            case (false, true): inLapsed += 1
            case (true, true): out.append("UltraHistorySettingsSection at line \(build + 1) is built inside both of its gates")
            case (false, false): out.append("UltraHistorySettingsSection at line \(build + 1) is built outside the braces of both of its gates")
            }
        }
        if inFlag != 1 { out.append("UltraHistorySettingsSection is built \(inFlag) times inside the braces of `if ultraStore?.isEnabled == true`, not once") }
        if inLapsed != 1 { out.append("UltraHistorySettingsSection is built \(inLapsed) times inside the lapsed account's `if`, not once") }
        return out
    }

    /// With the store off, Settings names no topic setting: the one place that builds the section is the flag's block, and nothing
    /// else in the app's views reads one of the three keys.
    func test_settings_nameATopicSettingOnlyBehindTheStoresFlag() throws {
        XCTAssertEqual(Self.settingsViolations(in: try file(Self.settingsView)), [])
        XCTAssertTrue(UltraSourceScan.environmentViolations(in: try file(Self.settingsView)).isEmpty,
                      "Settings reaches the store through the optional key only")

        var builders: [String] = []
        var readers: [String] = []
        var users: [String] = []
        for file in try UltraSourceScan.productionFiles() {
            let code = UltraSourceScan.codeLines(of: file.source).joined(separator: "\n")
            if code.range(of: #"\bUltraTopicSettingsSection\s*\("#, options: .regularExpression) != nil { builders.append(file.path) }
            if file.path.hasPrefix("YourPods/YourPods/Views/"),
               code.range(of: #"\bultraTopic(JumpNote|JumpSound|NextRaw|NextLeavesTopic)\b"#, options: .regularExpression) != nil { readers.append(file.path) }
            if code.range(of: #"\bUltraTopicSettings\."#, options: .regularExpression) != nil { users.append(file.path) }
        }
        XCTAssertEqual(builders, [Self.settingsView], "only Settings builds the section; any other presenter would draw it without the gate")
        XCTAssertEqual(readers, [Self.topicHelper, Self.topicSection],
                       "a view other than the section reads a topic setting: it would draw it for a listener without Ultra")
        XCTAssertEqual(users, [Self.topicSection], "only the section uses the Next helper")
        XCTAssertFalse(UltraSourceScan.codeLines(of: try file(Self.topicSection).source).joined().contains("ultraStore"),
                       "the section is not the gate: it never asks the store, its one call site does")
    }

    /// The allowlist is exactly fourteen forms (the doc comment and the violation text say fourteen); a fifteenth is a deliberate change. The
    /// eleventh was the offer row, the twelfth the Ultra-only account's section, the
    /// thirteenth and fourteenth Delete Ultra history's build and the lapsed account's gate.
    func test_settingsUltraForms_areFourteen_andTheHeaderFormIsTheLastOne() {
        XCTAssertEqual(Self.settingsUltraForms.count, 14)
        XCTAssertTrue(Self.settingsUltraForms[11].contains("UltraHistorySettingsSection"), "the history section's form is the build with the purger")
        XCTAssertTrue(Self.settingsUltraForms[12].contains("activeAccountOffer"), "the lapsed gate's form sits just before the header form: `settingsViolations` reads it by index")
        XCTAssertTrue(Self.settingsUltraForms.contains(#"^\s*UltraOfferRow\(\)\s*$"#), "the offer row's form is the bare call")
        XCTAssertTrue(Self.settingsUltraForms.contains(#"^\s*UltraAccountSettingsSection\(\)\s*$"#), "the account section's form is the bare call")
        XCTAssertTrue(Self.settingsUltraForms.last?.contains("isUltra") == true, "the scoped header form is the last row")
    }

    /// The planted Settings' lapsed placement of Delete Ultra history, as `SettingsView` writes it, and its parts, indented as the literal
    /// below reads once its closing delimiter's indent is stripped.
    private static let lapsedHistoryGate = "if ultraStore?.isEnabled != true, ultraOfferModel?.activeAccountOffer?.ultraHistory == true {"
    private static let historyBuild = "UltraHistorySettingsSection(purger: playerManager.ultraHistoryPurger)"
    private static let historyBuildLine = "                    " + historyBuild + "\n"
    private static let lapsedHistoryBlock = "                " + lapsedHistoryGate + "\n" + historyBuildLine + "                }\n"

    func test_scanner_flagsASettingsViewThatBreaksTheGate() {
        let good = """
        struct SettingsView: View {
            @Environment(\\.ultraStore) private var ultraStore
            @Environment(UltraOfferModel.self) private var ultraOfferModel: UltraOfferModel?
            var body: some View {
                Form {
                    let header = SettingsAccountHeader.resolve(
                        profileType: profileType,
                        isPro: isPro,
                        isUltra: ultraStore?.isEnabled ?? false
                    )
                    if pane.shows(.syncAndAccount) {
                        ProNudgeRow()
                        UltraOfferRow()
                        UltraAccountSettingsSection()
                        if ultraStore?.isEnabled != true, ultraOfferModel?.activeAccountOffer?.ultraHistory == true {
                            UltraHistorySettingsSection(purger: playerManager.ultraHistoryPurger)
                        }
                    }
                    if pane.shows(.playback) {
                        Section { Text("Queue") }
                    }
                    if pane.shows(.ultra) {
                        if ultraStore?.isEnabled == true {
                            UltraAllowanceSettingsSection()
                            UltraTopicSettingsSection()
                            UltraUnlockSettingsSection()
                            UltraSourceSettingsSection()
                            UltraGaugeSettingsSection()
                            UltraHistorySettingsSection(purger: playerManager.ultraHistoryPurger)
                        }
                    }
                }
                .task { await ultraOfferModel?.settingsAppeared() }
                .onChange(of: ultraStore?.isEnabled) { _, enabled in if enabled != true, pane == .ultra { dismiss() } }
                .sheet(isPresented: $show) {
                    ProfileSelectionView()
                        .environment(\\.ultraStore, ultraStore)
                }
            }
        }
        """
        func violations(_ source: String) -> [String] {
            Self.settingsViolations(in: ScannedFile(path: Self.settingsView, source: source))
        }
        XCTAssertEqual(violations(good), [], "the control: Settings that keeps the gate is clean")
        let rows: [(name: String, source: String, mentions: String)] = [
            ("the section outside the flag",
             good.replacingOccurrences(of: "if ultraStore?.isEnabled == true {", with: "if showTopics {"), "outside the braces"),
            ("the flag negated",
             good.replacingOccurrences(of: "if ultraStore?.isEnabled == true {", with: "if ultraStore?.isEnabled != true {"), "outside the fourteen forms"),
            ("the flag tested as a non-nil store",
             good.replacingOccurrences(of: "if ultraStore?.isEnabled == true {", with: "if ultraStore != nil {"), "outside the fourteen forms"),
            ("the section built twice",
             good.replacingOccurrences(of: "Section { Text(\"Queue\") }", with: "UltraTopicSettingsSection()"), "2 times"),
            ("the section never built", good.replacingOccurrences(of: "UltraTopicSettingsSection()", with: "EmptyView()"), "0 times"),
            ("a topic setting drawn beside the section",
             good.replacingOccurrences(of: "Section { Text(\"Queue\") }", with: "Toggle(\"x\", isOn: Binding(get: { settings.ultraTopicJumpNote }, set: { _ in }))"),
             "outside the fourteen forms"),
            ("the store read for another purpose",
             good.replacingOccurrences(of: "Section { Text(\"Queue\") }", with: "Text(ultraStore?.name ?? \"\")"), "outside the fourteen forms"),
            ("the unlock switch outside the flag",
             good.replacingOccurrences(of: "UltraUnlockSettingsSection()", with: "EmptyView()")
                 .replacingOccurrences(of: "Section { Text(\"Queue\") }", with: "UltraUnlockSettingsSection()"),
             "UltraUnlockSettingsSection is built outside the braces"),
            ("the unlock switch never built",
             good.replacingOccurrences(of: "UltraUnlockSettingsSection()", with: "EmptyView()"),
             "UltraUnlockSettingsSection is built 0 times"),
            ("the unlock switch built twice",
             good.replacingOccurrences(of: "Section { Text(\"Queue\") }", with: "UltraUnlockSettingsSection()"),
             "UltraUnlockSettingsSection is built 2 times"),
            ("the pane's pop reads the flag another way",
             good.replacingOccurrences(of: "if enabled != true, pane == .ultra { dismiss() }", with: "if enabled == true { show() }"),
             "outside the fourteen forms"),
            ("the pane's pop reads the store another way",
             good.replacingOccurrences(of: ".onChange(of: ultraStore?.isEnabled)", with: ".onChange(of: ultraStore?.credits)"),
             "outside the fourteen forms"),
            ("the allowance outside the flag",
             good.replacingOccurrences(of: "UltraAllowanceSettingsSection()", with: "EmptyView()")
                 .replacingOccurrences(of: "Section { Text(\"Queue\") }", with: "UltraAllowanceSettingsSection()"),
             "UltraAllowanceSettingsSection is built outside the braces"),
            ("the allowance inside the pane's gate but not the flag's",
             good.replacingOccurrences(of: "if ultraStore?.isEnabled == true {", with: "if showTopics {"),
             "UltraAllowanceSettingsSection is built outside the braces"),
            ("the allowance never built",
             good.replacingOccurrences(of: "UltraAllowanceSettingsSection()", with: "EmptyView()"),
             "UltraAllowanceSettingsSection is built 0 times"),
            ("the allowance built twice",
             good.replacingOccurrences(of: "Section { Text(\"Queue\") }", with: "UltraAllowanceSettingsSection()"),
             "UltraAllowanceSettingsSection is built 2 times"),
            ("the source pickers outside the flag",
             good.replacingOccurrences(of: "UltraSourceSettingsSection()", with: "EmptyView()")
                 .replacingOccurrences(of: "Section { Text(\"Queue\") }", with: "UltraSourceSettingsSection()"),
             "UltraSourceSettingsSection is built outside the braces"),
            ("the source pickers never built",
             good.replacingOccurrences(of: "UltraSourceSettingsSection()", with: "EmptyView()"),
             "UltraSourceSettingsSection is built 0 times"),
            ("the source pickers built twice",
             good.replacingOccurrences(of: "Section { Text(\"Queue\") }", with: "UltraSourceSettingsSection()"),
             "UltraSourceSettingsSection is built 2 times"),
            ("a global source key drawn beside the sections",
             good.replacingOccurrences(of: "Section { Text(\"Queue\") }",
                                       with: "Picker(\"x\", selection: Binding(get: { settings.ultraTranscriptSourceRaw ?? \"\" }, set: { _ in }))"),
             "outside the fourteen forms"),
            ("the key drawn beside the sections",
             good.replacingOccurrences(of: "Section { Text(\"Queue\") }",
                                       with: "Toggle(\"x\", isOn: Binding(get: { settings.ultraInstantUnlock }, set: { _ in }))"),
             "outside the fourteen forms"),
            ("the account header's flag read another way",
             good.replacingOccurrences(of: "isUltra: ultraStore?.isEnabled ?? false", with: "isUltra: ultraStore?.credits != nil"),
             "outside the fourteen forms"),
            ("the account header's flag a constant",
             good.replacingOccurrences(of: "isUltra: ultraStore?.isEnabled ?? false", with: "isUltra: true"),
             "outside the fourteen forms"),
            ("the account header's flag without the store's gate",
             good.replacingOccurrences(of: "isUltra: ultraStore?.isEnabled ?? false", with: "isUltra: ultraStore != nil"),
             "outside the fourteen forms"),
            ("the offer read as a required object",
             good.replacingOccurrences(of: "private var ultraOfferModel: UltraOfferModel?", with: "private var ultraOfferModel: UltraOfferModel"),
             "outside the fourteen forms"),
            ("the offer task asks for anything but the offer",
             good.replacingOccurrences(of: "settingsAppeared()", with: "buy()"), "outside the fourteen forms"),
            ("the offer task through a required read",
             good.replacingOccurrences(of: "ultraOfferModel?.settingsAppeared()", with: "ultraOfferModel.settingsAppeared()"),
             "outside the fourteen forms"),
            ("the offer model used to draw something",
             good.replacingOccurrences(of: "Section { Text(\"Queue\") }", with: "Text(ultraOfferModel?.displayPrice ?? \"\")"),
             "outside the fourteen forms"),
            ("a comment and a string are not code",
             good.replacingOccurrences(of: "Section { Text(\"Queue\") }", with: "// ultraTopicJumpNote\n Text(\"Ultra topics\")"), ""),
            ("PLANTED: the offer row built twice",
             good.replacingOccurrences(of: "Section { Text(\"Queue\") }", with: "UltraOfferRow()"), "UltraOfferRow is built 2 times"),
            ("PLANTED: the offer row never built",
             good.replacingOccurrences(of: "UltraOfferRow()", with: "EmptyView()"), "UltraOfferRow is built 0 times"),
            ("PLANTED: the offer row handed the store",
             good.replacingOccurrences(of: "UltraOfferRow()", with: "UltraOfferRow(store: ultraStore)"), "outside the fourteen forms"),
            ("PLANTED: the offer row handed the flag",
             good.replacingOccurrences(of: "UltraOfferRow()", with: "UltraOfferRow(enabled: ultraStore?.isEnabled == true)"),
             "outside the fourteen forms"),
            ("PLANTED: the offer row moved inside the flag, where a buyer never sees it",
             good.replacingOccurrences(of: "UltraOfferRow()", with: "EmptyView()")
                 .replacingOccurrences(of: "UltraAllowanceSettingsSection()", with: "UltraAllowanceSettingsSection()\n UltraOfferRow()"),
             "UltraOfferRow is built inside the braces"),
            ("PLANTED: the account section built twice",
             good.replacingOccurrences(of: "Section { Text(\"Queue\") }", with: "UltraAccountSettingsSection()"),
             "UltraAccountSettingsSection is built 2 times"),
            ("PLANTED: the account section never built",
             good.replacingOccurrences(of: "UltraAccountSettingsSection()", with: "EmptyView()"), "UltraAccountSettingsSection is built 0 times"),
            ("PLANTED: the account section moved inside the flag, where a signed-out listener never sees it",
             good.replacingOccurrences(of: "UltraAccountSettingsSection()", with: "EmptyView()")
                 .replacingOccurrences(of: "UltraAllowanceSettingsSection()", with: "UltraAllowanceSettingsSection()\n UltraAccountSettingsSection()"),
             "UltraAccountSettingsSection is built inside the braces"),
            ("PLANTED: the account section handed the store",
             good.replacingOccurrences(of: "UltraAccountSettingsSection()", with: "UltraAccountSettingsSection(store: ultraStore)"),
             "outside the fourteen forms"),
            // Delete Ultra history: its lapsed placement keeps its own gate, and the pane's copy the flag's.
            ("PLANTED: the lapsed account's history section drawn with no condition",
             good.replacingOccurrences(of: Self.lapsedHistoryBlock, with: Self.historyBuildLine),
             "is built outside the braces of both of its gates"),
            ("PLANTED: the lapsed account's history section under another condition",
             good.replacingOccurrences(of: Self.lapsedHistoryGate, with: "if showHistory {"),
             "UltraHistorySettingsSection is built 0 times inside the lapsed account's `if`"),
            ("PLANTED: the lapsed account's history section without the store's check",
             good.replacingOccurrences(of: Self.lapsedHistoryGate, with: "if ultraOfferModel?.activeAccountOffer?.ultraHistory == true {"),
             "outside the fourteen forms"),
            ("PLANTED: the lapsed account's history section with the flag on",
             good.replacingOccurrences(of: Self.lapsedHistoryGate, with: "if ultraStore?.isEnabled == true, ultraOfferModel?.activeAccountOffer?.ultraHistory == true {"),
             "outside the fourteen forms"),
            ("PLANTED: the history section built a third time",
             good.replacingOccurrences(of: "Section { Text(\"Queue\") }", with: Self.historyBuild), "UltraHistorySettingsSection is built 3 times, not twice"),
            ("PLANTED: the Ultra pane's history section gone",
             good.replacingOccurrences(of: "UltraGaugeSettingsSection()\n" + Self.historyBuildLine, with: "UltraGaugeSettingsSection()\n"),
             "UltraHistorySettingsSection is built 0 times inside the braces of `if ultraStore?.isEnabled == true`"),
            ("PLANTED: the lapsed account's history section gone",
             good.replacingOccurrences(of: Self.lapsedHistoryBlock, with: ""), "UltraHistorySettingsSection is built 1 times, not twice"),
            ("PLANTED: the lapsed account's history section moved inside the flag",
             good.replacingOccurrences(of: Self.lapsedHistoryBlock, with: "")
                 .replacingOccurrences(of: "UltraTopicSettingsSection()", with: "UltraTopicSettingsSection()\n" + Self.lapsedHistoryBlock),
             "inside both of its gates"),
            ("PLANTED: the history section handed the store",
             good.replacingOccurrences(of: "UltraGaugeSettingsSection()\n" + Self.historyBuildLine,
                                       with: "UltraGaugeSettingsSection()\n                    UltraHistorySettingsSection(purger: ultraStore?.purger)\n"),
             "outside the fourteen forms"),
            ("PLANTED: the header's flag line outside the resolve call",
             good.replacingOccurrences(of: "Section { Text(\"Queue\") }", with: "OtherHeader(\n    isUltra: ultraStore?.isEnabled ?? false\n)"),
             "outside the fourteen forms"),
        ]
        for row in rows {
            XCTAssertNotEqual(row.source, good, "\(row.name): the planted edit did not apply")
            let found = violations(row.source)
            if row.mentions.isEmpty {
                XCTAssertEqual(found, [], row.name)
            } else {
                XCTAssertTrue(found.contains { $0.contains(row.mentions) }, "\(row.name): \(found)")
            }
        }
    }

    // MARK: Positive controls

    func test_scanner_flagsEveryWayAViewCouldHoldTheStore() {
        func violations(_ path: String, _ source: String) -> Int {
            UltraSourceScan.environmentViolations(in: ScannedFile(path: path, source: source)).count
        }
        let view = "YourPods/YourPods/Views/SomeView.swift"
        let rows: [(name: String, path: String, source: String, count: Int)] = [
            ("a required environment object", view, "@Environment(UltraStore.self) private var store", 1),
            ("the moment player as one", view, "@Environment(UltraMomentPlayer.self) private var moments", 1),
            ("the optional key", view, "@Environment(\\.ultraStore) private var ultraStore", 0),
            ("a property named ultraStore from another key", view, "@Environment(\\.somethingElse) private var ultraStore\n@Environment(\\.ultraStore) private var other", 1),
            ("a typed property", view, "@Environment(\\.ultraStore) private var s\nlet ultraStore: UltraStore", 1),
            ("an argument label", view, "@Environment(\\.ultraStore) private var s\nUltraPageView(ultraStore: s)", 1),
            ("naming it with no environment read", view, "func f(_ x: Int) { _ = ultraStore }", 1),
            ("the object injection form", UltraSourceScan.appRoot, "v.environment(ultraStore)", 2),
            ("the app root's own forms", UltraSourceScan.appRoot, "@State private var ultraStore: UltraStore\n_ultraStore = State(initialValue: ultra)\nif newPhase == .active { ultraStore.scheduler.setForeground(true) }\nif newPhase == .background { ultraStore.scheduler.setForeground(false) }\nv.environment(\\.ultraStore, ultraStore)", 0),
            ("the app root reading it for UI", UltraSourceScan.appRoot, "@State private var ultraStore: UltraStore\nif ultraStore.isEnabled { Text(\"x\") }", 1),
            ("the app root passing it on", UltraSourceScan.appRoot, "let c = ChapterCoordinator(ultra: ultraStore)", 1),
            ("the store's own code", "YourPods/YourPods/State/Ultra/UltraStore.swift", "let ultraStore: UltraStore", 0),
            ("a comment and a string", view, "// @Environment(UltraStore.self) and ultraStore: x\nlet s = \"@Environment(UltraStore.self)\"", 0),
            ("the run player as a required environment object", view, "@Environment(UltraRunPlayer.self) private var run", 1),
            ("the run player as one, spaced out", view, "@Environment( UltraRunPlayer.self )\nprivate var run: UltraRunPlayer", 1),
            ("the run player's optional key", view, "@Environment(\\.ultraRun) private var run: UltraRunPlayer?", 0),
            ("the run player injected as an object", UltraSourceScan.appRoot, "let ultraPlayer: UltraRunPlayer\nv.environment(ultraRun)", 1),
            ("the run player injected as an object, named only ultraRun", UltraSourceScan.appRoot, "v.environment(ultraRun)", 1),
            ("the run player seeded through the key", UltraSourceScan.appRoot, "@State private var ultraRun: UltraRunPlayer\nv.environment(\\.ultraRun, ultraRun)", 0),
            ("a comment and a string naming the run player", view, "// @Environment(UltraRunPlayer.self)\nlet s = \"@Environment(UltraRunPlayer.self)\"", 0),
        ]
        for row in rows {
            XCTAssertEqual(violations(row.path, row.source), row.count, row.name)
        }
    }

    func test_scanner_readsEveryRenderContextConstruction() {
        func arguments(_ source: String) -> [String] {
            UltraSourceScan.renderContextArguments(in: ScannedFile(path: "F.swift", source: source))
        }
        XCTAssertEqual(arguments("let c = NavLayout.RenderContext(ultra: ultraStore?.isEnabled ?? false)"),
                       ["ultraStore?.isEnabled ?? false"])
        XCTAssertEqual(arguments("NavLayout.RenderContext(\n    ultra: true\n)"), ["true"])
        XCTAssertEqual(arguments("a(RenderContext(ultra: false)); b(RenderContext(ultra: x))"), ["false", "x"])
        XCTAssertEqual(arguments("struct RenderContext: Sendable { let ultra: Bool }\n// RenderContext(ultra: true)"), [])
    }

    // MARK: Pure: the entry is absent with the flag off

    func test_withTheFlagOff_noHomeSurfaceCarriesTheUltraAllowanceSection() {
        let off = NavLayout.RenderContext(ultra: false)
        let on = NavLayout.RenderContext(ultra: true)
        let seed = LayoutCatalog.homeSections
        let withoutIt = seed.filter { $0.type != "ultraAllowance" }
        XCTAssertNotEqual(seed.count, withoutIt.count, "precondition: the Home seed carries the section")
        XCTAssertTrue(HomeSectionResolver.sections(from: seed, context: on).contains { $0.type == "ultraAllowance" })
        XCTAssertTrue(HomeLayoutSettingsView.rows(layout: seed, groupNames: [:], context: on).contains { $0.item.type == "ultraAllowance" })
        XCTAssertEqual(HomeSectionResolver.sections(from: seed, context: off), HomeSectionResolver.sections(from: withoutIt, context: off))
        XCTAssertEqual(HomeLayoutSettingsView.rows(layout: seed, groupNames: [:], context: off).map(\.id),
                       HomeLayoutSettingsView.rows(layout: withoutIt, groupNames: [:], context: off).map(\.id))
    }

    func test_withTheFlagOff_noNavSurfaceCarriesAnUltraEntry() {
        let off = NavLayout.RenderContext(ultra: false)
        let on = NavLayout.RenderContext(ultra: true)
        let seed = LayoutCatalog.navItems
        let withoutUltra = seed.filter { $0.type != TabDestination.ultra.rawValue }
        XCTAssertNotEqual(seed.count, withoutUltra.count, "precondition: the nav seed carries the ultra entry")

        // With the flag on the entry is there: these are the controls for every absence below.
        XCTAssertTrue(NavLayout.renderable(seed, context: on).contains(.ultra))
        XCTAssertTrue(NavLayout.visibleTabs(from: seed, capped: nil, context: on).contains(.ultra))
        XCTAssertTrue(NavLayout.overflow(from: seed, capped: NavLayout.phoneCap, context: on).contains(.ultra),
                      "on an iPhone the sixth tab lands in the overflow")
        XCTAssertTrue(TabBarLayoutSettingsView.rows(layout: seed, context: on).contains { $0.item.type == "ultra" })

        // With it off the entry is gone, and has no residual effect: the result equals the layout without it.
        XCTAssertFalse(NavLayout.renderable(seed, context: off).contains(.ultra))
        XCTAssertFalse(RenderedTabs.initialDestinations(from: seed, context: off).contains(.ultra))
        for cap in [nil, NavLayout.phoneCap] as [Int?] {
            XCTAssertEqual(NavLayout.visibleTabs(from: seed, capped: cap, context: off),
                           NavLayout.visibleTabs(from: withoutUltra, capped: cap, context: off), "visibleTabs, cap \(String(describing: cap))")
            XCTAssertEqual(NavLayout.overflow(from: seed, capped: cap, context: off),
                           NavLayout.overflow(from: withoutUltra, capped: cap, context: off), "overflow, cap \(String(describing: cap))")
            XCTAssertFalse(NavLayout.visibleTabs(from: seed, capped: cap, context: off).contains(.ultra))
            XCTAssertFalse(NavLayout.overflow(from: seed, capped: cap, context: off).contains(.ultra))
            XCTAssertFalse(TabBarLayoutSettingsView.overflowRows(layout: seed, capped: cap, context: off)
                .contains { $0.item.type == "ultra" })
        }
        XCTAssertFalse(TabBarLayoutSettingsView.rows(layout: seed, context: off).contains { $0.item.type == "ultra" })
        XCTAssertEqual(TabBarLayoutSettingsView.rows(layout: seed, context: off).map(\.id),
                       TabBarLayoutSettingsView.rows(layout: withoutUltra, context: off).map(\.id))
    }
}

// MARK: - 5. No request to an Ultra route without the flag

/// Records the path (and, in a second list, the whole URL with its query) of every request that reaches the network layer
/// and answers 200: the vendored showcase fixture to `GET /ultra/showcase`, the vendored follows fixture to
/// `GET /ultra/follows`, a follow to `PUT`, `{"removed": true}` to `DELETE`, `{}` to anything else.
/// The shape of `SyncConflictFetchWireTests`' `MockURLProtocol`. Internal, not private, because
/// `UltraOnlyWireAllowListTests` drives the same harness. The recorders are lock-guarded `static let`s, so they
/// need no `nonisolated(unsafe)`.
final class RecordingURLProtocol: URLProtocol {
    /// One request as it reached the network layer: its method, its host, its path (no query), and whether it carried a bearer
    /// token.
    struct Request: Equatable, Sendable {
        let method: String
        let host: String
        let path: String
        let hasAuthorization: Bool
    }

    /// One request with what it carried: its decoded query items and its body, so a test can say which feed address,
    /// guid or audio address left the device, by value rather than by substring.
    struct Carried: Sendable {
        let method: String
        let host: String
        let path: String
        let query: [String: [String]]
        let body: Data

        /// "METHOD path?name=value&…", the query sorted, for an exact comparison of what a drive sent.
        var line: String {
            let pairs = query.keys.sorted().flatMap { name in query[name, default: []].map { "\(name)=\($0)" } }
            return pairs.isEmpty ? "\(method) \(path)" : "\(method) \(path)?\(pairs.joined(separator: "&"))"
        }

        /// Every string the request carried: each query value, and every string anywhere in a JSON body.
        var values: Set<String> {
            var found = Set(query.values.flatMap { $0 })
            func walk(_ value: Any) {
                if let string = value as? String { found.insert(string) }
                if let array = value as? [Any] { array.forEach(walk) }
                if let object = value as? [String: Any] { object.values.forEach(walk) }
            }
            if !body.isEmpty, let json = try? JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed]) { walk(json) }
            return found
        }
    }

    static let recorded = OSAllocatedUnfairLock<[String]>(initialState: [])
    static let recordedURLs = OSAllocatedUnfairLock<[String]>(initialState: [])
    static let recordedRequests = OSAllocatedUnfairLock<[Request]>(initialState: [])
    static let recordedCarried = OSAllocatedUnfairLock<[Carried]>(initialState: [])
    /// Answers a test scripted, by `"METHOD path"`, in place of the defaults below. Emptied by `reset()`.
    static let scripted = OSAllocatedUnfairLock<[String: Data]>(initialState: [:])
    /// Every request, in order, with its query and its body.
    static var carried: [Carried] { recordedCarried.withLock { $0 } }
    /// Answers `method path` with `json` until the next `reset()`.
    static func answer(_ method: String, _ path: String, with json: String) {
        scripted.withLock { $0["\(method) \(path)"] = Data(json.utf8) }
    }
    static var paths: [String] { recorded.withLock { $0 } }
    /// Every request, in order, with its method: what the Ultra-only allow-list (`UltraOnlyWire`) is checked against.
    static var requests: [Request] { recordedRequests.withLock { $0 } }
    static var ultraPaths: [String] { paths.filter { $0.contains("/ultra/") } }
    /// The whole URL of every Ultra request, query included, so a test can say which feed address left the device.
    static var ultraURLs: [String] { recordedURLs.withLock { $0 }.filter { $0.contains("/ultra/") } }
    static func reset() {
        recorded.withLock { $0.removeAll() }
        recordedURLs.withLock { $0.removeAll() }
        recordedRequests.withLock { $0.removeAll() }
        recordedCarried.withLock { $0.removeAll() }
        scripted.withLock { $0.removeAll() }
    }

    /// The request's body: URLSession hands a `URLProtocol` the body as `httpBodyStream`, never as `httpBody`.
    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let whole = request.url?.absoluteString ?? ""
        Self.recorded.withLock { $0.append(path) }
        Self.recordedURLs.withLock { $0.append(whole) }
        let entry = Request(method: request.httpMethod ?? "GET", host: request.url?.host ?? "", path: path,
                            hasAuthorization: request.value(forHTTPHeaderField: "Authorization") != nil)
        Self.recordedRequests.withLock { $0.append(entry) }
        var query: [String: [String]] = [:]
        for item in request.url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) })?.queryItems ?? [] {
            query[item.name, default: []].append(item.value ?? "")
        }
        let carried = Carried(method: entry.method, host: entry.host, path: path, query: query, body: Self.body(of: request))
        Self.recordedCarried.withLock { $0.append(carried) }
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.answer(method: request.httpMethod ?? "GET", path: url.path))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func answer(method: String, path: String) -> Data {
        if let scripted = scripted.withLock({ $0["\(method) \(path)"] }) { return scripted }
        if path.hasSuffix("/ultra/showcase") { return (try? UltraFixtures.data("ultra-showcase-response")) ?? Data("{}".utf8) }
        guard path.hasSuffix("/ultra/follows") else { return Data("{}".utf8) }
        switch method {
        case "GET": return (try? UltraFixtures.data("ultra-follows-response")) ?? Data("{}".utf8)
        case "PUT": return Data(#"{"feedUrl":"https://feeds.example.com/show.xml","createdAt":"2026-10-01T17:40:00Z","pausedSince":null}"#.utf8)
        case "DELETE": return Data(#"{"removed":true}"#.utf8)
        default: return Data("{}".utf8)
        }
    }
}

/// A scripted-nothing `UltraAPI`: it records the name of each method the store calls and throws.
actor RecordingUltraAPI: UltraAPI {
    struct Unscripted: Error {}
    private(set) var calls: [String] = []
    private let showcaseFeeds: [UltraShowcaseFeed]

    init(showcase: [UltraShowcaseFeed] = []) { showcaseFeeds = showcase }

    func unlock(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer {
        calls.append("unlock"); throw Unscripted()
    }
    func feedEpisodes(feedUrl: String) async throws -> UltraFeedEpisodes { calls.append("feedEpisodes"); throw Unscripted() }
    func episode(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer? {
        calls.append("episode"); throw Unscripted()
    }
    func requests(limit: Int) async throws -> UltraRequestsAnswer { calls.append("requests"); throw Unscripted() }
    func credits() async throws -> UltraCredits { calls.append("credits"); throw Unscripted() }
    func follows() async throws -> [UltraFollow] { calls.append("follows"); throw Unscripted() }
    func follow(feedUrl: String) async throws -> UltraFollow { calls.append("follow"); throw Unscripted() }
    func unfollow(feedUrl: String) async throws -> Bool { calls.append("unfollow"); throw Unscripted() }
    func clipPlayed(clipId: String, at: Date) async throws { calls.append("clipPlayed"); throw Unscripted() }
    func showcase() async throws -> [UltraShowcaseFeed] { calls.append("showcase"); return showcaseFeeds }
}

/// What can turn the flag on or leave it off.
private enum FlagState: CaseIterable {
    case neverAnswered           // no `/auth/session` answer, no account
    case answeredNo              // the session said `ultra: false`
    case answeredForAnotherAccount   // `ultra: true`, but for an account that is not the active one
    case on
}

/// One real `UltraStore` over injected parts, built the way every store test in this repo builds it:
/// the scheduler's sleeper throws, `scheduler.refresh` stays nil, and each action is awaited directly, so no
/// loop runs and no real time passes.
@MainActor
struct StoreRig {
    static let feedUrl = "https://feeds.example.com/show.xml"
    static let audioUrl = "https://cdn.example.com/ep1.mp3"
    static let account = "listener@example.com"

    let store: UltraStore
    let scheduler: UltraRefreshScheduler
    let suite: String
    let defaults: UserDefaults

    /// - Parameters:
    ///   - library: the store's library; the rig's one show unless a test names more (such as a four-podcast library).
    ///   - recordsTierVerdict: the store's mode input, as the app wires it (`ultraOnlyAccount == nil`); today's default otherwise.
    init(api: @escaping () -> (any UltraAPI)?, library: [UltraLibraryEntry] = [UltraLibraryEntry(url: StoreRig.feedUrl, title: "Show")],
         recordsTierVerdict: @escaping () -> Bool = { true }) throws {
        let suite = "UltraNoRequestWithoutFlagGuardTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let scheduler = UltraRefreshScheduler(sleep: { _ in throw CancellationError() })
        self.suite = suite
        self.defaults = defaults
        self.scheduler = scheduler
        self.store = UltraStore(
            api: api,
            library: { library },
            isConnected: { true },
            settingsManager: SettingsManager(defaults: defaults),
            subscriptionManager: SubscriptionManager(),
            scheduler: scheduler,
            defaults: defaults,
            recordsTierVerdict: recordsTierVerdict)
    }

    func removeSuite() { defaults.removePersistentDomain(forName: suite) }

    fileprivate func set(_ state: FlagState) {
        switch state {
        case .neverAnswered:
            break
        case .answeredNo:
            store.accountDidChange(to: Self.account)
            store.advisoryDidChange(isUltra: false, account: Self.account)
        case .answeredForAnotherAccount:
            store.accountDidChange(to: Self.account)
            store.advisoryDidChange(isUltra: true, account: "someone.else@example.com")
        case .on:
            store.accountDidChange(to: Self.account)
            store.advisoryDidChange(isUltra: true, account: Self.account)
        }
    }

    func subject() throws -> UltraSubject {
        try XCTUnwrap(UltraSubject(podcastUrl: Self.feedUrl, guid: "ep-1", audioUrl: Self.audioUrl))
    }
}

/// Every Ultra entry point that could ask the server for something.
enum DrivenEntryPoint: CaseIterable {
    case refresh, loadFeed, loadEpisode
    /// Structural, not gate evidence: in the flag-off runs (`drive`) this entry point cannot fail, because a disabled store holds
    /// no rows, so it returns at the row lookup whatever its own `isEnabled` guard does. The gate's teeth are `UltraFilesGateTests`'
    /// construct-scoped scan and the flag-on controls.
    case prepareFiles
    case unlock, follow, unfollow
    /// The unthrottled read after a ready unlock answer or a stale vote (ratings, the sync contract traps 1 and 2).
    case reread
    /// The showcase list: the one Ultra route a YourPods account without Ultra may ask, once per session
    /// answer for the active account.
    case showcase

    /// The podcast-level entry points (`loadFeed`, follow, unfollow) act on the subject's podcast.
    @MainActor func run(on store: UltraStore, subject: UltraSubject) async {
        switch self {
        case .refresh: await store.refresh()
        case .loadFeed: await store.loadFeed(feedUrl: subject.podcastUrl, fresh: true)
        case .loadEpisode: await store.loadEpisode(subject)
        case .prepareFiles: await store.prepareUltraFiles(subject: subject)
        case .unlock: await store.unlock(subject)
        case .follow: await store.setFollowing(feedUrl: subject.podcastUrl, on: true)
        case .unfollow: await store.setFollowing(feedUrl: subject.podcastUrl, on: false)
        case .reread: await store.rereadEpisode(subject)
        case .showcase: await store.refreshShowcase()
        }
    }
}

/// With the session flag off, nothing may ask an Ultra route for anything. This is the
/// runtime half of the dark gate: a real `YourPodsProClient` over a recording `URLProtocol`, and a second
/// run over a recording `UltraAPI` actor that sees the store's calls before they reach the client.
///
/// `kick()` is a no-op here by construction, not by the flag: `scheduler.refresh` is nil, so an ask runs
/// nothing. What stops a real kick is `isRunning`, which only an enabling `reevaluate()` sets; that is what
/// the scheduler assertions below pin.
@MainActor
final class UltraNoRequestWithoutFlagGuardTests: XCTestCase {

    private func recordingClient() -> YourPodsProClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecordingURLProtocol.self]
        RecordingURLProtocol.reset()
        return YourPodsProClient(baseUrl: "https://api.yourpods.app",
                                 authProvider: StubAuthProvider(),
                                 session: URLSession(configuration: config))
    }

    private func realClientRig() throws -> StoreRig {
        let client = recordingClient()
        return try StoreRig(api: { client })
    }

    /// Every entry point, on `subject` (the rig's show by default), then the scheduler's own triggers.
    private func drive(_ rig: StoreRig, subject chosen: UltraSubject? = nil) async throws {
        let subject = try chosen ?? rig.subject()
        rig.store.reevaluate()
        for entryPoint in DrivenEntryPoint.allCases {
            await entryPoint.run(on: rig.store, subject: subject)
        }
        rig.scheduler.kick()
        rig.scheduler.setForeground(false)
        rig.scheduler.setForeground(true)
        for _ in 0..<20 { await Task.yield() }   // let any fire-and-forget task show itself
    }

    /// The refusal bodies come from the vendored server fixture, so these are the shapes the server sends.
    private func refusalInfo(_ name: String) throws -> PaymentRequiredInfo {
        let refusals = try XCTUnwrap(try UltraFixtures.object("ultra-refusals")["refusals"] as? [String: Any])
        let entry = try XCTUnwrap(refusals[name] as? [String: Any])
        let body = try JSONSerialization.data(withJSONObject: try XCTUnwrap(entry["body"]))
        return try JSONDecoder().decode(PaymentRequiredInfo.self, from: body)
    }

    // MARK: The guard

    func test_everyEntryPoint_sendsNothingToAnUltraRoute_whenTheFlagIsOff() async throws {
        for state in FlagState.allCases where state != .on {
            let rig = try realClientRig()
            defer { rig.removeSuite() }
            rig.set(state)
            XCTAssertFalse(rig.store.isEnabled, "precondition, \(state): the flag must be off")
            try await drive(rig)
            XCTAssertEqual(RecordingURLProtocol.ultraPaths, state == .answeredNo ? ["/api/yourpods/ultra/showcase"] : [],
                           "\(state): with the flag off only the showcase list may be asked, and only after a session answer for the active YourPods account")
            XCTAssertFalse(RecordingURLProtocol.ultraURLs.contains { $0.contains(Self.showFeedQuery) },
                           "\(state): the rig's show is not a showcase feed, so its address never leaves the device with the flag off")
            XCTAssertFalse(rig.scheduler.isRunning, "\(state): the scheduler started with the flag off, so a kick would ask")
        }
    }

    /// The rig's show as `loadFeed` and the episode read would put it on the wire.
    private static let showFeedQuery = "feedUrl=https%3A%2F%2Ffeeds.example.com%2Fshow.xml"

    func test_theStoreNeverCallsItsAPI_whenTheFlagIsOff() async throws {
        for state in FlagState.allCases where state != .on {
            let api = RecordingUltraAPI()
            let rig = try StoreRig(api: { api })
            defer { rig.removeSuite() }
            rig.set(state)
            XCTAssertFalse(rig.store.isEnabled, "precondition, \(state): the flag must be off")
            try await drive(rig)
            let calls = await api.calls
            XCTAssertEqual(calls, state == .answeredNo ? ["showcase"] : [],
                           "\(state): with the flag off the store may call only the showcase list, and only after a session answer for the active account")
        }
    }

    /// A profile without a YourPods client and with no Ultra-only account (Vault, Nextcloud, gPodder) sends nothing to any Ultra
    /// route, even after the YourPods account it replaced had read a showcase list naming the very feed it then drives.
    /// Assertion 1: the account is the one the resolver gives with the mode absent, nil. Its
    /// partner, assertion 2 (an Ultra-only account sends only the allow-list), is `UltraOnlyWireAllowListTests`.
    func test_vaultNextcloudAndGPodderProfiles_withNoUltraOnlyAccount_sendNothingToAnyUltraRoute_evenAfterAShowcaseListWasRead() async throws {
        @MainActor final class Profile { var client: YourPodsProClient? }
        let rows: [(name: String, active: ServerProfile?)] = [
            ("vault", UltraOnlyWireWorld.vault), ("nextcloud", UltraOnlyWireWorld.gPodder), ("gpodder", UltraOnlyWireWorld.gPodderNet),
            ("no active profile", nil),
        ]
        for row in rows {
            let saved = [row.active].compactMap { $0 } + [UltraOnlyWireWorld.yourPods]
            let resolver = UltraOnlyWireWorld(active: row.active, saved: saved, mode: nil).resolver()
            XCTAssertNil(resolver.accountKey, "\(row.name): with the mode absent the resolver gives no Ultra account")
            XCTAssertNil(resolver.ultraAPI(), "\(row.name): with the mode absent the resolver hands out no Ultra client")
            XCTAssertNil(resolver.voteAPI(), "\(row.name): with the mode absent the resolver hands out no ratings client")
            let profile = Profile()
            profile.client = recordingClient()
            // The store reads the profile's own YourPods client while it has one, then whatever the resolver hands out.
            let rig = try StoreRig(api: { profile.client ?? resolver.ultraAPI() })
            defer { rig.removeSuite() }
            rig.set(.answeredNo)
            await rig.store.refreshShowcase()
            XCTAssertEqual(rig.store.showcaseFeeds.count, 1, "precondition, \(row.name): the YourPods account read the fixture's list")
            let showcase = try XCTUnwrap(UltraSubject(podcastUrl: rig.store.showcaseFeeds.first?.feedUrl, guid: "ep-1",
                                                      audioUrl: StoreRig.audioUrl))
            RecordingURLProtocol.reset()

            profile.client = nil
            rig.store.accountDidChange(to: resolver.accountKey)
            rig.store.advisoryDidChange(isUltra: false, account: resolver.accountKey)
            try await drive(rig, subject: showcase)

            XCTAssertEqual(RecordingURLProtocol.ultraPaths, [], "\(row.name): an Ultra route was asked without a YourPods client")
            XCTAssertEqual(rig.store.showcaseFeeds, [], "\(row.name): the list went with the account")
        }
    }

    /// A listed feed opens the two reads and nothing else: no unlock, follow, poll, allowance or done mark.
    func test_aShowcaseFeed_opensOnlyTheReads_whenTheFlagIsOff() async throws {
        let api = RecordingUltraAPI(showcase: [UltraShowcaseFeed(feedUrl: StoreRig.feedUrl, title: "Show")])
        let rig = try StoreRig(api: { api })
        defer { rig.removeSuite() }
        rig.set(.answeredNo)
        XCTAssertFalse(rig.store.isEnabled, "precondition: the flag is off")
        await rig.store.refreshShowcase()
        try await drive(rig)
        let calls = await api.calls
        XCTAssertTrue(Set(calls).isSubset(of: ["showcase", "feedEpisodes", "episode"]), "a showcase feed opened a paid route: \(calls)")
        XCTAssertTrue(calls.contains("feedEpisodes"), "the listed feed is read with the flag off: \(calls)")
        XCTAssertFalse(rig.scheduler.isRunning, "a showcase feed never starts the poll")
    }

    func test_theThree402Shapes_sendNothing_andEnableNothing_whenTheFlagIsOff() async throws {
        let rig = try realClientRig()
        defer { rig.removeSuite() }
        let subject = try rig.subject()
        let ultraRequired = try refusalInfo("ultra_required")
        let exhausted = UltraCreditsRefusal(try refusalInfo("credits_exhausted"))
        let errors: [YourPodsProError] = [.ultraRequired(ultraRequired), .ultraCreditsExhausted(exhausted),
                                          .subscriptionRequired(nil)]
        let contexts: [UltraCallContext] = [.read, .unlock(subject.keys[0]), .follow(feedKey: subject.feedKey),
                                            .showcase(feedKey: nil), .showcase(feedKey: subject.feedKey)]
        for error in errors {
            for context in contexts {
                // A showcase call carries the showcase epoch; with `epoch` the handler would drop it and the row would prove nothing.
                if case .showcase = context {
                    rig.store.handle(error, startedIn: rig.store.showcaseEpoch, context: context)
                } else {
                    rig.store.handle(error, startedIn: rig.store.epoch, context: context)
                }
            }
        }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(RecordingURLProtocol.ultraPaths, [])
        XCTAssertFalse(rig.store.isEnabled)
        XCTAssertFalse(rig.scheduler.isRunning)
    }

    /// The done-mark outbox is the one Ultra writer that does not go through the store, so it gets its own run
    /// of the guard: built as the app root builds it (the store's flag as `isEnabled`), over the same recording client, with a
    /// mark already queued. The account is fixed, so the flag is the only thing that can hold the mark back.
    private func doneMarkOutbox(_ rig: StoreRig) -> UltraPlayedOutbox {
        UltraPlayedOutbox(defaults: rig.defaults, account: { StoreRig.account }, isEnabled: { [store = rig.store] in store.isEnabled })
    }

    func test_theDoneMarkOutbox_sendsNothingToAnUltraRoute_whenTheFlagIsOff() async throws {
        let moment = "ultra-moment:0f4c1c2e-7f6b-4c2a-9c3e-2b7d1f0a9e11"
        let topic = "ultra-topic:6d2f1b4e-0c3a-4f7e-9a1b-5e8c2d7f3a10"
        for state in FlagState.allCases where state != .on {
            let client = recordingClient()
            let rig = try StoreRig(api: { client })
            defer { rig.removeSuite() }
            rig.set(state)
            XCTAssertFalse(rig.store.isEnabled, "precondition, \(state): the flag must be off")
            let outbox = doneMarkOutbox(rig)
            outbox.record(clipId: moment)
            XCTAssertEqual(outbox.pending.map(\.clipId), [moment], "precondition, \(state): a mark is waiting")

            await outbox.drain(using: client)
            await outbox.recordAndSend(clipId: topic, account: StoreRig.account, using: client).value
            for _ in 0..<20 { await Task.yield() }

            XCTAssertEqual(RecordingURLProtocol.ultraPaths, [], "\(state): a done mark was posted with the flag off")
            XCTAssertEqual(outbox.pending.map(\.clipId), [moment, topic], "\(state): the marks wait for the flag")
        }
    }

    /// The same run with the flag on reaches the route, so the zero above is a measurement and not an outbox that never posts.
    func test_theDoneMarkOutbox_reachesTheClipsPlayedRoute_whenTheFlagIsOn() async throws {
        let client = recordingClient()
        let rig = try StoreRig(api: { client })
        defer { rig.removeSuite() }
        rig.set(.on)
        XCTAssertTrue(rig.store.isEnabled, "precondition: the flag is on")
        let outbox = doneMarkOutbox(rig)
        outbox.record(clipId: "ultra-moment:0f4c1c2e-7f6b-4c2a-9c3e-2b7d1f0a9e11")
        RecordingURLProtocol.reset()   // setup must not be what the assertion measures

        await outbox.drain(using: client)

        XCTAssertEqual(RecordingURLProtocol.ultraPaths, ["/api/yourpods/ultra/clips/played"])
        XCTAssertEqual(outbox.pending, [], "the 200 answer dropped the entry")
    }

    private typealias Site = UltraSourceScan.Site

    private static let voteTarget = UltraVoteTarget(feedUrl: "https://feeds.example.com/show.xml", guid: "ep-412", enclosureUrl: nil, generation: 1, kind: .summary)

    /// The vote outbox is the second Ultra writer outside the store, so it gets its own run of the guard, built as the app root builds it.
    private func voteOutbox(_ rig: StoreRig) -> UltraVoteOutbox {
        UltraVoteOutbox(book: UltraVoteBook(defaults: rig.defaults, account: { StoreRig.account }),
                        isEnabled: { [store = rig.store] in store.isEnabled })
    }

    func test_theVoteOutbox_sendsNothingToAnUltraRoute_whenTheFlagIsOff() async throws {
        for state in FlagState.allCases where state != .on {
            let client = recordingClient()
            let rig = try StoreRig(api: { client })
            defer { rig.removeSuite() }
            rig.set(state)
            XCTAssertFalse(rig.store.isEnabled, "precondition, \(state): the flag must be off")
            let outbox = voteOutbox(rig)
            outbox.book.chooseUp(on: Self.voteTarget, shownLanguage: nil)
            await outbox.drain(using: client)
            for _ in 0..<20 { await Task.yield() }
            XCTAssertEqual(RecordingURLProtocol.ultraPaths, [], "\(state): a vote was sent with the flag off")
            XCTAssertEqual(outbox.book.pendingVotes(account: StoreRig.account).count, 1, "\(state): the vote waits for the flag")
        }
    }

    func test_theVoteOutbox_reachesTheFeedbackRoute_whenTheFlagIsOn() async throws {
        let client = recordingClient()
        let rig = try StoreRig(api: { client })
        defer { rig.removeSuite() }
        rig.set(.on)
        let outbox = voteOutbox(rig)
        outbox.book.chooseUp(on: Self.voteTarget, shownLanguage: nil)
        RecordingURLProtocol.reset()
        await outbox.drain(using: client)
        XCTAssertEqual(RecordingURLProtocol.ultraPaths, ["/api/yourpods/ultra/feedback"])
        XCTAssertEqual(outbox.book.pendingVotes(account: StoreRig.account), [], "the recorder's `{}` is unreadable, so the vote is settled, not resent")
    }

    /// The thumbs row is the only writer of a vote, and the drain the only sender. A read never writes one and nothing else calls the route.
    /// The book's owed writers are the four methods that fire `onWrite`: `cast` (a thumbs-up on its tap, a thumbs-down on
    /// Send with its reason), `setReason` (Send on a stored vote's reason), `clear` (the dated DELETE, on a tap) and `chooseUp`, which no
    /// production code calls (the outbox's tests do). Each writer is pinned on its own, so neither a new call site nor one writer swapped
    /// for another passes, and a fifth `onWrite` in the book is a fifth writer that fails until it gets its own row.
    /// The Ultra-only facade's `submitVote` forwards the drain's call to the client it wraps: the same send, not a new one.
    func test_onlyTheThumbsRowWritesAVote_andOnlyTheDrainSendsOne() throws {
        let files = try UltraSourceScan.productionFiles()
        let row = "YourPods/YourPods/Views/Ultra/UltraRatingRow.swift"
        let book = "YourPods/YourPods/State/Ultra/UltraVoteBook.swift"
        let fires = UltraSourceScan.hits(of: UltraSourceScan.voteWriteFired, containing: ["onWrite"], in: files).mapValues(\.count)
        XCTAssertEqual(UltraSourceScan.differences(found: fires, expected: [
            Site(file: book, construct: "chooseUp"): 1, Site(file: book, construct: "setReason"): 1,
            Site(file: book, construct: "cast"): 1, Site(file: book, construct: "clear"): 1,
        ]), [], "the book's owed writers are exactly these four; a new method that fires `onWrite` is a new writer and needs its own row below")
        let expected: [String: [Site: Int]] = [
            "chooseUp": [:],
            "cast": [Site(file: row, construct: "choose"): 1, Site(file: row, construct: "send"): 1],
            "setReason": [Site(file: row, construct: "send"): 1],
            "clear": [Site(file: row, construct: "choose"): 1],
        ]
        let writes = UltraSourceScan.voteWriteSites(in: files)
        XCTAssertEqual(Set(writes.keys), Set(expected.keys), "every owed writer has its own row")
        for (writer, sites) in expected {
            XCTAssertEqual(UltraSourceScan.differences(found: writes[writer] ?? [:], expected: sites), [],
                           "`\(writer)`: only the thumbs row writes a vote, from a thumb's tap (`choose`) and from Send (`send`)")
        }
        let sends = UltraSourceScan.hits(of: #"\.submitVote\s*\("#, containing: ["submitVote"], in: files).mapValues(\.count)
        XCTAssertEqual(UltraSourceScan.differences(found: sends, expected: [
            Site(file: "YourPods/YourPods/State/Ultra/UltraVoteOutbox.swift", construct: "drain"): 1,
            Site(file: "YourPods/YourPods/Networking/UltraAccountClient.swift", construct: "submitVote"): 1,
        ]), [])
    }

    // MARK: Positive controls

    /// The writer scan finds each writer's calls by method, dotted, bare and split over two lines, and skips declarations, comments,
    /// strings and other types' `clear`s; the `onWrite` scan finds a fifth writer in the book.
    func test_scanner_findsEveryVoteWriterCall_byMethod_andSkipsOtherClears() {
        let path = "YourPods/YourPods/Views/Rogue.swift"
        let source = """
        struct Row {
            func choose() async {
                votes.clear(target)
                votes.cast(.up, comment: nil, on: target, shownLanguage: nil)
                relevance?.clear()
                QueueRemovalHoldout.clear(owner: id, from: defaults)
                _ = await dependencies.clear(account, purgedAt)
                // votes.setReason(text, for: target)
                let s = "votes.chooseUp(on: target, shownLanguage: nil)"
            }
            func elsewhere() {
                book.chooseUp(on: target, shownLanguage: nil)
                book.setReason(
                    text, for: target)
                book.clear(
                    target)
            }
        }
        final class UltraVoteBook {
            func cast(_ rating: UltraRating, comment: String?, on target: UltraVoteTarget, shownLanguage: String?) {}
            func clear(_ target: UltraVoteTarget) {}
            func toggle(_ target: UltraVoteTarget) {
                cast(.down, comment: "x", on: target, shownLanguage: nil)
                onWrite?()
            }
        }
        """
        let files = [ScannedFile(path: path, source: source)]
        XCTAssertEqual(UltraSourceScan.voteWriteSites(in: files), [
            "chooseUp": [Site(file: path, construct: "elsewhere"): 1],
            "setReason": [Site(file: path, construct: "elsewhere"): 1],
            "cast": [Site(file: path, construct: "choose"): 1, Site(file: path, construct: "toggle"): 1],
            "clear": [Site(file: path, construct: "choose"): 1, Site(file: path, construct: "elsewhere"): 1],
        ])
        XCTAssertEqual(UltraSourceScan.hits(of: UltraSourceScan.voteWriteFired, containing: ["onWrite"], in: files).mapValues(\.count),
                       [Site(file: path, construct: "toggle"): 1])
    }

    /// The recorder sees an Ultra route when one is asked, so the zero above is a measurement.
    func test_theRecorder_seesAnUltraRoute_whenOneIsAsked() async throws {
        let client = recordingClient()
        _ = try? await client.credits()
        XCTAssertEqual(RecordingURLProtocol.ultraPaths, ["/api/yourpods/ultra/credits"])
    }

    /// Each entry point is live in this harness: with the flag on, it reaches an Ultra route. Without this, an
    /// entry point that returned early for an unrelated reason would make the guard above pass for it.
    func test_eachEntryPoint_reachesAnUltraRoute_whenTheFlagIsOn() async throws {
        for entryPoint in DrivenEntryPoint.allCases {
            // `prepareUltraFiles` reads only for a ready row without results, and the recording client holds no row. Its positive
            // control is `UltraStoreReadsAndActionsTests.test_prepareUltraFiles_readsTheEpisode_forAReadyRowWithoutResults_once`.
            if entryPoint == .prepareFiles { continue }
            let rig = try realClientRig()
            defer { rig.removeSuite() }
            rig.set(.on)
            XCTAssertTrue(rig.store.isEnabled, "precondition: the flag is on")
            XCTAssertTrue(rig.scheduler.isRunning, "precondition: enabling starts the scheduler")
            // Unfollow is exercised against a store that knows the follow, the realistic case.
            if entryPoint == .unfollow { await rig.store.refresh() }
            RecordingURLProtocol.reset()   // setup must not be what the assertion measures
            await entryPoint.run(on: rig.store, subject: try rig.subject())
            XCTAssertFalse(RecordingURLProtocol.ultraPaths.isEmpty, "\(entryPoint) sent nothing to an Ultra route with the flag on")
            if entryPoint == .showcase {
                XCTAssertEqual(RecordingURLProtocol.ultraPaths, ["/api/yourpods/ultra/showcase"], "the showcase entry point asks the list")
            }
            // The flag-off runs assert the show's address never appears in `ultraURLs`; this proves the recorder sees it when sent.
            if entryPoint == .loadFeed {
                XCTAssertTrue(RecordingURLProtocol.ultraURLs.contains { $0.contains(Self.showFeedQuery) },
                              "the recorder sees the show's encoded address: \(RecordingURLProtocol.ultraURLs)")
            }
        }
    }

    func test_theRecordingAPI_seesTheStoresCalls_whenTheFlagIsOn() async throws {
        let api = RecordingUltraAPI()
        let rig = try StoreRig(api: { api })
        defer { rig.removeSuite() }
        rig.set(.on)
        await rig.store.refresh()
        let calls = await api.calls
        XCTAssertEqual(Set(calls), ["requests", "credits", "follows"])
    }
}

// MARK: - 6. Only QueueClipDeclaration declares clips or topics

/// `clips` and `topics` on the queue sync are top-level booleans that tell the server this client can hold
/// clip and topic rows in Up Next; `topics` without `clips` is a `400`. iOS is a
/// non-declaring client until `QueueClipDeclaration` exists, so no production Swift may spell either one:
/// not as a query item (`clips=1`), not as a JSON key literal (`"clips"`), and not as a labelled Bool
/// argument (`clips: true`). A declaration that slips in elsewhere makes the server send rows this app
/// cannot hold. Unlike the other guards' scans this one reads string literals (comments are still blanked):
/// the declaration is a string. Hits are named by their enclosing function or computed property, so an
/// allowance is a construct, never a file.
final class UltraClipsDeclarationGuardTests: XCTestCase {

    fileprivate typealias Site = UltraSourceScan.Site

    /// The ways a declaration is spelled, ICU regular expressions, case-sensitive.
    private static let patterns = [
        #"clips=1"#,
        #"topics=1"#,
        #""clips""#,
        #""topics""#,
        #"\bclips: (Bool|true)\b"#,
        #"\btopics: (Bool|true)\b"#,
    ]

    /// Where a declaration may be spelled: the stored properties, the declared value and the pull query of the one type that
    /// owns them. The scanner names a stored property's hit by its type body, `<type>`. Adding to this set is a deliberate act.
    fileprivate static let expectedSites: Set<Site> = [
        Site(file: "YourPods/YourPods/Networking/QueueClipDeclaration.swift", construct: "<type>"),
    ]

    /// The one pre-existing hit on the untouched tree, pinned by the exact count at its construct. It is the
    /// decoder of the Ultra episode RESPONSE reading its `topics` array (`UltraEpisodeState.init(from:)`:
    /// `topics: c.lenientList(UltraTopic.self, "topics", what: "topic")`). It is never sent, so it is not a
    /// declaration (only declarations are policed). The scanner names a hit by `func` or computed
    /// property, so an `init` reports its type body as `<type>`: a second hit anywhere in that construct, a
    /// hit anywhere else, or this hit vanishing (a stale pin would absorb a later declaration in its place)
    /// all fail the test. This is not an `expectedSites` row and must never become one.
    fileprivate static let knownResponseKeySites: [Site: Int] = [
        Site(file: "YourPods/YourPods/Models/Ultra/UltraModels.swift", construct: "<type>"): 1,
    ]

    private enum ScanError: Error { case lineCountMismatch(String) }

    // MARK: The scan

    /// `source` with comments blanked and string literals kept, one entry per source line.
    private static func maskedLines(of source: String) -> [String] {
        String(SourceScanning.masked(source, keepStrings: true)).components(separatedBy: "\n")
    }

    /// The 0-based indices of `lines` that match any of `patterns`.
    private static func hitIndices(in lines: [String], matching patterns: [String]) -> [Int] {
        lines.indices.filter { index in
            patterns.contains { lines[index].range(of: $0, options: .regularExpression) != nil }
        }
    }

    /// The 1-based lines of `source` that match any declaration pattern, or only `only` when given.
    private static func hitLines(in source: String, only pattern: String? = nil) -> [Int] {
        hitIndices(in: maskedLines(of: source), matching: pattern.map { [$0] } ?? patterns).map { $0 + 1 }
    }

    /// Every declaration-pattern line in `files`, counted per (file, construct). The match runs on the
    /// comments-blanked, strings-kept text; the construct comes from the strings-blanked code at the same
    /// line index (both keep every newline).
    private static func declarationCounts(in files: [ScannedFile]) throws -> [Site: Int] {
        var counts: [Site: Int] = [:]
        for file in files where file.source.contains("clips") || file.source.contains("topics") {
            let masked = maskedLines(of: file.source)
            let code = UltraSourceScan.codeLines(of: file.source)
            guard masked.count == code.count else { throw ScanError.lineCountMismatch(file.path) }
            for index in hitIndices(in: masked, matching: patterns) {
                counts[Site(file: file.path, construct: UltraSourceScan.construct(ofLine: index, in: code)), default: 0] += 1
            }
        }
        return counts
    }

    /// The sites whose hit count is not exactly their pinned count (0 when not pinned): a hit nowhere
    /// pinned, a pinned site with more hits, and a pinned site with none.
    private static func unaccountedSites(counts: [Site: Int], pinned: [Site: Int]) -> Set<Site> {
        Set(counts.keys).union(pinned.keys).filter { counts[$0, default: 0] != pinned[$0, default: 0] }
    }

    // MARK: The guard

    func test_clipDeclarationTokens_appearOnlyInQueueClipDeclaration() throws {
        let counts = try Self.declarationCounts(in: try UltraSourceScan.productionFiles())
        let found = Self.unaccountedSites(counts: counts, pinned: Self.knownResponseKeySites)
        let detail = found.sorted { $0.description < $1.description }.map {
            "\($0) (\(counts[$0, default: 0]) hits, pinned \(Self.knownResponseKeySites[$0, default: 0]))"
        }
        XCTAssertEqual(found, Self.expectedSites,
            "clips/topics declarations belong only to QueueClipDeclaration. Found: \(detail)")
    }

    // MARK: The declaration file

    private static let declarationFile = "YourPods/YourPods/Networking/QueueClipDeclaration.swift"

    /// The names of the types, extensions and aliases declared at the top level of `source`, and the top-level
    /// functions and variables it declares (as `func name` / `let name`), from its comments-and-strings-blanked code.
    private static func topLevelDeclarations(of source: String) -> [String] {
        let pattern = #"^(?:(?:public|internal|fileprivate|private|final)\s+)*(struct|enum|class|actor|protocol|extension|typealias|func|let|var)\s+([A-Za-z_][A-Za-z0-9_]*)"#
        return UltraSourceScan.codeLines(of: source).compactMap { line in
            guard let range = line.range(of: pattern, options: .regularExpression) else { return nil }
            let words = line[range].split(whereSeparator: { $0.isWhitespace }).map(String.init)
            return words.suffix(2).joined(separator: " ")
        }
    }

    func test_theDeclarationFile_declaresOnlyQueueClipDeclaration() throws {
        let file = try XCTUnwrap(try UltraSourceScan.productionFiles().first { $0.path == Self.declarationFile },
                                 "\(Self.declarationFile) is gone: the guard's one expected site would be a stale pin")
        XCTAssertEqual(Self.topLevelDeclarations(of: file.source), ["struct QueueClipDeclaration"],
                       "the declaration file declares its type and nothing else: another declaration could spell the keys outside the type")
    }

    func test_theDeclarationFileScan_seesEveryKindOfTopLevelDeclaration() {
        let probe = """
        // struct InAComment {}
        struct A {
            let inside = 1
        }
        private final class B {}
        extension A {}
        let c = "struct InAString"
        func d() {}
        var e = 0
        public enum F {}
        """
        XCTAssertEqual(Self.topLevelDeclarations(of: probe),
                       ["struct A", "class B", "extension A", "let c", "func d", "var e", "enum F"])
    }

    // MARK: Positive controls

    /// Seven lines: a comment that must not match, then one line per pattern, in pattern order.
    private static let probe = """
    // "clips" clips=1 topics=1
    let a = "?clips=1"
    let b = "&topics=1"
    let c = "clips"
    let d = "topics"
    func e(clips: Bool) {}
    f(topics: true)
    """

    func test_theScan_seesStringsAndDeclarations() {
        // A probe source run through the same matcher: one hit per pattern, none from a comment.
        XCTAssertEqual(Self.hitLines(in: Self.probe), [2, 3, 4, 5, 6, 7])
        // Each pattern fires on its own line only, so none of the six is carried by another.
        XCTAssertEqual(Self.patterns.map { Self.hitLines(in: Self.probe, only: $0) }, [[2], [3], [4], [5], [6], [7]])
    }

    func test_theScan_ignoresCommentsAndOrdinaryClipsAndTopicsNames() {
        let source = """
        // let q = "?clips=1&topics=1"
        /* "clips" "topics" clips: true */
        var clips: [QueueClip] = []
        let topics: [UltraTopic] = []
        let kind = "clipsTopic"
        """
        XCTAssertEqual(Self.hitLines(in: source), [])
    }

    func test_theScan_namesTheEnclosingFunction() throws {
        let source = """
        struct Client {
            func send() {
                let q = "?clips=1"
            }
            func decode() {
                // "topics" in a comment
                let k = "topics"
            }
        }
        """
        let counts = try Self.declarationCounts(in: [ScannedFile(path: "Client.swift", source: source)])
        XCTAssertEqual(counts, [
            Site(file: "Client.swift", construct: "send"): 1,
            Site(file: "Client.swift", construct: "decode"): 1,
        ])
    }

    func test_thePin_failsOnASecondHit_aHitElsewhere_andAVanishedHit() {
        let pinnedSite = Site(file: "A.swift", construct: "<type>")
        let elsewhere = Site(file: "B.swift", construct: "send")
        let pin = [pinnedSite: 1]
        XCTAssertEqual(Self.unaccountedSites(counts: [pinnedSite: 1], pinned: pin), [])
        XCTAssertEqual(Self.unaccountedSites(counts: [pinnedSite: 2], pinned: pin), [pinnedSite], "a second hit in the pinned construct")
        XCTAssertEqual(Self.unaccountedSites(counts: [pinnedSite: 1, elsewhere: 1], pinned: pin), [elsewhere], "a hit anywhere else")
        XCTAssertEqual(Self.unaccountedSites(counts: [:], pinned: pin), [pinnedSite], "a pin that no longer matches a hit")
    }
}

// MARK: - 7. Ultra's transcript and chapters files are fetched at four sites

/// Ultra's transcript and chapters files are plain files on `cdn.yourpods.app`, read by their address. The address reaches a loader
/// only while the store is enabled, and only the four constructs below may ask for one:
/// - `UltraStore+Sources.ultraChapters`, the coordinator's witness (`fetchUltraChapters(`);
/// - `EpisodeDetailSheet.ultraChapters`, the sheet's own load (`fetchUltraChapters(`);
/// - `TranscriptListSheet.makeAccess`, the reader's Ultra loader, the one `immutable: true` in production;
/// - `UltraEpisodeMapSection.loadChapters`, the map's chapter ticks (`fetchUltraChapters(`). The
///   section is built only by the results view, which the sheet draws only for an enabled store, and it is handed the address by the
///   result it is drawing.
///
/// The scan is construct-scoped, not file-scoped: a second request from any other function, in a file that already holds one, fails
/// it (guard allowlists must be construct-scoped). `expectedSites` is the whole allowance, in both directions: a site that
/// vanishes fails it too, so a stale row cannot absorb a later request in its place.
///
/// - The map added its row deliberately, in the same change as its fetch.
/// - Episode export adds none: an Ultra transcript is never exported, and the export resolves its transcript with Ultra
///   treated as unavailable.
///
/// The behavioural half of the gate is three tests, each in its own layer:
/// - `UltraStoreReadsAndActionsTests.test_ultraFileURL_isNilWhenDisabled_orWithoutResults_andTheFixtureURLOtherwise`: the store
///   hands out the fixture's address once results are held, and none before;
/// - `TranscriptSourceAccessTests.test_withoutAnUltraURL_theUltraLoaderIsNeverCalled`: the reader's Ultra loader is
///   unreachable without an address;
/// - `ChapterCoordinatorTests.test_coldLaunchSeed_withADisabledProvider_fetchesNoUltraFile`: a disabled provider hands out
///   nothing at launch, so no Ultra file is fetched.
///
/// What those do not prove is the store's own `isEnabled` guards. `disable()` empties Ultra's rows (`episodes`), and `isEnabled` and
/// `episodes` are `private(set)`, so no test can build a flag-off store that still holds one of Ultra's rows. The "disabled" rows over
/// a real store (the file-address test's, and the disabled halves of the other tests that build one) therefore pass with or without their guards:
/// those rows are STRUCTURAL, and their comments say so.
///
/// A flag-off store can hold a row of the other kind: a showcase podcast's, read into `showcaseEpisodes`, which
/// `disable()` leaves alone. `UltraShowcaseStoreTests.test_theReadGates_openForAShowcaseFeed_withTheFlagOff` builds that store and
/// then removes the profile's YourPods client, which turns the showcase rule off while the row stays held: every read gate (the file
/// addresses, the chapters choice, the row mark, the reads) must answer nothing and send nothing. That is a gate check with teeth over
/// a held row, for the showcase rule's half of the guards. The flag's half has the check that needs no row,
/// `UltraStoreReadsAndActionsTests.test_ultraChapters_fetchesNothing_whenTheStoreIsDisabled`: it scans the body of
/// `ultraChapters(url:)` and fails if `mayShowResults` (the flag or a showcase list) is not read before the fetch.
///
/// This class's teeth are the construct-scoped scan below, which fails on any request from a construct outside `expectedSites` (and on
/// an allowed one that vanishes), plus the flag-on positive controls that prove the paths are live when the flag is on:
/// `UltraStoreReadsAndActionsTests.test_prepareUltraFiles_readsTheEpisode_forAReadyRowWithoutResults_once`, the fixture-address half of
/// the file-address test, and `UltraNoRequestWithoutFlagGuardTests.test_eachEntryPoint_reachesAnUltraRoute_whenTheFlagIsOn`.
final class UltraFilesGateTests: XCTestCase {

    fileprivate typealias Site = UltraSourceScan.Site

    /// The allowance: (file, construct) -> number of requests there.
    fileprivate static let expectedSites: [UltraSourceScan.Site: Int] = [
        Site(file: "YourPods/YourPods/State/Ultra/UltraStore+Sources.swift", construct: "ultraChapters"): 1,
        Site(file: "YourPods/YourPods/Views/EpisodeDetailSheet.swift", construct: "ultraChapters"): 1,
        Site(file: "YourPods/YourPods/Views/Components/TranscriptListSheet.swift", construct: "makeAccess"): 1,
        Site(file: "YourPods/YourPods/Views/Ultra/UltraEpisodeMapView.swift", construct: "loadChapters"): 1,
    ]

    func test_ultraFiles_areFetchedOnlyAtTheAllowedSites() throws {
        let found = UltraSourceScan.ultraFileFetchSites(in: try UltraSourceScan.productionFiles())
        XCTAssertEqual(UltraSourceScan.differences(found: found, expected: Self.expectedSites), [],
                       "Ultra's transcript and chapters files may be requested only at the constructs in `expectedSites`")
    }

    /// The scan sees a call or an unapplied reference, anywhere, and does not see a declaration, a comment or a string.
    func test_theScan_seesACallAndSkipsADeclaration() {
        let path = "YourPods/YourPods/Views/Rogue.swift"
        let source = """
        final class ChapterService {
            func fetchUltraChapters(url: String) async -> [Chapter] { [] }
            func parseUltraChaptersJSON(_ data: Data) -> [Chapter] { [] }
        }
        final class Rogue {
            func load() async {
                let _ = await ChapterService.shared.fetchUltraChapters(url: "")
                // await ChapterService.shared.fetchUltraChapters(url: "")
                let text = "fetchUltraChapters("
                let other = parseUltraChaptersJSON(data)
                /* ChapterService.shared.fetchUltraChapters */
            }
            /// fetchUltraChapters is the only reader of the file
            func hand() -> [Chapter] {
                wire(loader: ChapterService.shared.fetchUltraChapters)
            }
            func readers() async {
                _ = await TranscriptService.shared.fetchTranscript(url: u, type: t, immutable: true)
                _ = await TranscriptService.shared.fetchTranscript(url: u, type: t, immutable:true)
                _ = await TranscriptService.shared.fetchTranscript(url: u, type: t, immutable: false)
            }
            var loader: () async -> Void {
                { _ = await TranscriptService.shared.fetchTranscript(url: u, type: t, immutable: true) }
            }
        }
        """
        XCTAssertEqual(UltraSourceScan.ultraFileFetchSites(in: [ScannedFile(path: path, source: source)]), [
            Site(file: path, construct: "load"): 1,
            Site(file: path, construct: "hand"): 1,
            Site(file: path, construct: "readers"): 2,
            Site(file: path, construct: "loader"): 1,
        ])
    }
}

// MARK: - 6. No lookup bypasses the store's gate

/// In Ultra-only mode our server may learn of a podcast or an episode only when the listener chose to use Ultra on it, and the gate
/// that keeps that promise lives in `UltraStore` (`loadFeed`, `loadEpisode`, `rereadEpisode`). This scan keeps it the only door: across
/// the production sources, the per-podcast lookup (`feedEpisodes(feedUrl:`) and the per-episode one (`episode(feedUrl:`) are called only
/// from the store's four private reads, which run behind the gate (or on the showcase path, for the server's own podcasts), and from
/// the Ultra-only facade's forwarding methods of the same names. A new caller anywhere else fails here, whatever its route.
final class UltraLookupBypassGuardTests: XCTestCase {

    /// Each file that may call a lookup, and the functions in it that may.
    private static let allowed: [String: Set<String>] = [
        "YourPods/YourPods/State/Ultra/UltraStore.swift": ["readFeed", "readEpisode", "readShowcaseFeed", "readShowcaseEpisode"],
        "YourPods/YourPods/Networking/UltraAccountClient.swift": ["feedEpisodes", "episode"],
    ]

    /// A call of either lookup, through any receiver or none.
    private static let call = #"\b(?:feedEpisodes|episode)\s*\(\s*feedUrl\s*:"#
    /// A declaration of either lookup (a protocol requirement or the client's method): not a call.
    private static let declaration = #"\bfunc\s+(?:feedEpisodes|episode)\s*\("#

    /// `"path: function"` for every lookup call outside the allowed functions, and the number of calls found.
    private static func violations(in files: [ScannedFile]) -> (offenders: [String], calls: Int) {
        var offenders: [String] = []
        var calls = 0
        for file in files {
            let code = UltraSourceScan.codeLines(of: file.source)
            for (index, line) in code.enumerated()
            where line.range(of: call, options: .regularExpression) != nil && line.range(of: declaration, options: .regularExpression) == nil {
                calls += 1
                // A one-line function holds its call on its own declaration line.
                let construct = UltraSourceScan.functionName(declaredOn: line) ?? UltraSourceScan.construct(ofLine: index, in: code)
                if allowed[file.path]?.contains(construct) != true { offenders.append("\(file.path): \(construct)") }
            }
        }
        return (offenders, calls)
    }

    func test_theLookups_areCalledOnlyFromTheStoresReads_andTheFacade() throws {
        let result = Self.violations(in: try UltraSourceScan.productionFiles())
        XCTAssertEqual(result.offenders, [], "a lookup is called outside the store's gated reads: it would bypass the Ultra-only gate")
        XCTAssertEqual(result.calls, 6, "the scan found the six known calls (four store reads, two facade forwards): it is still matching")
    }

    /// Control: a planted call is caught wherever it sits, a declaration and a comment are not calls, and an allowed function passes.
    func test_theScan_flagsAPlantedCall() {
        let store = "YourPods/YourPods/State/Ultra/UltraStore.swift"
        let rows: [(name: String, file: ScannedFile, offenders: [String])] = [
            ("a view that reads a podcast", ScannedFile(path: "YourPods/YourPods/Views/X.swift", source: """
                struct X {
                    func load() async {
                        _ = try? await api.feedEpisodes(feedUrl: url)
                    }
                }
                """), ["YourPods/YourPods/Views/X.swift: load"]),
            ("a new store function", ScannedFile(path: store, source: """
                final class UltraStore {
                    func peek() async {
                        _ = try? await api.episode(feedUrl: f, guid: g, enclosureUrl: nil)
                    }
                }
                """), ["\(store): peek"]),
            ("the store's own read", ScannedFile(path: store, source: """
                final class UltraStore {
                    private func readFeed() async {
                        do {
                            let answer = try await api.feedEpisodes(feedUrl: wireUrl)
                        } catch {}
                    }
                }
                """), []),
            ("a one-line function", ScannedFile(path: store, source: """
                final class UltraStore {
                    func peek() async { _ = try? await api.feedEpisodes(feedUrl: f) }
                }
                """), ["\(store): peek"]),
            ("a declaration and a comment", ScannedFile(path: "YourPods/YourPods/Networking/Y.swift", source: """
                protocol Y {
                    func feedEpisodes(feedUrl: String) async throws -> Int
                    // try await api.episode(feedUrl: f, guid: nil, enclosureUrl: nil)
                }
                """), []),
        ]
        for row in rows {
            XCTAssertEqual(Self.violations(in: [row.file]).offenders, row.offenders, row.name)
        }
    }
}
