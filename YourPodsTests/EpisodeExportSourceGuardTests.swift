// YourPodsTests/EpisodeExportSourceGuardTests.swift
import XCTest

/// The export never spends Ultra allowance (Global Constraints "The Ultra rule"): no file under
/// `Services/EpisodeExport/` or `Views/EpisodeExport/` names `unlock`, as a call, a reference or a declaration.
///
/// A second rule: no export source reaches an Ultra transcript or an Ultra file. It bans the names
/// that would read one, requires every `TranscriptSourceInputs(` call to say `ultraURL: nil`, and requires every `inputs:`
/// argument to come from `exportInputs(`, the one function that drops the reader's Ultra file URL.
///
/// The scan masks comments and string literals first, so a doc comment that says "never `unlock(`" is not a hit, while an
/// interpolation inside a literal is still code. Positive controls plant source the scanner must flag (a guard that
/// finds nothing proves nothing), and the directory scan insists on the files that must exist.
final class EpisodeExportSourceGuardTests: XCTestCase {

    // MARK: The scanner

    private enum Scan {
        /// `source` as code only, one entry per line: comments and literal text blanked, newlines and columns kept.
        static func maskedLines(of source: String) -> [String] {
            let chars = Array(source)
            var out: [Character] = []
            out.reserveCapacity(chars.count)
            var index = 0
            var blockDepth = 0
            // Open string literals. `parens` is 0 in the literal's text and above 0 inside an interpolation (code).
            var literals: [(multiline: Bool, parens: Int)] = []

            func at(_ token: String) -> Bool {
                let t = Array(token)
                return index + t.count <= chars.count && Array(chars[index..<index + t.count]) == t
            }
            func blank(_ count: Int) {
                for _ in 0..<count where index < chars.count {
                    out.append(chars[index] == "\n" ? "\n" : " ")
                    index += 1
                }
            }

            while index < chars.count {
                if blockDepth > 0 {
                    if at("/*") { blockDepth += 1; blank(2) }
                    else if at("*/") { blockDepth -= 1; blank(2) }
                    else { blank(1) }
                    continue
                }
                if let top = literals.last, top.parens == 0 {
                    if at("\\(") {
                        out.append(" ")
                        out.append("(")
                        index += 2
                        literals[literals.count - 1].parens = 1
                    } else if at("\\") {
                        blank(2)
                    } else if at(top.multiline ? "\"\"\"" : "\"") {
                        blank(top.multiline ? 3 : 1)
                        literals.removeLast()
                    } else {
                        blank(1)
                    }
                    continue
                }
                if at("//") {
                    while index < chars.count, chars[index] != "\n" { blank(1) }
                    continue
                }
                if at("/*") { blockDepth = 1; blank(2); continue }
                if at("\"\"\"") { literals.append((true, 0)); blank(3); continue }
                if at("\"") { literals.append((false, 0)); blank(1); continue }
                if !literals.isEmpty {
                    if chars[index] == "(" { literals[literals.count - 1].parens += 1 }
                    else if chars[index] == ")" { literals[literals.count - 1].parens -= 1 }
                }
                out.append(chars[index])
                index += 1
            }
            return String(out).components(separatedBy: "\n")
        }

        /// Names that would read an Ultra transcript or file, or build inputs the export did not make itself.
        /// `makeAccess()` is the reader's own access, which has the Ultra loader. `applyingMacPreference` returns inputs
        /// without a visible constructor, so `ultraURL: nil` could not be checked on them.
        static let ultraReachTokens = [
            "ultraLoader", "prepareUltraFiles(", "ultraTranscriptMayExist(", "chooseUltraSource(", "ultraFileURL(",
            "fetchUltraChapters(", "immutable:", "makeAccess(", "applyingMacPreference(",
        ]

