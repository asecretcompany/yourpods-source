import XCTest

/// `LocalizedKeyCatalogGuardTests` proves every `String(localized: "key")` call
/// names a key that exists in the catalog. It has a blind spot: a *bare*
/// SwiftUI literal — `Text("Select All")`, `Button("Undo") { … }`,
/// `.navigationTitle("Settings")` — never calls `String(localized:)` at all.
/// SwiftUI resolves the literal itself as a `LocalizedStringKey` at runtime,
/// against the same catalog, by the same mechanism as an English
/// `defaultValue` falling back when a key is missing. If the literal's exact
/// text was never written into `Localizable.xcstrings`, the five translated
/// locales silently render the English string — invisible in an English-only
/// run, invisible to the key-call guard, which never sees a call site at all.
///
/// Measured when this guard was written: **23 flat + 8 interpolated** such
/// literals in the app target, concentrated in `PodcastDetailView.swift`,
/// `SettingsView.swift`, `SleepTimerSheet`, `P3SettingsView`, `QueueView`,
/// `ProPaywallView`, `SiriShortcutsSettingsView`, and `NowPlayingBar`.
///
/// ## Why a line regex cannot do this
/// `Button(isSelecting ? "Deselect All" : "Select All")` is two candidate
/// literals inside one call, on one line, neither of them the "whole
/// argument" in the naive sense. A call can also span multiple lines. This
/// guard instead does a small balanced-delimiter walk from each candidate
/// call's opening paren — tracking paren/bracket/brace nesting and string
/// state (including `\(…)` interpolation, which reopens code-mode nesting
/// inside a string) — to split out the first top-level argument, then
/// recursively peels a ternary of literals into its leaves.
///
/// ## Interpolation
/// `Text("Unhide All Episodes (\(count))")` *is* localizable — SwiftUI turns
/// each `\(…)` into a format specifier and looks *that* up. The specifier
/// spelling depends on the interpolated value's type, which isn't visible
/// from source, so this guard generates every plausible candidate key by
/// substituting `%@` / `%lld` / `%.1f` for each placeholder (capped — see
/// `candidateKeys(for:)`) and treats the site as satisfied if *any* candidate
/// is in the catalog.
///
/// ## Scope, stated so a green run is not over-read
/// - `Text(verbatim: "…")` and any call whose first argument carries an
///   explicit label (`Text(String(localized: …))`, `Button(action: {…})`,
///   `NavigationLink(destination: …)`) are correctly not "bare" and are
///   skipped — the label check does this uniformly, with no special case for
///   `verbatim` needed.
/// - A ternary's line number is reported as the line the *call* opens on,
///   not the exact leaf's line, when they differ (rare — ternaries here are
///   one-linERS in practice).
/// - `.searchable`'s localized parameter is `prompt:`, which is never the
///   first *unlabelled* argument (`text:` always is) — so by construction
///   this guard can never find a `.searchable` offender. It stays in the
///   modifier list for documentation of intent, not because it can fire.
/// - Raw string literals (`#"…"#`) and triple-quoted strings are not
///   recognized as literals; none were observed in these constructs, but a
///   future one would silently not be scanned.
/// - A condition that itself contains a top-level `?` (optional chaining,
///   `??`) ahead of a real ternary's `?` defeats the ternary split and the
///   site is silently skipped rather than mis-flagged — a false negative,
///   not a false positive.
final class BareLiteralCatalogGuardTests: XCTestCase {

    // MARK: - Target ↔ catalog mapping (same idiom as LocalizedKeyCatalogGuardTests)

    private static let targets: [(root: String, catalog: String)] = [
        ("YourPodsWidgets",      "YourPodsWidgets/Localizable.xcstrings"),
        ("YourPodsWatch",        "YourPodsWatch/Localizable.xcstrings"),
        ("YourPodsComplication", "YourPodsComplication/Localizable.xcstrings"),
        // Last: the app root is the fallback for anything not under the others.
        ("YourPods/YourPods",    "YourPods/YourPods/Localizable.xcstrings"),
    ]

    private static let shippedLocales = ["de", "es", "fr", "it", "nl"]

