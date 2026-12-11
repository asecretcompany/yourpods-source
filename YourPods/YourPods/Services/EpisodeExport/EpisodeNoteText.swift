import Foundation

/// The pure text rules of the Markdown episode export.
///
/// Every function here is byte-exact and shared with the web through
/// `YourPodsTests/Fixtures/episode-export/vectors.json`. A rule change updates the vectors first.
///
/// This file is wire-critical: it never uses a localization API, because a localized rule would make the
/// same episode export differently on a German and an English device
/// (`LocalizationWireBoundaryGuardTests.wireCriticalFiles`).
nonisolated enum EpisodeNoteText {
    static let podcastFallback = "Untitled podcast"
    static let episodeFallback = "Untitled episode"
    static let maxNameCodePoints = 120
    /// APFS allows 255 UTF-8 bytes per name; 240 leaves room for a " 2" suffix and `.md`.
    static let maxNameBytes = 240

    // MARK: - Whitespace

    /// The whitespace set of every collapse and trim in the export: the characters that are whitespace in
    /// BOTH Unicode (`White_Space`) and JavaScript's `\s`, so the web matches this set exactly.
    /// U+0085 and U+FEFF are deliberately not whitespace (they differ between the two definitions).
    static func isWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09...0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
            return true
        default:
            return false
        }
    }

    /// Trims both ends only: the interior is kept as it is. Every trim that shapes the note's bytes uses this set
    /// and this helper, so `trimmingCharacters(in: .whitespacesAndNewlines)`, which also strips
    /// U+0085, is not used anywhere in the export. A trailing U+0085 and a leading U+FEFF are kept.
    static func trimmingWhitespace(_ text: String) -> String {
        var scalars = Substring(text).unicodeScalars
        while let first = scalars.first, isWhitespace(first) { scalars.removeFirst() }
        while let last = scalars.last, isWhitespace(last) { scalars.removeLast() }
        return String(scalars)
    }

    /// Trims both ends and collapses every interior whitespace run to one U+0020.
    static func collapseWhitespace(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in text.unicodeScalars {
            if isWhitespace(scalar) {
                pendingSpace = !out.isEmpty
            } else {
                if pendingSpace { out.append(" ") }
                pendingSpace = false
                out.append(scalar)
            }
        }
        return String(out)
    }

    // MARK: - Names

    /// The characters of a file-name component that become spaces, besides C0 controls and U+007F.
    private static let bannedFileNameScalars: Set<UInt32> = Set(
        "/\\:*?\"<>|#^[]".unicodeScalars.map(\.value))

    /// Makes one file-name component safe: each run of banned or whitespace characters becomes one space, spaces and
    /// dots are trimmed from both ends, the result is cut to 120 code points and then 240 UTF-8 bytes, and trimmed again. `fallback` is used as is when nothing is left.
    static func sanitize(_ component: String, fallback: String) -> String {
        var scalars: [Unicode.Scalar] = []
        var pendingSpace = false
        for scalar in component.unicodeScalars {
            let isBanned = scalar.value < 0x20 || scalar.value == 0x7F || bannedFileNameScalars.contains(scalar.value)
            if isBanned || isWhitespace(scalar) {
                pendingSpace = true
            } else {
                if pendingSpace { scalars.append(" ") }
                pendingSpace = false
                scalars.append(scalar)
            }
        }
        // A leading run of banned or whitespace characters left one space at the start (a trailing run writes
        // nothing): the trim below removes it.
        scalars = trimmingSpacesAndDots(scalars)
        scalars = Array(scalars.prefix(maxNameCodePoints))
        scalars = cappingUTF8Bytes(scalars, maxNameBytes)
        scalars = trimmingSpacesAndDots(scalars)
        guard !scalars.isEmpty else { return fallback }
        var out = String.UnicodeScalarView()
        out.append(contentsOf: scalars)
        return String(out)
    }

    /// The longest prefix of `scalars` that fits in `limit` UTF-8 bytes. It cuts between scalars, never inside one.
    private static func cappingUTF8Bytes(_ scalars: [Unicode.Scalar], _ limit: Int) -> [Unicode.Scalar] {
        var bytes = 0
        var count = 0
        for scalar in scalars {
            bytes += UTF8.width(scalar)
            if bytes > limit { break }
            count += 1
        }
        return Array(scalars.prefix(count))
    }

    /// The file name of the Export… temporary file: `sanitize(podcast) + " - " + sanitize(episode) + ".md"`, with
    /// the joined stem cut again to 240 UTF-8 bytes at a scalar boundary, so the name stays under
    /// APFS's 255-byte limit. The cut result is re-trimmed of trailing spaces, dots and a dangling ` -` (with any
    /// spaces before it), whether or not the cut removed anything.
    static func exportFileName(podcast: String, episode: String) -> String {
        let stem = sanitize(podcast, fallback: podcastFallback) + " - " + sanitize(episode, fallback: episodeFallback)
        var scalars = cappingUTF8Bytes(Array(stem.unicodeScalars), maxNameBytes)
        while true {
            scalars = trimmingSpacesAndDots(scalars)
            guard scalars.count >= 2, scalars[scalars.count - 1] == "-", scalars[scalars.count - 2] == " " else { break }
            scalars.removeLast()
        }
        var out = String.UnicodeScalarView()
        out.append(contentsOf: scalars)
        return String(out) + ".md"
    }

    private static func trimmingSpacesAndDots(_ scalars: [Unicode.Scalar]) -> [Unicode.Scalar] {
        func isTrimmed(_ scalar: Unicode.Scalar) -> Bool { scalar == " " || scalar == "." }
        var start = 0
        var end = scalars.count
        while start < end, isTrimmed(scalars[start]) { start += 1 }
        while end > start, isTrimmed(scalars[end - 1]) { end -= 1 }
        return Array(scalars[start..<end])
    }

    /// The first free `<base>.md`, `<base> 2.md`, `<base> 3.md`, … against `existing` (file names).
    /// Names collide on `collisionKey`. The returned name keeps `base` as given.
    static func firstFreeName(base: String, existing: Set<String>) -> String {
        let taken = Set(existing.map(collisionKey))
        var number = 1
        while true {
            let candidate = number == 1 ? "\(base).md" : "\(base) \(number).md"
            if !taken.contains(collisionKey(candidate)) { return candidate }
            number += 1
        }
    }

    /// The UTF-8 bytes of the name in NFC, with each Unicode scalar then lowercased on its own, by its full
    /// mapping and with no context: `Σ` is `σ` wherever it stands (never the final `ς`), so the web's per-scalar
    /// `toLowerCase()` produces the same key. The bytes are compared, because Swift's own `==` treats NFC and
    /// NFD spellings as equal.
    private static func collisionKey(_ fileName: String) -> [UInt8] {
        var key = String.UnicodeScalarView()
        for scalar in fileName.precomposedStringWithCanonicalMapping.unicodeScalars {
            for lowered in scalar.properties.lowercaseMapping.unicodeScalars { key.append(lowered) }
        }
        return Array(String(key).utf8)
    }

    // MARK: - YAML

    /// A double-quoted YAML string. `\`, `"`, LF, CR and TAB use their short escapes. Every other C0 control,
    /// every code point from U+007F to U+009F (DEL and the C1 controls), the line and paragraph separators
    /// (U+2028, U+2029) and the byte order mark (U+FEFF) are `\uXXXX` (uppercase hex), because a YAML reader may
    /// fold or reject them. Nothing else is escaped.
    static func yamlString(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x5C: out += "\\\\"
            case 0x22: out += "\\\""
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x00...0x1F, 0x7F...0x9F, 0x2028, 0x2029, 0xFEFF: out += "\\u" + hex(scalar.value, width: 4)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    // MARK: - Body and heading escapers

    /// "\r\n" and "\r" become "\n".
    private static func normalizingNewlines(_ text: String) -> [Unicode.Scalar] {
        var out: [Unicode.Scalar] = []
        var previousWasCR = false
        for scalar in text.unicodeScalars {
            if scalar == "\n" {
                if !previousWasCR { out.append("\n") }
                previousWasCR = false
            } else if scalar == "\r" {
                out.append("\n")
                previousWasCR = true
            } else {
                out.append(scalar)
                previousWasCR = false
            }
        }
        return out
    }

    /// The character-level part of the body escaper: a backslash before each of `\`, `` ` ``, `*`, `_`, `[`, `]`,
    /// `>` and `$` (so feed text never becomes math), and before `#` when the next character
    /// is not whitespace (the end of `text` has no next character, so a final `#` stays; a `#` before
    /// whitespace is left to `escapeLineStart`, which escapes it where it opens a line).
    ///
    /// A `<` becomes the entity `&lt;`, not `\<`. An entity reference is never raw HTML in any
    /// CommonMark-family parser, whereas a bare URL's extended autolink swallows the backslash in front of `<`
    /// and leaves a live tag (`https://x.example/a\<img src=…\>`). A literal `&` is not escaped (by
    /// design), so feed text that already spells an entity, such as `&lt;`, stays as it is and reads as the
    /// character it names. An entity reference never makes structure, and a numeric one loses its `#` to the
    /// rule below.
    /// With `escapingTrailingHashRun`, the run of `#` that ends the text (ignoring trailing whitespace) is also
    /// escaped: that is the heading escaper's extra rule. Newlines are not handled here.
    ///
    /// The four scalars of `&lt;` are appended one at a time: `append(contentsOf:)` on a growing
    /// `String.UnicodeScalarView` costs the length written so far, which made 1 MB of `<` take 26 seconds.
    static func escapeInline(_ text: String, escapingTrailingHashRun: Bool = false) -> String {
        let scalars = Array(text.unicodeScalars)
        var runStart = scalars.count
        var runEnd = scalars.count
        if escapingTrailingHashRun {
            var end = scalars.count
            while end > 0, isWhitespace(scalars[end - 1]) { end -= 1 }
            var start = end
            while start > 0, scalars[start - 1] == "#" { start -= 1 }
            runStart = start
            runEnd = end
        }
        var out = String.UnicodeScalarView()
        for (index, scalar) in scalars.enumerated() {
            switch scalar {
            case "<":
                out.append("&")
                out.append("l")
                out.append("t")
                out.append(";")
                continue
            case "\\", "`", "*", "_", "[", "]", ">", "$":
                out.append("\\")
            case "#":
                let beforeText = index + 1 < scalars.count && !isWhitespace(scalars[index + 1])
                if beforeText || (index >= runStart && index < runEnd) { out.append("\\") }
            default:
                break
            }
            out.append(scalar)
        }
        return String(out)
    }

    /// The line-start part of the body escaper, for ONE line (no newline in it).
    ///
    /// After an indent of 0 to 3 spaces (kept as it is; spaces only), a backslash goes before:
    /// - `#` followed by a space, a tab or the end of the line (a heading);
    /// - `-` or `+` followed by a space, a tab or the end of the line (a list item);
    /// - the `.` or `)` of `N.` or `N)`, where N is 1 to 9 ASCII digits, followed by a space, a tab or the end of
    ///   the line (an ordered list item);
    /// - the first character of a line that is only `-` characters, or only `=` characters, with trailing spaces
    ///   and tabs allowed (a thematic break or a setext underline);
    /// - the first `~` of `~~~` (a code fence).
    ///
    /// A line with four or more spaces of indent, or a tab, is left alone: CommonMark reads it as code or as a
    /// continuation. A leading `>` needs nothing here, because `escapeInline` already escapes every `>`.
    static func escapeLineStart(_ line: String) -> String {
        let scalars = Array(line.unicodeScalars)
        var indent = 0
        while indent < scalars.count, scalars[indent] == " " { indent += 1 }
        guard indent <= 3, indent < scalars.count else { return line }

        func isSpaceTabOrEnd(_ index: Int) -> Bool {
            index >= scalars.count || scalars[index] == " " || scalars[index] == "\t"
        }
        func escaping(at index: Int) -> String {
            var out = String.UnicodeScalarView()
            out.append(contentsOf: scalars[..<index])
            out.append("\\")
            out.append(contentsOf: scalars[index...])
            return String(out)
        }

        let first = scalars[indent]
        switch first {
        case "#", "+":
            return isSpaceTabOrEnd(indent + 1) ? escaping(at: indent) : line
        case "-", "=":
            if first == "-", isSpaceTabOrEnd(indent + 1) { return escaping(at: indent) }
            var end = indent
            while end < scalars.count, scalars[end] == first { end += 1 }
            while end < scalars.count, scalars[end] == " " || scalars[end] == "\t" { end += 1 }
            return end == scalars.count ? escaping(at: indent) : line
        case "~":
            let isFence = indent + 2 < scalars.count && scalars[indent + 1] == "~" && scalars[indent + 2] == "~"
            return isFence ? escaping(at: indent) : line
        default:
            var end = indent
            while end < scalars.count, scalars[end].value >= 0x30, scalars[end].value <= 0x39 { end += 1 }
            let digits = end - indent
            guard (1...9).contains(digits), end < scalars.count, scalars[end] == "." || scalars[end] == ")",
                  isSpaceTabOrEnd(end + 1) else { return line }
            return escaping(at: end)
        }
    }

    /// The body escaper for feed and user text placed in the body. Line endings become "\n".
    static func escapeBody(_ text: String) -> String {
        var lines: [String] = []
        var current = String.UnicodeScalarView()
        for scalar in normalizingNewlines(text) {
            if scalar == "\n" {
                lines.append(String(current))
                current = String.UnicodeScalarView()
            } else {
                current.append(scalar)
            }
        }
        lines.append(String(current))
        return lines.map { escapeLineStart(escapeInline($0)) }.joined(separator: "\n")
    }

    /// The heading escaper: newlines become spaces, then the body escaper, plus a trailing `#` run
    /// escaped. Used for the `#` title, `###` topic titles and converted HTML headings.
    static func escapeHeading(_ text: String) -> String {
        var flat = String.UnicodeScalarView()
        for scalar in normalizingNewlines(text) { flat.append(scalar == "\n" ? " " : scalar) }
        return escapeLineStart(escapeInline(String(flat), escapingTrailingHashRun: true))
    }

    // MARK: - Times and dates

    /// The largest whole-seconds value the export writes. A position above it (a corrupted synced value) is written
    /// as this one: 1e12 is exact in a JavaScript Number and in an `Int`, which `Int.max` is not.
    static let maxWholeSeconds = 1_000_000_000_000

    /// Whole seconds, rounded down. Negative and non-finite input is 0, and anything above `maxWholeSeconds` is
    /// `maxWholeSeconds`.
    static func wholeSeconds(_ seconds: Double) -> Int {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return Int(min(seconds, Double(maxWholeSeconds)).rounded(.down))
    }

    /// `m:ss` under an hour, `h:mm:ss` from an hour up, from whole seconds rounded down. Hours are never
    /// zero-padded. Matches `DurationFormatting.timestamp` for every finite input up to `Int32.max` seconds, where
    /// the app clamps for the 32-bit Watch. Above that the app's text stops growing and this one keeps the value, up to
    /// `maxWholeSeconds` (beyond which `wholeSeconds` clamps).
    static func timestamp(_ seconds: Double) -> String {
        let total = wholeSeconds(seconds)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 { return "\(hours):\(pad(minutes, 2)):\(pad(secs, 2))" }
        return "\(minutes):\(pad(secs, 2))"
    }

    /// Always `h:mm:ss` (`0:42:10` under an hour). Negative input is 0.
    static func duration(_ seconds: Int) -> String {
        let total = max(0, seconds)
        return "\(total / 3600):\(pad((total % 3600) / 60, 2)):\(pad(total % 60, 2))"
    }

    /// `YYYY-MM-DD` of `date` in `timeZone`, on the Gregorian calendar whatever the user's calendar is.
    static func isoDate(_ date: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return "\(pad(parts.year ?? 0, 4))-\(pad(parts.month ?? 0, 2))-\(pad(parts.day ?? 0, 2))"
    }

    // MARK: - Web links

    /// `scalar` with an ASCII capital written as its lower-case letter. Nothing else changes: this is the only case
    /// folding the export rules use, because the web folds ASCII letters only.
    static func asciiLowercased(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        (0x41...0x5A).contains(scalar.value) ? Unicode.Scalar(UInt8(scalar.value) + 32) : scalar
    }

    /// The length in scalars of a leading `http://` (7) or `https://` (8), ASCII letters in any case, or nil. It reads
    /// scalars: `hasPrefix` compares characters, so a combining mark right after the slashes would hide the scheme
    /// from it and not from the web.
    static func httpSchemeLength<Scalars: Sequence>(of scalars: Scalars) -> Int? where Scalars.Element == Unicode.Scalar {
        let head = scalars.prefix(8).map(asciiLowercased)
        if head.starts(with: "https://".unicodeScalars) { return 8 }
        if head.starts(with: "http://".unicodeScalars) { return 7 }
        return nil
    }

    // MARK: - Percent encoding

    /// Percent-encodes the UTF-8 bytes of `value`, keeping only RFC 3986 unreserved characters
    /// (`A–Z a–z 0–9 - . _ ~`), with uppercase hex. A space is `%20`, never `+`.
    static func percentEncode(_ value: String) -> String {
        var out = ""
        for byte in value.utf8 {
            switch byte {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x2E, 0x5F, 0x7E:
                out.unicodeScalars.append(Unicode.Scalar(byte))
            default:
                out += "%" + hex(UInt32(byte), width: 2)
            }
        }
        return out
    }

    // MARK: - Formatting helpers

    private static func pad(_ number: Int, _ width: Int) -> String {
        let digits = String(number)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }

    private static func hex(_ value: UInt32, width: Int) -> String {
        let digits = String(value, radix: 16, uppercase: true)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }
}

/// Where the note's links point. The query is identical on every client; only the base differs.
nonisolated struct EpisodeNoteLinkBase: Sendable, Equatable {
    /// Everything before the query: `yourpods://episode?` on iOS and macOS.
    let prefix: String

    static let app = EpisodeNoteLinkBase(prefix: "yourpods://episode?")

    /// `feed=`, then `guid=` when `guid` is non-empty, else `url=` with the enclosure URL (omitted when that is
    /// nil or empty), then `t=` (timestamp links only). Every value is percent-encoded.
    func link(feed: String, guid: String?, audio: String?, t: Int?) -> String {
        var query = "feed=" + EpisodeNoteText.percentEncode(feed)
        if let guid, !guid.isEmpty {
            query += "&guid=" + EpisodeNoteText.percentEncode(guid)
        } else if let audio, !audio.isEmpty {
            query += "&url=" + EpisodeNoteText.percentEncode(audio)
        }
        if let t { query += "&t=\(t)" }
        return prefix + query
    }
}