        /// The 1-based lines where code reaches for an Ultra transcript or file: a banned name, a `TranscriptSourceInputs(` or
        /// `TranscriptSourceInputs.init(` call whose argument list lacks `ultraURL: nil`, a bare `.init(` inside `exportInputs`
        /// without it, a `TranscriptSourceAccess(` call followed by a trailing closure (an unlabeled Ultra loader), or an `inputs:`
        /// argument that does not start with `exportInputs(`.
        static func ultraReachOffenders(in source: String) -> [Int] {
            let lines = maskedLines(of: source)
            var hits = Set<Int>()
            for (index, line) in lines.enumerated() {
                for token in ultraReachTokens where contains(token, in: Array(line)) { hits.insert(index + 1) }
            }
            let code = Array(lines.joined(separator: "\n"))
            func lineNumber(at offset: Int) -> Int { code[..<offset].reduce(1) { $1 == "\n" ? $0 + 1 : $0 } }

            func lacksNilUltraURL(_ arguments: String) -> Bool {
                arguments.range(of: #"\bultraURL:\s*nil\b"#, options: .regularExpression) == nil
            }
            for start in occurrences(of: "TranscriptSourceInputs(", in: code) {
                let arguments = balancedArguments(in: code, openingAt: start + "TranscriptSourceInputs".count)
                if lacksNilUltraURL(arguments) { hits.insert(lineNumber(at: start)) }
            }
            // The explicit initializer spelling, which `TranscriptSourceInputs(` does not match.
            for start in occurrences(of: "TranscriptSourceInputs.init(", in: code) {
                let arguments = balancedArguments(in: code, openingAt: start + "TranscriptSourceInputs.init".count)
                if lacksNilUltraURL(arguments) { hits.insert(lineNumber(at: start)) }
            }
            // Inside `exportInputs`, the return type makes a bare `.init(` a `TranscriptSourceInputs`.
            if let body = functionBody(named: "exportInputs", in: code) {
                for start in occurrences(of: ".init(", in: body.text) {
                    let arguments = balancedArguments(in: body.text, openingAt: start + ".init".count)
                    if lacksNilUltraURL(arguments) { hits.insert(lineNumber(at: body.offset + start)) }
                }
            }
            // An Ultra loader passed as an unlabeled trailing closure carries no `ultraLoader` name for the token list to see.
            for start in occurrences(of: "TranscriptSourceAccess(", in: code) {
                guard let close = closingParenthesis(in: code, openingAt: start + "TranscriptSourceAccess".count) else { continue }
                var after = close + 1
                while after < code.count, code[after].isWhitespace { after += 1 }
                if after < code.count, code[after] == "{" { hits.insert(lineNumber(at: start)) }
            }
            for start in occurrences(of: "inputs:", in: code) {
                var after = start + "inputs:".count
                while after < code.count, code[after].isWhitespace { after += 1 }
                let value = String(code[after...].prefix(48))
                if !value.hasPrefix("Self.exportInputs(") && !value.hasPrefix("LiveEpisodeNoteSources.exportInputs(") {
                    hits.insert(lineNumber(at: start))
                }
            }
            return hits.sorted()
        }

        /// Whether `token` appears in `chars` as the start of an identifier-or-punctuation run (not inside a longer name).
        private static func contains(_ token: String, in chars: [Character]) -> Bool {
            !occurrences(of: token, in: chars).isEmpty
        }

        /// The offsets where `token` starts as a whole name: not preceded by an identifier character and, when it ends in one,
        /// not followed by one.
        private static func occurrences(of token: String, in chars: [Character]) -> [Int] {
            func isName(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }
            let needle = Array(token)
            guard chars.count >= needle.count else { return [] }
            return (0...(chars.count - needle.count)).filter { offset in
                guard chars[offset] == needle[0], Array(chars[offset..<offset + needle.count]) == needle else { return false }
                if offset > 0, isName(chars[offset - 1]) { return false }
                let end = offset + needle.count
                if let last = needle.last, isName(last), end < chars.count, isName(chars[end]) { return false }
                return true
            }
        }

        /// The index of the parenthesis that closes the one at `open`, or nil when it never closes.
        private static func closingParenthesis(in chars: [Character], openingAt open: Int) -> Int? {
            var depth = 0
            var index = open
            while index < chars.count {
                if chars[index] == "(" { depth += 1 }
                if chars[index] == ")" {
                    depth -= 1
                    if depth == 0 { return index }
                }
                index += 1
            }
            return nil
        }

        /// The text between the parenthesis at `open` and its match, or to the end when it never closes.
        private static func balancedArguments(in chars: [Character], openingAt open: Int) -> String {
            if let close = closingParenthesis(in: chars, openingAt: open) { return String(chars[(open + 1)..<close]) }
            return String(chars[min(open + 1, chars.count)...])
        }

        /// The braced body of the function called `name` (its `{` to the matching `}`) and the offset where that text starts in
        /// `chars`, or nil when there is none.
        private static func functionBody(named name: String, in chars: [Character]) -> (text: [Character], offset: Int)? {
            guard let declaration = occurrences(of: "func \(name)(", in: chars).first,
                  let signatureEnd = closingParenthesis(in: chars, openingAt: declaration + "func \(name)".count),
                  let open = chars[signatureEnd...].firstIndex(of: "{") else { return nil }
            var depth = 0
            var index = open
            while index < chars.count {
                if chars[index] == "{" { depth += 1 }
                if chars[index] == "}" {
                    depth -= 1
                    if depth == 0 { return (Array(chars[open...index]), open) }
                }
                index += 1
            }
            return (Array(chars[open...]), open)
        }

        /// The 1-based lines whose code names `unlock`.
        static func offenders(in source: String) -> [Int] {
            maskedLines(of: source).enumerated()
                .filter { $0.element.range(of: #"\bunlock\b"#, options: .regularExpression) != nil }
                .map { $0.offset + 1 }
        }
    }

    // MARK: Positive and negative controls

    func test_scanner_flagsEveryShapeOfUnlock() {
        let planted: [(name: String, source: String)] = [
            ("a call on the store", "await store.unlock(subject)"),
            ("an optional-chained call", "Task { await ultraStore?.unlock(subject) }"),
            ("a bare call", "unlock(subject)"),
            ("a method reference", "let spend = store.unlock"),
            ("a declaration", "func unlock(_ subject: UltraSubject) async {}"),
            ("an interpolation inside a literal", "let s = \"\\(store.unlock(subject))\""),
            ("code after a comment", "/* c */ store.unlock(subject) // c"),
        ]
        for row in planted {
            XCTAssertEqual(Scan.offenders(in: row.source), [1], "must flag: \(row.name)")
        }
    }

    func test_scanner_ignoresCommentsLiteralsAndLookalikes() {
        let clean: [(name: String, source: String)] = [
            ("a line comment", "// Never unlock(subject) from an export."),
            ("a doc comment", "/// The seam has no `unlock` requirement."),
            ("a block comment", "/* store.unlock(subject)\n   still a comment */"),
            ("a nested block comment", "/* outer /* store.unlock(s) */ still outer unlock */"),
            ("a string literal", "let copy = \"Unlock YourPods Ultra\""),
            ("a lowercase word in a literal", "let copy = \"unlock to export\""),
            ("a multiline literal", "let copy = \"\"\"\nunlock the episode\n\"\"\""),
            ("a longer identifier", "let unlocked = isUnlocked || unlockState == .done"),
            ("the Ultra reader seam", "func exportLoad(_ subject: UltraSubject) async { await loadEpisode(subject, fresh: false) }"),
        ]
        for row in clean {
            XCTAssertEqual(Scan.offenders(in: row.source), [], "must not flag: \(row.name)")
        }
    }

    func test_scanner_flagsAnUltraLoaderAndAnInputWithAURL() {
        let planted: [(name: String, source: String)] = [
            ("an Ultra loader on the access", "let a = TranscriptSourceAccess(generator: nil, publisherLoader: p, ultraLoader: u)"),
            ("an input that carries a URL",
             "let i = TranscriptSourceInputs(episodeChoice: nil, podcastOverride: nil, global: nil, ultraURL: url)"),
            ("an input that carries a URL, over several lines",
             "let i = TranscriptSourceInputs(\n    episodeChoice: nil,\n    ultraURL: url\n)"),
            ("the reader's inputs passed straight through",
             "await transcriptAccess.load(d, preferGenerated: false, preferenceRevision: 0, transcriptRevision: 0, selectedSource: nil, inputs: presentation?.transcriptSourceInputs(for: d))"),
            ("the reader's own access", "let access = TranscriptListSheet.makeAccess()"),
            ("prepareUltraFiles", "await presentation?.prepareUltraFiles(for: d)"),
            ("ultraTranscriptMayExist", "if presentation?.ultraTranscriptMayExist(for: d) == true {}"),
            ("chooseUltraSource", "presentation?.chooseUltraSource(.ultra, kind: .transcript, for: d)"),
            ("ultraFileURL", "let u = store.ultraFileURL(for: s)"),
            ("fetchUltraChapters", "await ChapterService.shared.fetchUltraChapters(url: u)"),
            ("immutable", "let a = Foo(immutable: true)"),
            ("applyingMacPreference", "let i = TranscriptSourceInputs.applyingMacPreference(r, preferGenerated: true)"),
            ("an Ultra loader after a comment", "/* c */ TranscriptSourceAccess(generator: nil, publisherLoader: p, ultraLoader: u) // c"),
            // The three shapes the first scanner missed.
            ("the explicit initializer with a URL",
             "let i = TranscriptSourceInputs.init(episodeChoice: nil, podcastOverride: nil, global: nil, ultraURL: url)"),
            ("a bare .init with a URL inside exportInputs",
             "static func exportInputs(_ r: TranscriptSourceInputs?) -> TranscriptSourceInputs {\n    return .init(episodeChoice: nil, podcastOverride: nil, global: nil, ultraURL: url)\n}"),
            ("a bare .init with no ultraURL at all inside exportInputs",
             "static func exportInputs(_ r: TranscriptSourceInputs?, preferGenerated: Bool) -> TranscriptSourceInputs {\n    let g = r?.global\n    return .init(episodeChoice: nil, podcastOverride: nil, global: g)\n}"),
            ("an unlabeled trailing-closure Ultra loader",
             "let a = TranscriptSourceAccess(generator: nil, publisherLoader: p) { url in await ultra(url) }"),
            ("an unlabeled trailing-closure Ultra loader on the next lines",
             "let a = TranscriptSourceAccess(\n    generator: nil,\n    publisherLoader: p\n)\n{ url in await ultra(url) }"),
        ]
        for row in planted {
            XCTAssertFalse(Scan.ultraReachOffenders(in: row.source).isEmpty, "must flag: \(row.name)")
        }

        // The negative control, through the same scanner: the export's own shapes are not flagged.
        let clean: [(name: String, source: String)] = [
            ("a load through exportInputs",
             "await transcriptAccess.load(d, preferGenerated: false, preferenceRevision: 0, transcriptRevision: 0, selectedSource: nil, inputs: Self.exportInputs(r, preferGenerated: false, choice: nil))"),
            ("a load through the type's name",
             "inputs: LiveEpisodeNoteSources.exportInputs(presentation?.transcriptSourceInputs(for: d), preferGenerated: false, choice: nil)"),
            ("an input with no URL",
             "TranscriptSourceInputs(episodeChoice: base.episodeChoice, podcastOverride: nil, global: g, ultraURL: nil)"),
            ("an input with no URL, over several lines",
             "TranscriptSourceInputs(\n    episodeChoice: nil,\n    ultraURL: nil\n)"),
            ("a return type", "static func exportInputs(_ r: TranscriptSourceInputs?, preferGenerated: Bool) -> TranscriptSourceInputs {"),
            ("the names in comments and literals", "// ultraLoader, makeAccess() and prepareUltraFiles( are banned\nlet s = \"ultraLoader\""),
            ("a longer identifier", "let ultraLoaderCount = 0"),
            ("the explicit initializer with no URL",
             "TranscriptSourceInputs.init(episodeChoice: nil, podcastOverride: nil, global: g, ultraURL: nil)"),
            ("a bare .init with no URL inside exportInputs",
             "static func exportInputs(_ r: TranscriptSourceInputs?) -> TranscriptSourceInputs {\n    return .init(episodeChoice: nil, podcastOverride: nil, global: nil, ultraURL: nil)\n}"),
            ("a bare .init outside exportInputs (not a TranscriptSourceInputs)",
             "func other() -> Foo { .init(a: 1, ultraURL: url) }"),
            ("the next function's .init, after exportInputs closes",
             "static func exportInputs(_ r: TranscriptSourceInputs?) -> TranscriptSourceInputs {\n    TranscriptSourceInputs(episodeChoice: nil, podcastOverride: nil, global: nil, ultraURL: nil)\n}\nfunc other() -> Foo { .init(a: 1, ultraURL: url) }"),
            ("an access with no trailing closure",
             "let a = TranscriptSourceAccess(generator: nil, publisherLoader: p)\nlet b = a"),
            ("an access whose result is used in a condition",
             "if let a = TranscriptSourceAccess(generator: nil, publisherLoader: p), a.ready {}"),
        ]
        for row in clean {
            XCTAssertEqual(Scan.ultraReachOffenders(in: row.source), [], "must not flag: \(row.name)")
        }
    }

    func test_scanner_reportsTheRightLine() {
        let source = "let a = 1\n// unlock(x)\nlet b = 2\nawait store.unlock(subject)\n"
        XCTAssertEqual(Scan.offenders(in: source), [4])
    }

    // MARK: The export sources

    private struct SourceFile {
        let name: String
        let source: String
    }

    private func exportSources() throws -> [SourceFile] {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        var files: [SourceFile] = []
        for directory in ["YourPods/YourPods/Services/EpisodeExport", "YourPods/YourPods/Views/EpisodeExport"] {
            let root = repo.appendingPathComponent(directory)
            // Views/EpisodeExport arrives with the export sheet; Services/EpisodeExport must exist (asserted below).
            guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                files.append(SourceFile(name: url.lastPathComponent, source: try String(contentsOf: url, encoding: .utf8)))
            }
        }
        return files.sorted { $0.name < $1.name }
    }

    func test_noExportSourceNamesUnlock() throws {
        let files = try exportSources()
        for required in ["EpisodeNoteGatherer.swift", "EpisodeNoteSources.swift", "EpisodeNoteUltraReading.swift", "LiveEpisodeNoteSources.swift"] {
            XCTAssertTrue(files.contains { $0.name == required },
                          "\(required) must be scanned; a guard over a missing directory passes by finding nothing")
        }
        for file in files {
            XCTAssertEqual(Scan.offenders(in: file.source), [],
                           "\(file.name) names `unlock`: an export reads Ultra results and never spends allowance")
        }
    }

    func test_noExportSourceReachesAnUltraTranscriptOrFile() throws {
        let files = try exportSources()
        XCTAssertTrue(files.contains { $0.name == "LiveEpisodeNoteSources.swift" },
                      "LiveEpisodeNoteSources.swift must be scanned; a guard over a missing directory passes by finding nothing")
        for file in files {
            XCTAssertEqual(Scan.ultraReachOffenders(in: file.source), [],
                           "\(file.name) reaches for an Ultra transcript or file: the export never takes the Ultra transcript")
        }
    }
}