    /// SwiftUI initializers whose first *unlabelled* argument is a
    /// `LocalizedStringKey`.
    private static let constructNames: Set<String> = [
        "Text", "Button", "Label", "Toggle", "Picker", "TextField", "SecureField",
        "Section", "NavigationLink", "Menu", "Link", "LabeledContent", "Stepper",
        "DisclosureGroup", "AdaptiveToolbarButton",
        // Mac scenes, menus and tables (SP-M): `CommandMenu` titles reach the menu bar.
        "CommandMenu", "Window", "WindowGroup", "MenuBarExtra", "TableColumn", "ProgressView",
    ]

    /// View modifiers whose first unlabelled argument is a `LocalizedStringKey`.
    private static let modifierNames: Set<String> = [
        "navigationTitle", "navigationBarTitle", "alert", "confirmationDialog",
        "accessibilityLabel", "accessibilityHint", "accessibilityValue", "help",
        "searchable",
        "navigationSubtitle", "fileDialogMessage", "fileDialogConfirmationLabel",
    ]

    private func repoRoot() -> URL {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()   // …/YourPodsTests
        root.deleteLastPathComponent()   // repo root
        return root
    }

    // MARK: - Model

    struct BareLiteralUse: Equatable {
        let file: String
        let line: Int
        /// The literal exactly as it appears in source, quotes included —
        /// e.g. `"Deselect All"` or `"Unhide All Episodes (\(count))"`.
        let sourceLiteral: String
        /// Every catalog key spelling this literal could plausibly compile
        /// to. One entry for a flat literal; multiple for an interpolated one.
        let candidateKeys: [String]
        let isInterpolated: Bool
    }

    // MARK: - Comment stripping
    //
    // Blanks `//` line comments and nestable `/* */` block comments, character
    // for character, so line numbers computed later stay valid. A `//` inside
    // a string (a URL) is left alone because string state is tracked too.

