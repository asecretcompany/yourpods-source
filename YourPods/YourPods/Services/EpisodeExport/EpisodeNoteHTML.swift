import Foundation

/// Show notes: the episode description as Markdown.
///
/// A small hand-written tokenizer and converter, not WebKit, `NSAttributedString` or `XMLParser`: feeds are
/// not well-formed, and this runs off the main actor. It never throws, and malformed input still converts:
/// an unclosed inline tag closes at the end of its block, a stray closing tag is ignored, and a tag that is
/// cut off by the end of the input is dropped. Entities are decoded only in text and in `href` values, after
/// the tags are found, so `&lt;b&gt;` stays literal text and never becomes a tag.
///
/// Feed HTML is untrusted and the note lands in the listener's vault, so nothing a feed writes
/// may become live Markdown, an image, raw HTML, a fence with an info string, a Dataview query or a Templater
/// tag, and no input may take more than linear time. The rules are the comments below and the `html` vectors.
///
/// This file is wire-critical: it uses no localization API.
nonisolated enum EpisodeNoteHTML {
    /// At most this many inline tags (`b`, `strong`, `i`, `em`, `code`, `a`) are open at once.
    private static let maxInlineFrames = 32
    /// At most this many lists and blockquotes are open at once.
    private static let maxContainers = 16

    /// The Markdown for `description` (`content:encoded` wins over `description`; the caller picks).
    /// No trailing newline. Empty when there is no text.
    static func markdown(from description: String) -> String {
        guard looksLikeHTML(description) else { return plainTextMarkdown(description) }
        var converter = Converter()
        for token in tokenize(Array(description.unicodeScalars)) { converter.consume(token) }
        return converter.finish()
    }

    // MARK: - Plain text

    /// Plain text has no `<letter` and no `</`.
    private static func looksLikeHTML(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        for index in scalars.indices.dropLast() where scalars[index] == "<" {
            if isASCIILetter(scalars[index + 1]) || scalars[index + 1] == "/" { return true }
        }
        return false
    }

    /// Each line trimmed and escaped; consecutive lines stay separate lines; blank-line runs become one blank
    /// line; blank lines at either end go. Entities are not decoded and interior spacing is kept.
    private static func plainTextMarkdown(_ text: String) -> String {
        var output: [String] = []
        var previousBlank = true
        for raw in lines(of: text) {
            let line = trimmingHTMLWhitespace(droppingControls(raw))
            if line.isEmpty {
                if !previousBlank { output.append("") }
                previousBlank = true
            } else {
                output.append(EpisodeNoteText.escapeBody(line))
                previousBlank = false
            }
        }
        while output.last == "" { output.removeLast() }
        return output.joined(separator: "\n")
    }

    // MARK: - Shared helpers

    private static func isASCIILetter(_ scalar: Unicode.Scalar) -> Bool {
        (scalar.value >= 0x41 && scalar.value <= 0x5A) || (scalar.value >= 0x61 && scalar.value <= 0x7A)
    }

    /// An ASCII control: U+0000 to U+001F and U+007F.
    private static func isASCIIControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < 0x20 || scalar.value == 0x7F
    }

    /// Text drops every ASCII control except tab, line feed and carriage return. Those three
    /// are whitespace and collapse like any other.
    private static func isDroppedControl(_ scalar: Unicode.Scalar) -> Bool {
        isASCIIControl(scalar) && scalar != "\t" && scalar != "\n" && scalar != "\r"
    }

    private static func droppingControls(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isDroppedControl) else { return text }
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars where !isDroppedControl(scalar) { out.append(scalar) }
        return String(out)
    }

    /// Whitespace for show notes is exactly space, tab and newline.
    private static func isHTMLWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r"
    }

    private static func trimmingHTMLWhitespace(_ text: String) -> String {
        var scalars = Substring(text).unicodeScalars
        while let first = scalars.first, isHTMLWhitespace(first) { scalars.removeFirst() }
        while let last = scalars.last, isHTMLWhitespace(last) { scalars.removeLast() }
        return String(scalars)
    }

    /// Every whitespace run becomes one space; the ends are not trimmed.
    private static func collapsingHTMLWhitespace(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        var inRun = false
        for scalar in text.unicodeScalars {
            if isHTMLWhitespace(scalar) {
                if !inRun { out.append(" ") }
                inRun = true
            } else {
                out.append(scalar)
                inRun = false
            }
        }
        return String(out)
    }

    /// Splits at LF, CRLF and CR.
    private static func lines(of text: String) -> [String] {
        var lines: [String] = []
        var current = String.UnicodeScalarView()
        var previousWasCR = false
        for scalar in text.unicodeScalars {
            if scalar == "\n" || scalar == "\r" {
                if !(scalar == "\n" && previousWasCR) {
                    lines.append(String(current))
                    current = String.UnicodeScalarView()
                }
                previousWasCR = scalar == "\r"
            } else {
                current.append(scalar)
                previousWasCR = false
            }
        }
        lines.append(String(current))
        return lines
    }

    // MARK: - Entities

    private static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
        "hellip": "\u{2026}", "mdash": "\u{2014}", "ndash": "\u{2013}",
        "lsquo": "\u{2018}", "rsquo": "\u{2019}", "ldquo": "\u{201C}", "rdquo": "\u{201D}",
        "copy": "\u{A9}", "reg": "\u{AE}", "trade": "\u{2122}",
    ]

    /// Decodes the named entities above and every valid numeric `&#N;` / `&#xH;`, in ONE pass, so `&amp;lt;`
    /// becomes the text `&lt;` and no more. Anything else (`&eacute;`, `&amp` with no semicolon, `&#0;`, a
    /// surrogate, a number past U+10FFFF) stays literal.
    private static func decodingEntities(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        guard scalars.contains("&") else { return text }
        var out = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            if scalars[index] == "&", let (replacement, length) = entity(at: index, in: scalars) {
                for decoded in replacement.unicodeScalars { out.append(decoded) }   // not append(contentsOf:), which is quadratic
                index += length
            } else {
                out.append(scalars[index])
                index += 1
            }
        }
        return String(out)
    }

    /// The decoded text and the length in scalars (from the `&` to the `;`) of the entity at `start`.
    private static func entity(at start: Int, in scalars: [Unicode.Scalar]) -> (String, Int)? {
        var end = start + 1
        while end < scalars.count, end - start <= 12, scalars[end] != ";" { end += 1 }
        guard end < scalars.count, scalars[end] == ";" else { return nil }
        let body = Array(scalars[(start + 1)..<end])
        let length = end - start + 1
        if body.first == "#" {
            let isHex = body.count > 1 && (body[1] == "x" || body[1] == "X")
            let digits = body.dropFirst(isHex ? 2 : 1)
            let valid = !digits.isEmpty && digits.allSatisfy { isHex ? $0.properties.isASCIIHexDigit : ($0.value >= 0x30 && $0.value <= 0x39) }
            guard valid, let code = UInt32(String(String.UnicodeScalarView(digits)), radix: isHex ? 16 : 10),
                  code != 0, let scalar = Unicode.Scalar(code) else { return nil }
            return (String(Character(scalar)), length)
        }
        guard let named = namedEntities[String(String.UnicodeScalarView(body))] else { return nil }
        return (named, length)
    }

    // MARK: - Tokenizer

    private enum Token {
        /// Text between tags, entities not yet decoded.
        case text(String)
        /// `href` is the decoded value of the first `href` attribute.
        case start(name: String, href: String?, selfClosing: Bool)
        case end(name: String)
    }

    /// Tags are `<letter…>` and `</letter…>`. `<!-- … -->` comments, `<!…>` and `<?…>` are dropped, and so are
    /// `script` and `style` with their contents. A tag, comment or declaration cut off by the end of the input
    /// swallows the rest of it. Any other `<` is text.
    private static func tokenize(_ s: [Unicode.Scalar]) -> [Token] {
        var tokens: [Token] = []
        var text = String.UnicodeScalarView()
        var i = 0
        func flushText() {
            if !text.isEmpty { tokens.append(.text(String(text))) }
            text = String.UnicodeScalarView()
        }
        while i < s.count {
            guard s[i] == "<", i + 1 < s.count else {
                text.append(s[i])
                i += 1
                continue
            }
            let next = s[i + 1]
            if next == "!" || next == "?" {
                flushText()
                if next == "!", s[i...].starts(with: ["<", "!", "-", "-"]) {
                    i = indexAfter(["-", "-", ">"], in: s, from: i + 4) ?? s.count
                } else {
                    i = indexAfter([">"], in: s, from: i + 2) ?? s.count
                }
            } else if next == "/", i + 2 < s.count, isASCIILetter(s[i + 2]) {
                flushText()
                var j = i + 2
                var name = ""
                while j < s.count, !isHTMLWhitespace(s[j]), s[j] != "/", s[j] != ">" {
                    name.unicodeScalars.append(s[j])
                    j += 1
                }
                guard let close = indexAfter([">"], in: s, from: j) else { i = s.count; continue }
                tokens.append(.end(name: name.lowercased()))
                i = close
            } else if isASCIILetter(next) {
                flushText()
                guard let (token, after) = startTag(in: s, at: i) else { i = s.count; continue }
                i = after
                if case .start(let name, _, let selfClosing) = token, !selfClosing, name == "script" || name == "style" {
                    i = closingTagEnd(of: name, in: s, from: i)
                } else {
                    tokens.append(token)
                }
            } else {
                text.append(s[i])
                i += 1
            }
        }
        flushText()
        return tokens
    }

    /// The index just after the first occurrence of `pattern` at or after `from`.
    private static func indexAfter(_ pattern: [Unicode.Scalar], in s: [Unicode.Scalar], from: Int) -> Int? {
        guard !pattern.isEmpty, from <= s.count - pattern.count else { return nil }
        for index in from...(s.count - pattern.count) {
            var matches = true
            for offset in pattern.indices where s[index + offset] != pattern[offset] {
                matches = false
                break
            }
            if matches { return index + pattern.count }
        }
        return nil
    }

    /// The index after the `>` of the first `</name` at or after `from` (compared case-insensitively), or the end.
    private static func closingTagEnd(of name: String, in s: [Unicode.Scalar], from: Int) -> Int {
        let wanted = Array(name.unicodeScalars)
        var index = from
        while index + 1 < s.count {
            if s[index] == "<", s[index + 1] == "/", index + 2 + wanted.count <= s.count {
                let candidate = s[(index + 2)..<(index + 2 + wanted.count)].map { Unicode.Scalar(String($0).lowercased()) ?? $0 }
                let after = index + 2 + wanted.count
                if candidate == wanted, after == s.count || isHTMLWhitespace(s[after]) || s[after] == ">" || s[after] == "/" {
                    return indexAfter([">"], in: s, from: after) ?? s.count
                }
            }
            index += 1
        }
        return s.count
    }

    /// Parses the start tag at `i` (`s[i] == "<"`, `s[i + 1]` a letter). Attribute values may be quoted and may
    /// hold `>`. Nil when the input ends inside the tag.
    private static func startTag(in s: [Unicode.Scalar], at i: Int) -> (Token, Int)? {
        var j = i + 1
        var name = ""
        while j < s.count, !isHTMLWhitespace(s[j]), s[j] != "/", s[j] != ">" {
            name.unicodeScalars.append(s[j])
            j += 1
        }
        var href: String?
        while true {
            while j < s.count, isHTMLWhitespace(s[j]) { j += 1 }
            guard j < s.count else { return nil }
            if s[j] == ">" { return (.start(name: name.lowercased(), href: href, selfClosing: false), j + 1) }
            if s[j] == "/" {
                if j + 1 < s.count, s[j + 1] == ">" { return (.start(name: name.lowercased(), href: href, selfClosing: true), j + 2) }
                j += 1
                continue
            }
            var attribute = ""
            while j < s.count, !isHTMLWhitespace(s[j]), s[j] != "=", s[j] != ">", s[j] != "/" {
                attribute.unicodeScalars.append(s[j])
                j += 1
            }
            while j < s.count, isHTMLWhitespace(s[j]) { j += 1 }
            var value = ""
            if j < s.count, s[j] == "=" {
                j += 1
                while j < s.count, isHTMLWhitespace(s[j]) { j += 1 }
                guard j < s.count else { return nil }
                if s[j] == "\"" || s[j] == "'" {
                    let quote = s[j]
                    j += 1
                    while j < s.count, s[j] != quote {
                        value.unicodeScalars.append(s[j])
                        j += 1
                    }
                    guard j < s.count else { return nil }
                    j += 1
                } else {
                    while j < s.count, !isHTMLWhitespace(s[j]), s[j] != ">" {
                        value.unicodeScalars.append(s[j])
                        j += 1
                    }
                }
            } else if attribute.isEmpty {
                j += 1   // a stray "=" or similar: step over it so the loop always advances
            }
            if href == nil, attribute.lowercased() == "href" { href = decodingEntities(value) }
        }
    }

    // MARK: - Converter

    private enum Piece {
        /// Decoded text, not yet collapsed or escaped. Neighbouring text pieces form one run.
        case text(String)
        /// Finished Markdown (delimiters, links, line breaks).
        case markup(String)
        /// A finished inline code span. Two of them side by side get a space between them.
        case code(String)
    }

    private enum FrameKind {
        case root, strong, emphasis, code
        /// `href` is the trimmed value when it is http(s), else nil (the text is kept, the link is not).
        case link(href: String?)
    }

    private struct Frame {
        let tag: String
        let kind: FrameKind
        var pieces: [Piece] = []
    }

    private struct Container {
        enum Kind { case list(ordered: Bool), quote }
        let kind: Kind
        /// The id of the outermost list this container belongs to; items of one list run are not separated by blank lines.
        let listRoot: Int
        var counter = 0
        var pendingMarker = false

        var isList: Bool { if case .list = kind { return true } else { return false } }
        var isQuote: Bool { !isList }
    }

    private struct Block {
        let lines: [String]
        let quoteDepth: Int
        let listRoot: Int?
    }

    private struct Converter {
        var blocks: [Block] = []
        var frames = [Frame(tag: "", kind: .root)]
        var containers: [Container] = []
        var nextListRoot = 0
        var headingOpen = false
        var skipping: (name: String, depth: Int)?
        var pre: String?
        /// Start tags ignored because the inline or container cap was reached, per tag name. Each waits for its
        /// own end tag, which is then ignored too, so an ignored pair never closes a real tag.
        var ignoredInline: [String: Int] = [:]
        var ignoredContainers: [String: Int] = [:]

        // MARK: Tokens

        mutating func consume(_ token: Token) {
            if let current = skipping {
                switch token {
                case .start(let name, _, let selfClosing) where name == current.name && !selfClosing:
                    skipping = (name, current.depth + 1)
                case .end(let name) where name == current.name:
                    skipping = current.depth == 1 ? nil : (name, current.depth - 1)
                default:
                    break
                }
                return
            }
            if pre != nil {
                switch token {
                case .text(let raw): pre?.append(EpisodeNoteHTML.droppingControls(EpisodeNoteHTML.decodingEntities(raw)))
                case .start(let name, _, _) where name == "br": pre?.append("\n")
                case .end(let name) where name == "pre": emitPre()
                default: break
                }
                return
            }
            switch token {
            case .text(let raw):
                let decoded = EpisodeNoteHTML.droppingControls(EpisodeNoteHTML.decodingEntities(raw))
                if !decoded.isEmpty { frames[frames.count - 1].pieces.append(.text(decoded)) }
            case .start(let name, let href, let selfClosing):
                start(name, href: href, selfClosing: selfClosing)
            case .end(let name):
                end(name)
            }
        }

        private mutating func start(_ name: String, href: String?, selfClosing: Bool) {
            switch name {
            case "br":
                frames[frames.count - 1].pieces.append(.markup("\n"))
            case "hr":
                flushBlock()
                emit(["---"])
            case "p", "div", "section", "article", "header", "footer":
                flushBlock()
            case "h1", "h2", "h3", "h4", "h5", "h6":
                flushBlock()
                headingOpen = true
            case "ul", "ol":
                flushBlock()
                guard containers.count < EpisodeNoteHTML.maxContainers else { ignoredContainers[name, default: 0] += 1; return }
                let root = containers.last(where: \.isList)?.listRoot ?? { nextListRoot += 1; return nextListRoot }()
                containers.append(Container(kind: .list(ordered: name == "ol"), listRoot: root))
            case "li":
                flushBlock()
                if let list = containers.lastIndex(where: \.isList) {
                    containers.removeSubrange((list + 1)...)
                    containers[list].counter += 1
                    containers[list].pendingMarker = true
                }
            case "blockquote":
                flushBlock()
                guard containers.count < EpisodeNoteHTML.maxContainers else { ignoredContainers[name, default: 0] += 1; return }
                containers.append(Container(kind: .quote, listRoot: 0))
            case "pre":
                flushBlock()
                pre = ""
            case "b", "strong":
                openInline(name, .strong)
            case "i", "em":
                openInline(name, .emphasis)
            case "code":
                openInline(name, .code)
            case "a":
                let trimmed = href.map(EpisodeNoteHTML.trimmingHTMLWhitespace) ?? ""
                let isWeb = EpisodeNoteText.httpSchemeLength(of: trimmed.unicodeScalars) != nil
                openInline(name, .link(href: isWeb ? trimmed : nil))
            case "iframe", "object", "svg", "audio", "video":
                if !selfClosing { skipping = (name, 1) }
            default:
                break   // img, script, style are dropped; every other tag keeps its text only
            }
        }

        private mutating func end(_ name: String) {
            switch name {
            case "p", "div", "section", "article", "header", "footer", "h1", "h2", "h3", "h4", "h5", "h6":
                flushBlock()
            case "ul", "ol":
                flushBlock()
                if Self.cancelIgnored(name, in: &ignoredContainers) { return }
                if let list = containers.lastIndex(where: \.isList) { containers.removeSubrange(list...) }
            case "li":
                flushBlock()
                if let list = containers.lastIndex(where: \.isList) {
                    containers.removeSubrange((list + 1)...)
                    containers[list].pendingMarker = false
                }
            case "blockquote":
                flushBlock()
                if Self.cancelIgnored(name, in: &ignoredContainers) { return }
                if let quote = containers.lastIndex(where: \.isQuote) { containers.removeSubrange(quote...) }
            case "b", "strong", "i", "em", "code", "a":
                if Self.cancelIgnored(name, in: &ignoredInline) { return }
                if let index = frames.lastIndex(where: { $0.tag == name }), index > 0 {
                    while frames.count > index { closeTopFrame() }
                }
            default:
                break   // a stray or unknown closing tag is ignored
            }
        }

        // MARK: Inline

        private mutating func openInline(_ tag: String, _ kind: FrameKind) {
            // Inside `code` the text is verbatim, so other inline tags keep only their text.
            if frames.contains(where: { if case .code = $0.kind { return true } else { return false } }) { return }
            // An `a` inside an open `a` adds only its text, and its end tag is ignored. Two nested
            // links would write `[[x\](B)](A)`, and `[[x\]]` has the shape of an Obsidian wikilink.
            if tag == "a", frames.contains(where: { $0.tag == "a" }) { ignoredInline[tag, default: 0] += 1; return }
            // `frames` holds the block's root as well. Past the cap the tag adds neither text nor markup.
            guard frames.count <= EpisodeNoteHTML.maxInlineFrames else { ignoredInline[tag, default: 0] += 1; return }
            frames.append(Frame(tag: tag, kind: kind))
        }

        /// True, and one ignored start tag fewer, when `name` has an ignored start tag waiting for its end tag.
        private static func cancelIgnored(_ name: String, in pending: inout [String: Int]) -> Bool {
            guard let count = pending[name], count > 0 else { return false }
            pending[name] = count - 1
            return true
        }

        /// Closes the innermost open inline tag into its parent. Spaces at the edges of the content move outside
        /// the delimiters (`<b>Topics: </b>x` is `**Topics:** x`); a wrapper with no text is dropped.
        private mutating func closeTopFrame() {
            let frame = frames.removeLast()
            var parent: [Piece] = []
            switch frame.kind {
            case .root:
                return
            case .link(let href) where href == nil:
                frames[frames.count - 1].pieces.append(contentsOf: frame.pieces)
                return
            case .code:
                parent = wrap(frame.pieces, verbatim: true, code: true) { EpisodeNoteHTML.codeSpan($0) }
            case .strong:
                parent = wrap(frame.pieces, verbatim: false) { "**" + $0 + "**" }
            case .emphasis:
                parent = wrap(frame.pieces, verbatim: false) { "*" + $0 + "*" }
            case .link(let href):
                let target = EpisodeNoteHTML.encodedDestination(href ?? "")
                parent = wrap(frame.pieces, verbatim: false, emptyFallback: EpisodeNoteText.escapeInline(EpisodeNoteHTML.linkText(fromHref: href ?? ""))) {
                    // A `!` that opens the text is escaped: `> [!danger](…)` has the shape of an Obsidian callout.
                    ($0.unicodeScalars.first == "!" ? "[\\" : "[") + $0 + "](" + target + ")"
                }
            }
            frames[frames.count - 1].pieces.append(contentsOf: parent)
        }

        private func wrap(_ pieces: [Piece], verbatim: Bool, code: Bool = false, emptyFallback: String? = nil,
                          _ delimit: (String) -> String) -> [Piece] {
            let rendered = EpisodeNoteHTML.render(pieces, verbatim: verbatim)
            var scalars = Substring(rendered).unicodeScalars
            var leading = ""
            var trailingReversed: [Unicode.Scalar] = []
            while let first = scalars.first, first == " " || first == "\n" { leading.unicodeScalars.append(first); scalars.removeFirst() }
            while let last = scalars.last, last == " " || last == "\n" { trailingReversed.append(last); scalars.removeLast() }
            let trailing = String(String.UnicodeScalarView(trailingReversed.reversed()))
            var core = String(scalars)
            if core.isEmpty {
                guard let fallback = emptyFallback else { return edge(leading + trailing) }
                core = fallback
            }
            let delimited = delimit(core)
            return edge(leading) + [code ? .code(delimited) : .markup(delimited)] + edge(trailing)
        }

        /// A space joins the surrounding text run (and collapses with its spaces); a newline is markup.
        private func edge(_ whitespace: String) -> [Piece] {
            if whitespace.isEmpty { return [] }
            return whitespace.contains("\n") ? [.markup(whitespace)] : [.text(" ")]
        }

        // MARK: Blocks

        /// Ends the current block: closes the open inline tags, turns the text into lines and emits them.
        private mutating func flushBlock() {
            while frames.count > 1 { closeTopFrame() }
            ignoredInline.removeAll()
            let pieces = frames[0].pieces
            frames[0].pieces = []
            let isHeading = headingOpen
            headingOpen = false
            guard !pieces.isEmpty else { return }
            let rendered = EpisodeNoteHTML.render(pieces, verbatim: false, escapingTrailingHash: isHeading)
            if isHeading {
                let flat = EpisodeNoteHTML.trimmingHTMLWhitespace(
                    EpisodeNoteHTML.collapsingHTMLWhitespace(rendered.replacingOccurrences(of: "\n", with: " ")))
                if !flat.isEmpty { emit(["### " + EpisodeNoteText.escapeLineStart(EpisodeNoteHTML.separatingCodeFromURLs(flat))]) }
                return
            }
            var lines: [String] = []
            var previousBlank = true
            for raw in rendered.components(separatedBy: "\n") {
                let line = EpisodeNoteHTML.trimmingHTMLWhitespace(raw)
                if line.isEmpty {
                    if !previousBlank { lines.append("") }
                    previousBlank = true
                } else {
                    lines.append(EpisodeNoteText.escapeLineStart(EpisodeNoteHTML.separatingCodeFromURLs(line)))
                    previousBlank = false
                }
            }
            while lines.last == "" { lines.removeLast() }
            if !lines.isEmpty { emit(lines) }
        }

        /// A `pre` ends: its text is verbatim, minus trailing spaces on each line and blank lines at both ends.
        private mutating func emitPre() {
            guard let raw = pre else { return }
            pre = nil
            var lines = EpisodeNoteHTML.lines(of: raw).map { line -> String in
                var scalars = Substring(line).unicodeScalars
                while let last = scalars.last, last == " " || last == "\t" { scalars.removeLast() }
                return String(scalars)
            }
            // Blank lines at both ends go. Counting indexes keeps this linear for a pre of a million blank lines.
            var first = 0
            var last = lines.count
            while first < last, lines[first].isEmpty { first += 1 }
            while last > first, lines[last - 1].isEmpty { last -= 1 }
            lines = Array(lines[first..<last])
            guard !lines.isEmpty else { return }
            // The fence is one backtick longer than any run of backticks in the text (and at least three), so the
            // text can never close it. It never has an info string.
            let fence = String(repeating: "`", count: max(3, (lines.map(EpisodeNoteHTML.longestBacktickRun).max() ?? 0) + 1))
            emit([fence] + lines + [fence])
        }

        /// Adds `lines` as a block, with the prefixes of the open quotes and lists.
        private mutating func emit(_ content: [String]) {
            let innermostList = containers.lastIndex(where: \.isList)
            var first = ""
            var rest = ""
            for (index, container) in containers.enumerated() {
                switch container.kind {
                case .quote:
                    first += "> "
                    rest += "> "
                case .list(let ordered):
                    // Lines after the first align with the item's content: the marker's width ("- " is 2, "1. " is
                    // 3, "10. " is 4). A list with no item yet adds no indent, because an indent with no marker would
                    // push a fence to four spaces, where it is code.
                    let marker = ordered ? "\(container.counter). " : "- "
                    let indent = container.counter == 0 ? "" : String(repeating: " ", count: marker.count)
                    first += index == innermostList && container.pendingMarker ? marker : indent
                    rest += indent
                }
            }
            for index in containers.indices where containers[index].isList { containers[index].pendingMarker = false }
            let lines = content.enumerated().map { offset, line -> String in
                let prefix = offset == 0 ? first : rest
                return line.isEmpty ? EpisodeNoteHTML.trimmingTrailingSpaces(prefix) : prefix + line
            }
            blocks.append(Block(lines: lines,
                                quoteDepth: containers.filter(\.isQuote).count,
                                listRoot: containers.first(where: \.isList)?.listRoot))
        }

        mutating func finish() -> String {
            emitPre()
            flushBlock()
            var out: [String] = []
            for (index, block) in blocks.enumerated() {
                if index > 0 {
                    let previous = blocks[index - 1]
                    if previous.listRoot == nil || previous.listRoot != block.listRoot {
                        // The blank line between two blocks keeps the quote markers both share.
                        out.append(Array(repeating: ">", count: min(previous.quoteDepth, block.quoteDepth)).joined(separator: " "))
                    }
                }
                out.append(contentsOf: block.lines)
            }
            return out.joined(separator: "\n")
        }
    }

    // MARK: - Rendering inline pieces

    /// A link destination that cannot end early, start a title, hold a line break, or open a code span, a tag or
    /// a wikilink: every ASCII control (U+0000 to U+001F, U+007F), space, `(`, `)`, `\`,
    /// backtick, `<`, `>`, `[` and `]` becomes `%XX` with uppercase hex. RFC 3986 allows `[` and `]` raw only
    /// around an IP-literal host, so that one pair is kept (`http://[::1]/a[b]` is `http://[::1]/a%5Bb%5D`).
    /// Everything else, `%` and non-ASCII included, is kept. The builder uses it for chapter links too.
    static func encodedDestination(_ url: String) -> String {
        let scalars = Array(url.unicodeScalars)
        let hostBrackets = ipLiteralBrackets(in: scalars)
        let hex = Array("0123456789ABCDEF".unicodeScalars)
        var out = String.UnicodeScalarView()
        for (index, scalar) in scalars.enumerated() {
            if let kept = hostBrackets, index == kept.open || index == kept.close {
                out.append(scalar)
                continue
            }
            switch scalar {
            case " ", "(", ")", "\\", "`", "<", ">", "[", "]", "\u{0}"..."\u{1F}", "\u{7F}":
                out.append("%")
                out.append(hex[Int(scalar.value >> 4)])
                out.append(hex[Int(scalar.value & 15)])
            default:
                out.append(scalar)
            }
        }
        return String(out)
    }

    /// The indexes of the `[` and `]` around an IP-literal host, for a destination that starts with `http://` or
    /// `https://` (ASCII letters in any case). The authority is the text up to the next `/`, `?` or `#`, and its host follows the
    /// last `@`. Nil when the host does not start with `[` and close it inside the authority.
    private static func ipLiteralBrackets(in scalars: [Unicode.Scalar]) -> (open: Int, close: Int)? {
        guard let schemeLength = EpisodeNoteText.httpSchemeLength(of: scalars) else { return nil }
        var end = schemeLength
        while end < scalars.count, scalars[end] != "/", scalars[end] != "?", scalars[end] != "#" { end += 1 }
        var host = schemeLength
        for index in schemeLength..<end where scalars[index] == "@" { host = index + 1 }
        guard host < end, scalars[host] == "[" else { return nil }
        guard let close = (host..<end).first(where: { scalars[$0] == "]" }) else { return nil }
        return (host, close)
    }

    /// A bare URL's autolink (`https://…`, `www.…`, as GitHub-flavoured parsers and Obsidian link them) runs to
    /// the next space and swallows the markup in its way, the opening backtick of a code span included. The
    /// span's text is verbatim, so it then goes live: a tag, an image. So a code span that
    /// follows such a run, with no space or tab between, gets one space in front.
    ///
    /// Read on a finished line. The run is the text since the last space or tab, and it counts when it holds `://`
    /// or `www.` in any case. Escaped characters are text, code spans are skipped whole (their own spaces change
    /// nothing), and a backtick run with no closing run of the same length is text.
    static func separatingCodeFromURLs(_ line: String) -> String {
        let scalars = Array(line.unicodeScalars)
        guard scalars.contains("`") else { return line }
        var out = String.UnicodeScalarView()
        var urlRun = false
        var recent: [UInt32] = []   // the last four text scalars of the run, lower-cased when ASCII upper-case
        var unmatched = Set<Int>()  // backtick run lengths known to have no closing run
        var index = 0
        func note(_ scalar: Unicode.Scalar) {
            if scalar == " " || scalar == "\t" {
                urlRun = false
                recent.removeAll()
                return
            }
            let value = scalar.value
            recent.append(value >= 0x41 && value <= 0x5A ? value + 0x20 : value)
            if recent.count > 4 { recent.removeFirst() }
            if recent.suffix(3).elementsEqual([0x3A, 0x2F, 0x2F]) || recent.elementsEqual([0x77, 0x77, 0x77, 0x2E]) { urlRun = true }
        }
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "\\", index + 1 < scalars.count {
                out.append(scalar)
                out.append(scalars[index + 1])
                note(scalars[index + 1])
                index += 2
                continue
            }
            if scalar == "`" {
                var end = index
                while end < scalars.count, scalars[end] == "`" { end += 1 }
                let length = end - index
                var closing: Int?
                if !unmatched.contains(length) {
                    var probe = end
                    while probe < scalars.count {
                        if scalars[probe] == "`" {
                            var runEnd = probe
                            while runEnd < scalars.count, scalars[runEnd] == "`" { runEnd += 1 }
                            if runEnd - probe == length { closing = probe; break }
                            probe = runEnd
                        } else {
                            probe += 1
                        }
                    }
                    if closing == nil { unmatched.insert(length) }
                }
                if let closing {
                    if urlRun { out.append(" ") }
                    for copied in scalars[index..<(closing + length)] { out.append(copied) }   // not append(contentsOf:)
                    index = closing + length
                    urlRun = false
                    recent.removeAll()
                } else {
                    for copied in scalars[index..<end] { out.append(copied) }
                    index = end
                    for _ in 0..<length { note("`") }
                }
                continue
            }
            out.append(scalar)
            note(scalar)
            index += 1
        }
        return String(out)
    }

    /// The length of the longest run of backticks in `text`.
    private static func longestBacktickRun(_ text: String) -> Int {
        var longest = 0
        var current = 0
        for scalar in text.unicodeScalars {
            current = scalar == "`" ? current + 1 : 0
            longest = max(longest, current)
        }
        return longest
    }

    /// An inline code span that holds `raw` and nothing else:
    /// - a line break inside becomes a space, so the span stays on one line;
    /// - the fence is one backtick longer than any run of backticks inside, and a space pads both sides when the
    ///   content starts or ends with a backtick (CommonMark);
    /// - content that starts with `=` or `$=` (after any whitespace, as JavaScript's `trim()` counts it) gets U+200B
    ///   in front, so Dataview does not read it as an inline query or inline script.
    private static func codeSpan(_ raw: String) -> String {
        var content = String(String.UnicodeScalarView(raw.unicodeScalars.map { $0 == "\n" ? " " : $0 }))
        // `trim()` removes the export's whitespace set and U+FEFF, and not U+200B.
        let afterSpaces = content.unicodeScalars.drop(while: { EpisodeNoteText.isWhitespace($0) || $0 == "\u{FEFF}" })
        if afterSpaces.first == "=" || afterSpaces.starts(with: ["$", "="]) { content = "\u{200B}" + content }
        let fence = String(repeating: "`", count: longestBacktickRun(content) + 1)
        let pad = content.unicodeScalars.first == "`" || content.unicodeScalars.last == "`" ? " " : ""
        return fence + pad + content + pad + fence
    }

    /// The text of a link that has none: its href, with every ASCII control and whitespace run turned into one space.
    private static func linkText(fromHref href: String) -> String {
        let spaced = String(String.UnicodeScalarView(href.unicodeScalars.map { isASCIIControl($0) ? " " : $0 }))
        return trimmingHTMLWhitespace(collapsingHTMLWhitespace(spaced))
    }

    private static func trimmingTrailingSpaces(_ text: String) -> String {
        var scalars = Substring(text).unicodeScalars
        while scalars.last == " " { scalars.removeLast() }
        return String(scalars)
    }

    /// Joins `pieces` into one string. A run of neighbouring text pieces is collapsed and then escaped as a unit
    /// (so a `#` is judged against the character that really follows it); markup is copied as is. A link that
    /// follows a `!` turns the `!` into `\!`, because `![` opens an image. Two code spans side by
    /// side get a space between them, because their fences would fuse. With
    /// `verbatim` (inside `code`) text is collapsed but not escaped. With `escapingTrailingHash`, a text run that
    /// ends the content also escapes its closing run of `#` (a heading's rule).
    private static func render(_ pieces: [Piece], verbatim: Bool, escapingTrailingHash: Bool = false) -> String {
        var out = ""
        var run = ""
        var previousWasCode = false
        func flush(isLast: Bool) {
            guard !run.isEmpty else { return }
            let collapsed = collapsingHTMLWhitespace(run)
            out += verbatim ? collapsed : EpisodeNoteText.escapeInline(collapsed, escapingTrailingHashRun: escapingTrailingHash && isLast)
            run = ""
        }
        for piece in pieces {
            switch piece {
            case .text(let text):
                run += text
                previousWasCode = false
            case .markup(let markup):
                flush(isLast: false)
                if markup.unicodeScalars.first == "[", out.unicodeScalars.last == "!" {
                    out.unicodeScalars.removeLast()
                    out += "\\!"
                }
                out += markup
                previousWasCode = false
            case .code(let code):
                flush(isLast: false)
                if previousWasCode { out += " " }
                out += code
                previousWasCode = true
            }
        }
        flush(isLast: true)
        return out
    }
}
