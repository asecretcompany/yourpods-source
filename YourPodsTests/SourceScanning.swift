import Foundation

/// The text handling every source-scanning guard shares: comments and string literals blanked so a
/// brace or a control name inside a string can't fool a walk, `#if os(iOS)` arms dropped so a guard
/// reads what the Mac builds, and a balanced-delimiter walker. It works on `[Character]` and keeps
/// every newline, so a hit's line number is the file's.
enum SourceScanning {

    // MARK: - Masking

    /// `source` with every comment blanked and every character of every string literal blanked.
    /// Quotes, newlines and the code inside `\( … )` interpolations stay, with their own nested
    /// literals blanked. With `keepStrings` the literals' text stays too (comments are still
    /// blanked), for a guard that reads the words.
    ///
    /// Multi-line (`"""`) and raw (`#"…"#`) literals are not modelled. Their quotes toggle the
    /// string state in pairs, which stays balanced across a fence; the files that use them hold no
    /// controls, so a wrong blank there cannot produce a hit.
    static func masked(_ source: String, keepStrings: Bool = false) -> [Character] {
        let chars = Array(source)
        var out = chars
        enum Context { case string, interpolation(depth: Int) }
        var stack: [Context] = []
        var blockDepth = 0
        var i = 0

        func blank(_ index: Int) { if out[index] != "\n" { out[index] = " " } }
        func blankText(_ index: Int) { if !keepStrings { blank(index) } }

        while i < chars.count {
            let c = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil

            if blockDepth > 0 {
                if c == "/", next == "*" { blockDepth += 1; blank(i); blank(i + 1); i += 2; continue }
                if c == "*", next == "/" { blockDepth -= 1; blank(i); blank(i + 1); i += 2; continue }
                blank(i); i += 1; continue
            }

            // Both ordinary source and interpolation bodies are code contexts. Handle comments
            // before their delimiters can be mistaken for quotes or parentheses.
            let inCode: Bool
            switch stack.last {
            case nil, .interpolation?: inCode = true
            case .string?: inCode = false
            }
            if inCode, c == "/", next == "/" {
                while i < chars.count, chars[i] != "\n" { blank(i); i += 1 }
                continue
            }
            if inCode, c == "/", next == "*" {
                blockDepth = 1; blank(i); blank(i + 1); i += 2
                continue
            }

            switch stack.last {
            case .string?:
                if c == "\\", next != nil {
                    blankText(i); blankText(i + 1)
                    if next == "(" { stack.append(.interpolation(depth: 1)) }
                    i += 2
                } else if c == "\"" {
                    stack.removeLast(); i += 1
                } else {
                    blankText(i); i += 1
                }
            case .interpolation(let depth)?:
                if c == "\"" {
                    stack.append(.string)
                } else if c == "(" {
                    stack[stack.count - 1] = .interpolation(depth: depth + 1)
                } else if c == ")" {
                    if depth == 1 { blankText(i); stack.removeLast() }
                    else { stack[stack.count - 1] = .interpolation(depth: depth - 1) }
                }
                i += 1
            case nil:
                if c == "\"" {
                    stack.append(.string); i += 1
                } else {
                    i += 1
                }
            }
        }
        return out
    }