    static func stripComments(_ source: String) -> String {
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
                out.append(c)
                if c == "\\", i + 1 < chars.count {
                    out.append(chars[i + 1])
                    i += 2
                    continue
                }
                if c == "\"" { inString = false }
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

    // MARK: - Balanced-delimiter walk

    private enum Ctx: Equatable { case paren, bracket, brace, string, interpolation }

    private static func isIdentChar(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }

    /// Finds the matching close paren for `chars[openParen] == "("`, walking
    /// through nested parens/brackets/braces and string literals (including
    /// `\(…)` interpolation, which is itself a paren that must balance).
    static func matchingParenEnd(_ chars: [Character], openParen: Int) -> Int? {
        var stack: [Ctx] = [.paren]
        var i = openParen + 1
        while i < chars.count {
            let c = chars[i]
            if stack.last == .string {
                if c == "\\" {
                    if i + 1 < chars.count, chars[i + 1] == "(" {
                        stack.append(.interpolation)
                        i += 2
                        continue
                    }
                    i += 2
                    continue
                }
                if c == "\"" { stack.removeLast() }
                i += 1
                continue
            }
            switch c {
            case "\"": stack.append(.string)
            case "(": stack.append(.paren)
            case "[": stack.append(.bracket)
            case "{": stack.append(.brace)
            case ")":
                if stack.last == .interpolation {
                    stack.removeLast()
                } else {
                    stack.removeLast()
                    if stack.isEmpty { return i }
                }
            case "]": if stack.last == .bracket { stack.removeLast() }
            case "}": if stack.last == .brace { stack.removeLast() }
            default: break
            }
            i += 1
        }
        return nil
    }

    /// Every top-level index (outside strings/parens/brackets/braces) where
    /// `target` occurs.
    private static func topLevelOccurrences(_ chars: [Character], of target: Character) -> [Int] {
        var stack: [Ctx] = []
        var i = 0
        var result: [Int] = []
        while i < chars.count {
            let c = chars[i]
            if stack.last == .string {
                if c == "\\" {
                    if i + 1 < chars.count, chars[i + 1] == "(" {
                        stack.append(.interpolation)
                        i += 2
                        continue
                    }
                    i += 2
                    continue
                }
                if c == "\"" { stack.removeLast() }
                i += 1
                continue
            }
            switch c {
            case "\"": stack.append(.string)
            case "(": stack.append(.paren)
            case "[": stack.append(.bracket)
            case "{": stack.append(.brace)
            case ")":
                if stack.last == .interpolation || stack.last == .paren { stack.removeLast() }
            case "]": if stack.last == .bracket { stack.removeLast() }
            case "}": if stack.last == .brace { stack.removeLast() }
            default:
                if stack.isEmpty, c == target { result.append(i) }
            }
            i += 1
        }
        return result
    }

    /// From `chars[openParen] == "("`, returns the call's first top-level
    /// argument, trimmed — or `nil` for a call with no arguments.
    private static func firstTopLevelArgument(_ chars: [Character], openParen: Int) -> String? {
        var stack: [Ctx] = [.paren]
        var i = openParen + 1
        let argStart = i
        while i < chars.count {
            let c = chars[i]
            if stack.last == .string {
                if c == "\\" {
                    if i + 1 < chars.count, chars[i + 1] == "(" {
                        stack.append(.interpolation)
                        i += 2
                        continue
                    }
                    i += 2
                    continue
                }
                if c == "\"" { stack.removeLast() }
                i += 1
                continue
            }
            switch c {
            case "\"": stack.append(.string)
            case "(": stack.append(.paren)
            case "[": stack.append(.bracket)
            case "{": stack.append(.brace)
            case ")":
                if stack.last == .interpolation {
                    stack.removeLast()
                } else {
                    stack.removeLast()
                    if stack.isEmpty {
                        let trimmed = String(chars[argStart..<i]).trimmingCharacters(in: .whitespacesAndNewlines)
                        return trimmed.isEmpty ? nil : trimmed
                    }
                }
            case "]": if stack.last == .bracket { stack.removeLast() }
            case "}": if stack.last == .brace { stack.removeLast() }
            case ",":
                if stack.count == 1 {
                    let trimmed = String(chars[argStart..<i]).trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : trimmed
                }
            default: break
            }
            i += 1
        }
        return nil
    }

    /// `identifier:` at the very start — an argument label, meaning this is
    /// not the bare-literal first-unlabelled-argument position. Covers
    /// `Text(verbatim: "…")`, `String(localized: …)`, `action: {…}`, etc.
    /// uniformly — no special case needed for any of them.
    private static let labelPrefix = try! NSRegularExpression(pattern: #"^[A-Za-z_][A-Za-z0-9_]*\s*:(?!:)"#)

    private static func isLabelled(_ arg: String) -> Bool {
        labelPrefix.firstMatch(in: arg, range: NSRange(arg.startIndex..., in: arg)) != nil
    }

    /// Given an expression that is the whole first argument (or a ternary
    /// branch), returns every string-literal leaf if the expression is
    /// *entirely* a literal or a ternary tree of literals — otherwise `nil`.
    /// This is what lets `isSelecting ? "Deselect All" : "Select All"` yield
    /// two candidate sites while `"Hello " + name` correctly yields none.
    private static func literalLeaves(_ expr: String) -> [String]? {
        let trimmed = expr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let chars = Array(trimmed)

        if chars.first == "\"" {
            guard let end = endOfStringLiteral(chars, start: 0) else { return nil }
            return end == chars.count ? [trimmed] : nil   // trailing content: concatenation etc.
        }

        guard let qIndex = topLevelOccurrences(chars, of: "?").first,
              let cIndex = topLevelOccurrences(chars, of: ":").first(where: { $0 > qIndex })
        else { return nil }

        let thenPart = String(chars[(qIndex + 1)..<cIndex])
        let elsePart = String(chars[(cIndex + 1)...])
        guard let thenLeaves = literalLeaves(thenPart), let elseLeaves = literalLeaves(elsePart) else {
            return nil
        }
        return thenLeaves + elseLeaves
    }

    /// Index just past the closing quote of the string literal starting at
    /// `chars[start]`, or `nil` if unterminated.
    static func endOfStringLiteral(_ chars: [Character], start: Int) -> Int? {
        guard start < chars.count, chars[start] == "\"" else { return nil }
        var i = start + 1
        while i < chars.count {
            let c = chars[i]
            if c == "\\" {
                if i + 1 < chars.count, chars[i + 1] == "(" {
                    guard let close = matchingParenEnd(chars, openParen: i + 1) else { return nil }
                    i = close + 1
                    continue
                }
                i += 2
                continue
            }
            if c == "\"" { return i + 1 }
            i += 1
        }
        return nil
    }

    // MARK: - Literal decoding → candidate catalog keys

    private enum Segment { case text(String); case placeholder }

    /// Decodes a raw quoted literal (quotes included) into text segments and
    /// interpolation placeholders. Handles `\"`, `\\`, `\n`, `\t`, `\r`, `\'`,
    /// `\u{XXXX}`; any other escape is passed through best-effort.
    private static func decode(_ rawQuoted: String) -> [Segment]? {
        let chars = Array(rawQuoted)
        guard chars.count >= 2, chars.first == "\"", chars.last == "\"" else { return nil }
        let end = chars.count - 1
        var i = 1
        var segments: [Segment] = []
        var current = ""

        while i < end {
            let c = chars[i]
            if c == "\\" {
                guard i + 1 < chars.count else { break }   // trailing backslash: malformed, stop cleanly
                let next = chars[i + 1]
                if next == "(" {
                    guard let close = matchingParenEnd(chars, openParen: i + 1) else { return nil }
                    if !current.isEmpty { segments.append(.text(current)); current = "" }
                    segments.append(.placeholder)
                    i = close + 1
                    continue
                }
                switch next {
                case "\"": current.append("\"")
                case "\\": current.append("\\")
                case "n": current.append("\n")
                case "t": current.append("\t")
                case "r": current.append("\r")
                case "'": current.append("'")
                case "0": current.append("\0")
                case "u":
                    if i + 2 < end, chars[i + 2] == "{" {
                        var j = i + 3
                        var hex = ""
                        while j < end, chars[j] != "}" { hex.append(chars[j]); j += 1 }
                        if j < end, let value = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(value) {
                            current.append(Character(scalar))
                            i = j + 1
                            continue
                        }
                    }
                    current.append(next)
                default:
                    current.append(next)
                }
                i += 2
                continue
            }
            current.append(c)
            i += 1
        }
        if !current.isEmpty { segments.append(.text(current)) }
        return segments
    }

    private static let specifierOptions = ["%@", "%lld", "%.1f"]
    /// Placeholders beyond this many are pinned to `%@` rather than combined,
    /// so a site with many interpolations still finishes in bounded time.
    private static let maxCombinedPlaceholders = 6

    /// Every plausible catalog-key spelling for a decoded literal: the exact
    /// text for a flat literal, or the cartesian product of `%@` / `%lld` /
    /// `%.1f` substitutions — one per interpolation — for an interpolated one.
    private static func candidateKeys(for segments: [Segment]) -> [String] {
        let placeholderCount = segments.reduce(0) { if case .placeholder = $1 { return $0 + 1 }; return $0 }
        if placeholderCount == 0 {
            let text = segments.compactMap { if case .text(let t) = $0 { return t }; return nil }.joined()
            return [text]
        }

        let combined = min(placeholderCount, maxCombinedPlaceholders)
        var combos: [[String]] = [[]]
        for _ in 0..<combined {
            combos = combos.flatMap { combo in specifierOptions.map { combo + [$0] } }
        }
        let extra = placeholderCount - combined
        if extra > 0 {
            combos = combos.map { $0 + Array(repeating: "%@", count: extra) }
        }

        return combos.map { combo in
            var result = ""
            var idx = 0
            for seg in segments {
                switch seg {
                case .text(let t): result += t
                case .placeholder: result += combo[idx]; idx += 1
                }
            }
            return result
        }
    }

    // MARK: - Call-site discovery

    private static func findCallSites(_ chars: [Character]) -> [(name: String, openParen: Int)] {
        var sites: [(String, Int)] = []
        var i = 0
        let n = chars.count
        while i < n {
            let c = chars[i]
            guard (c.isLetter || c == "_"), (i == 0 || !isIdentChar(chars[i - 1])) else {
                i += 1
                continue
            }
            var j = i
            while j < n, isIdentChar(chars[j]) { j += 1 }
            let name = String(chars[i..<j])

            var k = j
            while k < n, chars[k] == " " || chars[k] == "\t" || chars[k] == "\n" || chars[k] == "\r" { k += 1 }

            if k < n, chars[k] == "(" {
                if constructNames.contains(name) {
                    sites.append((name, k))
                } else if modifierNames.contains(name) {
                    var p = i - 1
                    while p >= 0, chars[p] == " " || chars[p] == "\t" { p -= 1 }
                    if p >= 0, chars[p] == "." { sites.append((name, k)) }
                }
            }
            i = j
        }
        return sites
    }

    // MARK: - Scanner entry point

    func bareLiteralUses(in rawContents: String, path: String) -> [BareLiteralUse] {
        let stripped = Self.stripComments(rawContents)
        let chars = Array(stripped)

        var lineOf = [Int](); lineOf.reserveCapacity(chars.count)
        var line = 1
        for c in chars { lineOf.append(line); if c == "\n" { line += 1 } }

        var uses: [BareLiteralUse] = []
        for site in Self.findCallSites(chars) {
            guard let firstArg = Self.firstTopLevelArgument(chars, openParen: site.openParen),
                  !Self.isLabelled(firstArg),
                  let leaves = Self.literalLeaves(firstArg)
            else { continue }

            let siteLine = lineOf[min(site.openParen, lineOf.count - 1)]
            for leaf in leaves {
                guard let segments = Self.decode(leaf) else { continue }
                let placeholderCount = segments.reduce(0) { if case .placeholder = $1 { return $0 + 1 }; return $0 }
                let plainText = segments.compactMap { if case .text(let t) = $0 { return t }; return nil }.joined()
                if placeholderCount == 0, plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    continue   // empty / whitespace-only literal
                }
                uses.append(BareLiteralUse(
                    file: path,
                    line: siteLine,
                    sourceLiteral: leaf,
                    candidateKeys: Self.candidateKeys(for: segments),
                    isInterpolated: placeholderCount > 0
                ))
            }
        }
        return uses
    }

    // MARK: - Catalog plumbing (same idiom as LocalizedKeyCatalogGuardTests)

    private func catalogFor(_ relativePath: String) -> String {
        for target in Self.targets where relativePath.hasPrefix(target.root + "/") {
            return target.catalog
        }
        return Self.targets.last!.catalog
    }

    private func catalog(_ relative: String) throws -> [String: Any] {
        let url = repoRoot().appendingPathComponent(relative)
        let data = try XCTUnwrap(try? Data(contentsOf: url), "missing catalog: \(relative)")
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(json["strings"] as? [String: Any], "\(relative) has no strings table")
    }

    private func eachSourceFile(_ body: (String, String) throws -> Void) rethrows {
        let root = repoRoot()
        for target in Self.targets {
            let url = root.appendingPathComponent(target.root)
            guard let walker = FileManager.default.enumerator(
                at: url, includingPropertiesForKeys: nil) else { continue }
            for case let file as URL in walker where file.pathExtension == "swift" {
                let relative = file.path.replacingOccurrences(of: root.path + "/", with: "")
                guard catalogFor(relative) == target.catalog else { continue }
                guard let contents = try? String(contentsOf: file, encoding: .utf8) else { continue }
                try body(relative, contents)
            }
        }
    }

    /// The first candidate key that resolves in `table`, or `nil`.
    private func resolvedKey(_ use: BareLiteralUse, in table: [String: Any]) -> String? {
        use.candidateKeys.first { table[$0] != nil }
    }

    // MARK: - The invariant

    func test_everyBareLiteral_inALocalizingPosition_isInItsTargetCatalog() throws {
        var catalogs: [String: [String: Any]] = [:]
        var missing: [(BareLiteralUse, String)] = []
        var scanned = 0

        try eachSourceFile { relative, contents in
            let catalogPath = catalogFor(relative)
            if catalogs[catalogPath] == nil { catalogs[catalogPath] = try catalog(catalogPath) }
            let table = catalogs[catalogPath]!
            for use in bareLiteralUses(in: contents, path: relative) {
                scanned += 1
                if resolvedKey(use, in: table) == nil { missing.append((use, catalogPath)) }
            }
        }

        XCTAssertGreaterThan(scanned, 500, "only \(scanned) bare literals found in a localizing position — the walk is broken")

        XCTAssertTrue(missing.isEmpty, """
        These bare literals sit in a position SwiftUI resolves as a
        LocalizedStringKey, but no catalog entry matches, so all five
        translated locales silently render the English text:

          \(missing.map { use, cat -> String in
                let tried = use.isInterpolated ? "  tried: \(use.candidateKeys.joined(separator: " | "))" : ""
                return "\(use.file):\(use.line)  \(use.sourceLiteral)\(tried)  →  \(cat)"
            }.sorted().joined(separator: "\n  "))

        Add each one to its catalog with its translations (interpolated ones:
        add the entry SwiftUI actually compiles the format specifier to).
        """)
    }

    /// Presence is not enough — an entry with no translations is the same bug.
    func test_everyBareLiteral_isTranslatedInEveryShippedLocale() throws {
        var catalogs: [String: [String: Any]] = [:]
        var untranslated: [String] = []

        try eachSourceFile { relative, contents in
            let catalogPath = catalogFor(relative)
            if catalogs[catalogPath] == nil { catalogs[catalogPath] = try catalog(catalogPath) }
            guard let table = catalogs[catalogPath] else { return }
            for use in bareLiteralUses(in: contents, path: relative) {
                guard let key = resolvedKey(use, in: table),
                      let entry = table[key] as? [String: Any]
                else { continue }   // absence: other test
                let localizations = entry["localizations"] as? [String: Any] ?? [:]
                let absent = Self.shippedLocales.filter { localizations[$0] == nil }
                if !absent.isEmpty {
                    untranslated.append("\(use.file):\(use.line)  \(key)  missing: \(absent.joined(separator: ", "))")
                }
            }
        }

        XCTAssertTrue(untranslated.isEmpty, """
        These bare literals resolve to a catalog entry that is not translated
        into every shipped locale:

          \(untranslated.sorted().joined(separator: "\n  "))
        """)
    }

    // MARK: - Scanner self-checks
    //
    // The scanner is the whole test. If it silently matches nothing, the
    // invariant above passes while enforcing nothing.

    func test_scanner_findsASimpleBareLiteral() {
        let uses = bareLiteralUses(in: #"Text("Select All")"#, path: "F.swift")
        XCTAssertEqual(uses.map(\.sourceLiteral), [#""Select All""#])
        XCTAssertFalse(uses[0].isInterpolated)
    }

    func test_scanner_findsBothBranchesOfATernary() {
        let uses = bareLiteralUses(
            in: #"Button(allVisibleSelected ? "Deselect All" : "Select All") { toggle() }"#,
            path: "F.swift")
        XCTAssertEqual(Set(uses.map(\.sourceLiteral)), [#""Deselect All""#, #""Select All""#])
    }

    func test_scanner_ignoresTextVerbatim() {
        XCTAssertTrue(bareLiteralUses(in: #"Text(verbatim: "·")"#, path: "F.swift").isEmpty)
    }

    func test_scanner_ignoresALabelledFirstArgument_butStillFindsTheNestedLiteral() {
        let uses = bareLiteralUses(
            in: #"Button(action: { doThing() }) { Text("Undo") }"#, path: "F.swift")
        XCTAssertEqual(uses.map(\.sourceLiteral), [#""Undo""#],
            "should skip Button's labelled first arg but still find the nested Text")
    }

    func test_scanner_ignoresStringConcatenation() {
        XCTAssertTrue(bareLiteralUses(in: #"Text("Hello " + name)"#, path: "F.swift").isEmpty)
    }

    func test_scanner_ignoresAnAlreadyLocalizedCall() {
        let source = #"Text(String(localized: "podcast.byPublisher", defaultValue: "by \(publisher)"))"#
        XCTAssertTrue(bareLiteralUses(in: source, path: "F.swift").isEmpty)
    }

    func test_scanner_handlesAMultiLineCall() {
        let source = """
        Button(
            "Sort Episodes",
            action: { showSort = true }
        )
        """
        XCTAssertEqual(bareLiteralUses(in: source, path: "F.swift").map(\.sourceLiteral), [#""Sort Episodes""#])
    }

    func test_scanner_stripsLineComments_withoutTouchingURLsInStrings() {
        let source = """
        // Text("Not real") — commented out
        let url = "https://example.com" // trailing comment
        Text("Real One")
        """
        XCTAssertEqual(bareLiteralUses(in: source, path: "F.swift").map(\.sourceLiteral), [#""Real One""#])
    }

    func test_scanner_stripsNestedBlockComments() {
        let source = """
        /* outer /* inner Text("Not real") */ still outer */
        Text("Real Two")
        """
        XCTAssertEqual(bareLiteralUses(in: source, path: "F.swift").map(\.sourceLiteral), [#""Real Two""#])
    }

    func test_scanner_ignoresEmptyOrWhitespaceOnlyLiterals() {
        XCTAssertTrue(bareLiteralUses(in: #"Text("")"#, path: "F.swift").isEmpty)
        XCTAssertTrue(bareLiteralUses(in: #"Text("   ")"#, path: "F.swift").isEmpty)
    }

    func test_scanner_findsAModifierPosition() {
        let uses = bareLiteralUses(in: #".navigationTitle("Settings")"#, path: "F.swift")
        XCTAssertEqual(uses.map(\.sourceLiteral), [#""Settings""#])
    }

    func test_scanner_ignoresAModifierNamePrecededByNoDot() {
        // A bare identifier collision (e.g. a local function called `help`)
        // must not be mistaken for the `.help(...)` view modifier.
        XCTAssertTrue(bareLiteralUses(in: #"help("Not a modifier call")"#, path: "F.swift").isEmpty)
    }

    func test_scanner_reportsALineNumber() {
        let source = "let x = 1\nlet y = 2\nText(\"Third Line\")"
        let uses = bareLiteralUses(in: source, path: "F.swift")
        XCTAssertEqual(uses.map(\.line), [3])
    }

    func test_candidateKeys_forAFlatLiteral_isExactlyTheText() {
        let segments = BareLiteralCatalogGuardTests.decode(#""Select All""#)!
        XCTAssertEqual(BareLiteralCatalogGuardTests.candidateKeys(for: segments), ["Select All"])
    }

    func test_candidateKeys_forOnePlaceholder_offersAllThreeSpecifiers() {
        let segments = BareLiteralCatalogGuardTests.decode(#""\(count) episodes""#)!
        let candidates = BareLiteralCatalogGuardTests.candidateKeys(for: segments)
        XCTAssertEqual(Set(candidates), ["%@ episodes", "%lld episodes", "%.1f episodes"])
    }

    func test_candidateKeys_matchesARealCatalogEntry() {
        // "%lld episodes" is a real key in the shipped catalog (verified
        // separately) — this is not a hypothetical spelling.
        let segments = BareLiteralCatalogGuardTests.decode(#""\(allEpisodes.count) episodes""#)!
        XCTAssertTrue(BareLiteralCatalogGuardTests.candidateKeys(for: segments).contains("%lld episodes"))
    }

    // MARK: - Mac constructs and the Mac-only files

    func test_scanner_findsCommandMenuWindowMenuBarExtraTableColumnAndProgressViewLiterals() {
        let source = """
        CommandMenu("Controls") { }
        Window("Library", id: "library") { }
        MenuBarExtra("YourPods", systemImage: "waveform") { }
        TableColumn("Title") { _ in }
        ProgressView("Searching...")
        ProgressView(value: 0.5)
        """
        XCTAssertEqual(Set(bareLiteralUses(in: source, path: "F.swift").map(\.sourceLiteral)),
                       [#""Controls""#, #""Library""#, #""YourPods""#, #""Title""#, #""Searching...""#])
    }

    func test_scanner_findsNavigationSubtitleAndFileDialogModifiers() {
        let source = """
        .navigationSubtitle("Library")
        .fileDialogMessage("Choose an OPML file")
        .fileDialogConfirmationLabel("Import")
        navigationSubtitle("not a modifier call")
        """
        XCTAssertEqual(Set(bareLiteralUses(in: source, path: "F.swift").map(\.sourceLiteral)),
                       [#""Library""#, #""Choose an OPML file""#, #""Import""#])
    }

    /// The Mac-only folder is scanned by this guard like any other. A floor on what it finds there
    /// keeps a scanner that stopped seeing `Mac/` from passing quietly. 15 sites when this was written, 17
    /// with `CommandMenu`.
    func test_macOnlyFiles_areScannedForBareLiterals() throws {
        let mac = try SourceScanning.swiftSources(under: ["YourPods/YourPods/Mac"])
        XCTAssertGreaterThanOrEqual(mac.count, 10, "Mac/ resolved to \(mac.count) files — the root moved")
        let uses = mac.flatMap { bareLiteralUses(in: $0.text, path: $0.path) }
        XCTAssertGreaterThanOrEqual(uses.count, 12, "found \(uses.count) bare literals in Mac/")
        XCTAssertTrue(uses.contains { $0.sourceLiteral == #""Controls""# }, "CommandMenu(\"Controls\") is not scanned")
    }
}