    /// Blanks the lines of `#if os(iOS)`-style arms the Mac never compiles, and every `#if`,
    /// `#else` and `#endif` line, keeping all newlines. A condition it doesn't recognise keeps both
    /// arms. Run it on masked text, so a trailing comment can't hide the condition.
    static func dropIOSOnlyArms(_ text: [Character]) -> [Character] {
        enum Platform { case ios, mac, unknown }
        struct Frame { var platform: Platform; var inElse = false }
        var stack: [Frame] = []
        var kept: [String] = []
        for line in String(text).components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#if ") {
                let condition = trimmed.dropFirst(4).replacingOccurrences(of: " ", with: "")
                switch condition {
                case "os(iOS)", "canImport(UIKit)", "!os(macOS)": stack.append(Frame(platform: .ios))
                case "os(macOS)", "!os(iOS)", "!canImport(UIKit)": stack.append(Frame(platform: .mac))
                default: stack.append(Frame(platform: .unknown))
                }
                kept.append("")
            } else if trimmed.hasPrefix("#elseif") {
                if !stack.isEmpty { stack[stack.count - 1] = Frame(platform: .unknown) }
                kept.append("")
            } else if trimmed.hasPrefix("#else") {
                if !stack.isEmpty { stack[stack.count - 1].inElse = true }
                kept.append("")
            } else if trimmed.hasPrefix("#endif") {
                if !stack.isEmpty { stack.removeLast() }
                kept.append("")
            } else {
                let dropped = stack.contains { ($0.platform == .ios && !$0.inElse) || ($0.platform == .mac && $0.inElse) }
                kept.append(dropped ? "" : line)
            }
        }
        return Array(kept.joined(separator: "\n"))
    }

    /// What a guard that reads structure scans: masked, then the iOS-only arms dropped.
    static func prepared(_ source: String, keepStrings: Bool = false) -> [Character] {
        dropIOSOnlyArms(masked(source, keepStrings: keepStrings))
    }

    // MARK: - Walking

    static func isIdentifier(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }

    /// The index just past `word` when `text[i...]` starts with it as a whole word: not the tail of
    /// a longer identifier, not a member (`.word`), not the head of a longer one.
    static func wordEnd(_ text: [Character], at i: Int, _ word: String) -> Int? {
        var j = i
        for ch in word {
            guard j < text.count, text[j] == ch else { return nil }
            j += 1
        }
        if i > 0, isIdentifier(text[i - 1]) || text[i - 1] == "." { return nil }
        if j < text.count, isIdentifier(text[j]) { return nil }
        return j
    }

    static func skipSpaces(_ text: [Character], _ i: Int, newlines: Bool = true) -> Int {
        var j = i
        while j < text.count, text[j] == " " || text[j] == "\t" || (newlines && text[j] == "\n") { j += 1 }
        return j
    }

    /// The index of the delimiter that closes the `(`, `{` or `[` at `text[open]`. Strings are
    /// masked, so counting is exact.
    static func matching(_ text: [Character], open: Int) -> Int? {
        let opener = text[open]
        let closer: Character = opener == "(" ? ")" : opener == "{" ? "}" : "]"
        var depth = 0
        var j = open
        while j < text.count {
            if text[j] == opener { depth += 1 }
            else if text[j] == closer {
                depth -= 1
                if depth == 0 { return j }
            }
            j += 1
        }
        return nil
    }

    /// The 1-based line of `index`.
    static func line(of index: Int, in text: [Character]) -> Int {
        var line = 1
        for k in 0..<min(index, text.count) where text[k] == "\n" { line += 1 }
        return line
    }

    /// Every index where `needle` starts.
    static func indices(of needle: String, in text: [Character]) -> [Int] {
        let target = Array(needle)
        guard let first = target.first, text.count >= target.count else { return [] }
        var found: [Int] = []
        var i = 0
        while i + target.count <= text.count {
            if text[i] == first, Array(text[i..<i + target.count]) == target { found.append(i) }
            i += 1
        }
        return found
    }

    // MARK: - Files

    enum ScanError: Error { case missingRoot(String) }

    /// The repository root, from a test file's `#filePath` (every guard sits in `YourPodsTests/`).
    static func repoRoot(from testFile: String = #filePath) -> URL {
        URL(fileURLWithPath: testFile).deletingLastPathComponent().deletingLastPathComponent()
    }

    /// Every `.swift` file under `roots` (repo-relative) as (repo-relative path, contents), sorted by
    /// path. A root that isn't there throws, so a moved folder can't read as "no violations".
    static func swiftSources(under roots: [String], testFile: String = #filePath) throws -> [(path: String, text: String)] {
        let repo = repoRoot(from: testFile)
        var out: [(path: String, text: String)] = []
        for root in roots {
            let dir = repo.appendingPathComponent(root)
            guard FileManager.default.fileExists(atPath: dir.path),
                  let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)
            else { throw ScanError.missingRoot(root) }
            for case let url as URL in walker where url.pathExtension == "swift" {
                let relative = url.path.replacingOccurrences(of: repo.path + "/", with: "")
                out.append((relative, try String(contentsOf: url, encoding: .utf8)))
            }
        }
        return out.sorted { $0.path < $1.path }
    }
}
