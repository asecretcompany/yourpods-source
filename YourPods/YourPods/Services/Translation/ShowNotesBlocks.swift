import Foundation
import os

/// Show notes cut into translatable blocks and rebuilt around their translation (the sync contract
/// `text.descriptionHtml`).
///
/// Pure Swift, no WebKit. The input is feed HTML of any quality; the output uses only `p br a ul ol li h1 h2 h3 h4
/// blockquote div`, which the web's `sanitizeDescription` allows. Inline markup other than links is dropped and
/// its text kept. A link splits its block, so its text is translated on its own and its `href`, `target` and `rel`
/// survive untouched.
struct ShowNotesBlocks: Equatable, Sendable {
    private static let log = Logger(subsystem: "com.yourpods", category: "translation")

    private enum Run: Equatable, Sendable {
        case text(String)
        case link(href: String, target: String?, rel: String?, text: String)
        case lineBreak
    }

    private enum Piece: Equatable, Sendable {
        case block(tag: String?, runs: [Run])
        case listOpen(String)
        case listClose(String)
    }

    private let pieces: [Piece]

    /// Cuts `html` into blocks. Plain text with no tags is one bare run.
    init(html: String) {
        pieces = Builder.pieces(from: Self.tokenize(html))
    }

    /// The strings to translate, in document order: every text run or link text that has a letter and is not a
    /// bare URL, trimmed of its edge spaces.
    var strings: [String] {
        var result: [String] = []
        for piece in pieces {
            guard case .block(_, let runs) = piece else { continue }
            for run in runs {
                switch run {
                case .text(let text) where Self.isSendable(text): result.append(Self.core(text))
                case .link(_, _, _, let text) where Self.isSendable(text): result.append(Self.core(text))
                default: break
                }
            }
        }
        return result
    }

    /// The notes with `translated` (one entry per `strings` element, in order) in place of the original runs.
    /// A run keeps the single space the original had at either end. Returns nil when the counts differ.
    func render(_ translated: [String]) -> String? {
        let expected = strings.count
        guard translated.count == expected else {
            Self.log.error("Show notes render skipped: \(translated.count) translations for \(expected) strings")
            return nil
        }
        var next = 0
        func take() -> String {
            defer { next += 1 }
            return translated[next]
        }
        var out = ""
        for piece in pieces {
            switch piece {
            case .listOpen(let tag):
                out += "<\(tag)>"
            case .listClose(let tag):
                out += "</\(tag)>"
            case .block(let tag, let runs):
                if let tag { out += "<\(tag)>" }
                for run in runs {
                    switch run {
                    case .lineBreak:
                        out += "<br>"
                    case .text(let text):
                        if Self.isSendable(text) {
                            let lead = text.hasPrefix(" ") ? " " : ""
                            let trail = text.hasSuffix(" ") ? " " : ""
                            out += lead + Self.escape(take()) + trail
                        } else {
                            out += Self.escape(text)
                        }
                    case .link(let href, let target, let rel, let text):
                        var open = "<a href=\"\(Self.escape(href))\""
                        if let target { open += " target=\"\(Self.escape(target))\"" }
                        if let rel { open += " rel=\"\(Self.escape(rel))\"" }
                        out += open + ">" + Self.escape(Self.isSendable(text) ? take() : text) + "</a>"
                    }
                }
                if let tag { out += "</\(tag)>" }
            }
        }
        return out
    }

    // MARK: - What is sent

    private static func isSendable(_ text: String) -> Bool {
        let core = core(text)
        guard core.contains(where: \.isLetter) else { return false }
        guard let expression = bareURLExpression else {
            log.error("Show notes bare-URL pattern failed to compile")
            return true
        }
        return expression.firstMatch(in: core, range: NSRange(location: 0, length: (core as NSString).length)) == nil
    }

    private static let bareURLExpression = try? NSRegularExpression(
        pattern: #"^(https?://|www\.)\S+$"#, options: .caseInsensitive)

    private static func core(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: " "))
    }

    private static func escape(_ text: String) -> String {
        var out = ""
        for character in text {
            switch character {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            default: out.append(character)
            }
        }
        return out
    }

    // MARK: - Tokenizer

    private enum Token {
        case text(String)
        case open(name: String, attributes: [String: String])
        case close(name: String)
    }

    private static func tokenize(_ html: String) -> [Token] {
        let scalars = html.unicodeScalars
        var tokens: [Token] = []
        var text = ""
        var index = scalars.startIndex
        // Once a scan finds no ">" after some "<", none follows any later "<" either: stop looking.
        var moreTagEnds = true

        func flushText() {
            if !text.isEmpty {
                tokens.append(.text(text))
                text = ""
            }
        }

        while index < scalars.endIndex {
            let scalar = scalars[index]
            guard scalar == "<" else {
                text.unicodeScalars.append(scalar)
                index = scalars.index(after: index)
                continue
            }
            if html[index...].hasPrefix("<!--") {
                flushText()
                let from = scalars.index(index, offsetBy: 4)
                index = html.range(of: "-->", range: from..<html.endIndex)?.upperBound ?? html.endIndex
                continue
            }
            // A "<" that no letter, "/", "!" or "?" follows opens nothing ("a < b"): it is text, and the rest of the document is
            // not scanned for a ">" to close it (that scan made a run of such brackets quadratic).
            let next = scalars.index(after: index)
            guard next < scalars.endIndex, Self.canOpenMarkup(scalars[next]) else {
                text.unicodeScalars.append(scalar)
                index = next
                continue
            }
            let foundEnd = moreTagEnds ? tagEnd(in: scalars, from: index) : nil
            if foundEnd == nil { moreTagEnds = false }
            guard let end = foundEnd else {
                text.unicodeScalars.append(scalar)
                index = scalars.index(after: index)
                continue
            }
            let bodyStart = scalars.index(after: index)
            var body = String(scalars[bodyStart..<end])
            let after = scalars.index(after: end)
            if body.hasPrefix("!") || body.hasPrefix("?") {
                // A doctype, CDATA or processing instruction: nothing to translate or keep.
                flushText()
                index = after
                continue
            }
            let isClosing = body.hasPrefix("/")
            if isClosing { body.removeFirst() }
            let rawName = String(body.prefix { !$0.isWhitespace && $0 != "/" })
            let name = rawName.lowercased()
            guard let first = name.unicodeScalars.first, first.isASCII, CharacterSet.letters.contains(first) else {
                // "a < b > c": the "<" is just text.
                text.unicodeScalars.append(scalar)
                index = scalars.index(after: index)
                continue
            }
            flushText()
            if isClosing {
                tokens.append(.close(name: name))
                index = after
            } else if name == "script" || name == "style" {
                let closing = html.range(of: "</\(name)", options: .caseInsensitive, range: after..<html.endIndex)
                if let closing, let gt = html.range(of: ">", range: closing.upperBound..<html.endIndex) {
                    index = gt.upperBound
                } else {
                    index = html.endIndex
                }
            } else {
                tokens.append(.open(name: name, attributes: attributes(in: String(body.dropFirst(rawName.count)))))
                index = after
            }
        }
        flushText()
        return tokens
    }

    /// True for what may follow a "<" that starts markup: an ASCII letter (a tag), "/" (a closing tag), "!" or "?".
    private static func canOpenMarkup(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "/" || scalar == "!" || scalar == "?" || (scalar.isASCII && CharacterSet.letters.contains(scalar))
    }

    /// The index of the `>` that ends the tag starting at `start`. A `>` inside a quoted attribute value (a quote
    /// that follows `=`) does not end it. Falls back to the first `>` when a quote never closes.
    private static func tagEnd(in scalars: String.UnicodeScalarView, from start: String.Index) -> String.Index? {
        var quote: Unicode.Scalar?
        var lastSignificant: Unicode.Scalar?
        var index = scalars.index(after: start)
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if let open = quote {
                if scalar == open { quote = nil }
            } else if (scalar == "\"" || scalar == "'") && lastSignificant == "=" {
                quote = scalar
            } else if scalar == ">" {
                return index
            }
            if !CharacterSet.whitespacesAndNewlines.contains(scalar) { lastSignificant = scalar }
            index = scalars.index(after: index)
        }
        return scalars[start...].firstIndex(of: ">")
    }

    // An attribute name starts at the beginning or after whitespace, a "/" (`<a/href=…>`) or a closing quote (`href="x"target=…`),
    // so `:href` and `_href` are not `href`.
    private static let attributeExpression = try? NSRegularExpression(
        pattern: #"(?<![^\s/"'])([A-Za-z][A-Za-z0-9_:-]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))"#)

    /// Attribute names lowercased, values entity-decoded. The first occurrence of a name wins.
    private static func attributes(in text: String) -> [String: String] {
        guard let expression = attributeExpression else {
            log.error("Show notes attribute pattern failed to compile")
            return [:]
        }
        let source = text as NSString
        var result: [String: String] = [:]
        for match in expression.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let name = source.substring(with: match.range(at: 1)).lowercased()
            guard result[name] == nil else { continue }
            let value = (2...4).lazy.map { match.range(at: $0) }.first { $0.location != NSNotFound }
                .map { source.substring(with: $0) } ?? ""
            result[name] = decodingEntities(value)
        }
        return result
    }

    // MARK: - Entities

    private static let namedEntityExpression = try? NSRegularExpression(pattern: "&([A-Za-z][A-Za-z0-9]*);")

    /// The four names `TranscriptService.decodingHTMLEntities` decodes last, together with `&amp;`, so that
    /// `&amp;lt;` stays `&lt;`. They are left to it.
    private static let markupEntities: Set<String> = ["amp", "lt", "gt", "quot"]

    /// HTML text with its entities decoded once: the HTML 4 named entities here, then whatever
    /// `TranscriptService.decodingHTMLEntities` covers (numeric entities, `&lt; &gt; &quot; &amp;`). An unknown
    /// name stays as written. A decoded character is never `&`, so the second step cannot decode it again.
    private static func decodingEntities(_ string: String) -> String {
        guard string.contains("&") else { return string }
        var named = string
        if let expression = namedEntityExpression {
            let source = string as NSString
            var result = ""
            var cursor = 0
            for match in expression.matches(in: string, range: NSRange(location: 0, length: source.length)) {
                let name = source.substring(with: match.range(at: 1))
                guard !markupEntities.contains(name), let code = namedEntities[name], let scalar = Unicode.Scalar(code) else {
                    continue
                }
                result += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                result.unicodeScalars.append(scalar)
                cursor = match.range.location + match.range.length
            }
            named = result + source.substring(from: cursor)
        } else {
            log.error("Show notes entity pattern failed to compile")
        }
        return TranscriptService.decodingHTMLEntities(named)
    }

    /// The 252 named entities of HTML 4.01 (Latin-1, symbols and special characters) and their code points.
    private static let namedEntities: [String: UInt32] = [
        "quot": 0x22, "amp": 0x26, "lt": 0x3C, "gt": 0x3E, "nbsp": 0xA0, "iexcl": 0xA1, "cent": 0xA2, "pound": 0xA3,
        "curren": 0xA4, "yen": 0xA5, "brvbar": 0xA6, "sect": 0xA7, "uml": 0xA8, "copy": 0xA9, "ordf": 0xAA,
        "laquo": 0xAB, "not": 0xAC, "shy": 0xAD, "reg": 0xAE, "macr": 0xAF, "deg": 0xB0, "plusmn": 0xB1,
        "sup2": 0xB2, "sup3": 0xB3, "acute": 0xB4, "micro": 0xB5, "para": 0xB6, "middot": 0xB7, "cedil": 0xB8,
        "sup1": 0xB9, "ordm": 0xBA, "raquo": 0xBB, "frac14": 0xBC, "frac12": 0xBD, "frac34": 0xBE, "iquest": 0xBF,
        "Agrave": 0xC0, "Aacute": 0xC1, "Acirc": 0xC2, "Atilde": 0xC3, "Auml": 0xC4, "Aring": 0xC5, "AElig": 0xC6,
        "Ccedil": 0xC7, "Egrave": 0xC8, "Eacute": 0xC9, "Ecirc": 0xCA, "Euml": 0xCB, "Igrave": 0xCC, "Iacute": 0xCD,
        "Icirc": 0xCE, "Iuml": 0xCF, "ETH": 0xD0, "Ntilde": 0xD1, "Ograve": 0xD2, "Oacute": 0xD3, "Ocirc": 0xD4,
        "Otilde": 0xD5, "Ouml": 0xD6, "times": 0xD7, "Oslash": 0xD8, "Ugrave": 0xD9, "Uacute": 0xDA, "Ucirc": 0xDB,
        "Uuml": 0xDC, "Yacute": 0xDD, "THORN": 0xDE, "szlig": 0xDF, "agrave": 0xE0, "aacute": 0xE1, "acirc": 0xE2,
        "atilde": 0xE3, "auml": 0xE4, "aring": 0xE5, "aelig": 0xE6, "ccedil": 0xE7, "egrave": 0xE8, "eacute": 0xE9,
        "ecirc": 0xEA, "euml": 0xEB, "igrave": 0xEC, "iacute": 0xED, "icirc": 0xEE, "iuml": 0xEF, "eth": 0xF0,
        "ntilde": 0xF1, "ograve": 0xF2, "oacute": 0xF3, "ocirc": 0xF4, "otilde": 0xF5, "ouml": 0xF6, "divide": 0xF7,
        "oslash": 0xF8, "ugrave": 0xF9, "uacute": 0xFA, "ucirc": 0xFB, "uuml": 0xFC, "yacute": 0xFD, "thorn": 0xFE,
        "yuml": 0xFF, "OElig": 0x152, "oelig": 0x153, "Scaron": 0x160, "scaron": 0x161, "Yuml": 0x178, "fnof": 0x192,
        "circ": 0x2C6, "tilde": 0x2DC, "Alpha": 0x391, "Beta": 0x392, "Gamma": 0x393, "Delta": 0x394,
        "Epsilon": 0x395, "Zeta": 0x396, "Eta": 0x397, "Theta": 0x398, "Iota": 0x399, "Kappa": 0x39A,
        "Lambda": 0x39B, "Mu": 0x39C, "Nu": 0x39D, "Xi": 0x39E, "Omicron": 0x39F, "Pi": 0x3A0, "Rho": 0x3A1,
        "Sigma": 0x3A3, "Tau": 0x3A4, "Upsilon": 0x3A5, "Phi": 0x3A6, "Chi": 0x3A7, "Psi": 0x3A8, "Omega": 0x3A9,
        "alpha": 0x3B1, "beta": 0x3B2, "gamma": 0x3B3, "delta": 0x3B4, "epsilon": 0x3B5, "zeta": 0x3B6, "eta": 0x3B7,
        "theta": 0x3B8, "iota": 0x3B9, "kappa": 0x3BA, "lambda": 0x3BB, "mu": 0x3BC, "nu": 0x3BD, "xi": 0x3BE,
        "omicron": 0x3BF, "pi": 0x3C0, "rho": 0x3C1, "sigmaf": 0x3C2, "sigma": 0x3C3, "tau": 0x3C4, "upsilon": 0x3C5,
        "phi": 0x3C6, "chi": 0x3C7, "psi": 0x3C8, "omega": 0x3C9, "thetasym": 0x3D1, "upsih": 0x3D2, "piv": 0x3D6,
        "ensp": 0x2002, "emsp": 0x2003, "thinsp": 0x2009, "zwnj": 0x200C, "zwj": 0x200D, "lrm": 0x200E,
        "rlm": 0x200F, "ndash": 0x2013, "mdash": 0x2014, "lsquo": 0x2018, "rsquo": 0x2019, "sbquo": 0x201A,
        "ldquo": 0x201C, "rdquo": 0x201D, "bdquo": 0x201E, "dagger": 0x2020, "Dagger": 0x2021, "bull": 0x2022,
        "hellip": 0x2026, "permil": 0x2030, "prime": 0x2032, "Prime": 0x2033, "lsaquo": 0x2039, "rsaquo": 0x203A,
        "oline": 0x203E, "frasl": 0x2044, "euro": 0x20AC, "image": 0x2111, "weierp": 0x2118, "real": 0x211C,
        "trade": 0x2122, "alefsym": 0x2135, "larr": 0x2190, "uarr": 0x2191, "rarr": 0x2192, "darr": 0x2193,
        "harr": 0x2194, "crarr": 0x21B5, "lArr": 0x21D0, "uArr": 0x21D1, "rArr": 0x21D2, "dArr": 0x21D3,
        "hArr": 0x21D4, "forall": 0x2200, "part": 0x2202, "exist": 0x2203, "empty": 0x2205, "nabla": 0x2207,
        "isin": 0x2208, "notin": 0x2209, "ni": 0x220B, "prod": 0x220F, "sum": 0x2211, "minus": 0x2212,
        "lowast": 0x2217, "radic": 0x221A, "prop": 0x221D, "infin": 0x221E, "ang": 0x2220, "and": 0x2227,
        "or": 0x2228, "cap": 0x2229, "cup": 0x222A, "int": 0x222B, "there4": 0x2234, "sim": 0x223C, "cong": 0x2245,
        "asymp": 0x2248, "ne": 0x2260, "equiv": 0x2261, "le": 0x2264, "ge": 0x2265, "sub": 0x2282, "sup": 0x2283,
        "nsub": 0x2284, "sube": 0x2286, "supe": 0x2287, "oplus": 0x2295, "otimes": 0x2297, "perp": 0x22A5,
        "sdot": 0x22C5, "lceil": 0x2308, "rceil": 0x2309, "lfloor": 0x230A, "rfloor": 0x230B, "lang": 0x2329,
        "rang": 0x232A, "loz": 0x25CA, "spades": 0x2660, "clubs": 0x2663, "hearts": 0x2665, "diams": 0x2666
    ]

    // MARK: - Builder

    private struct OpenLink {
        var href: String
        var target: String?
        var rel: String?
        var text = ""
    }

    private enum Builder {
        static let blockTags: Set<String> = ["p", "li", "h1", "h2", "h3", "h4", "blockquote", "div"]
        static let listTags: Set<String> = ["ul", "ol"]

        static func pieces(from tokens: [Token]) -> [Piece] {
            var pieces: [Piece] = []
            var tag: String?
            var runs: [Run] = []
            var link: OpenLink?

            func closeLink() {
                guard let open = link else { return }
                runs.append(.link(href: open.href, target: open.target, rel: open.rel, text: open.text))
                link = nil
            }

            func flush() {
                closeLink()
                let normalized = normalize(runs)
                if !normalized.isEmpty { pieces.append(.block(tag: tag, runs: normalized)) }
                tag = nil
                runs = []
            }

            for token in tokens {
                switch token {
                case .text(let raw):
                    let text = ShowNotesBlocks.decodingEntities(raw)
                    if link != nil {
                        link?.text += text
                    } else if case .text(let previous)? = runs.last {
                        runs[runs.count - 1] = .text(previous + text)
                    } else {
                        runs.append(.text(text))
                    }
                case .open(let name, let attributes):
                    if blockTags.contains(name) {
                        flush()
                        tag = name
                    } else if listTags.contains(name) {
                        flush()
                        pieces.append(.listOpen(name))
                    } else if name == "br" {
                        closeLink()
                        runs.append(.lineBreak)
                    } else if name == "a" {
                        closeLink()
                        // An anchor without an href (`<a name="top">`) is inline text, not a link.
                        if let href = attributes["href"] {
                            link = OpenLink(href: href, target: attributes["target"], rel: attributes["rel"])
                        }
                    }
                case .close(let name):
                    if blockTags.contains(name) {
                        flush()
                    } else if listTags.contains(name) {
                        flush()
                        pieces.append(.listClose(name))
                    } else if name == "a" {
                        closeLink()
                    }
                }
            }
            flush()
            return pieces
        }

        /// Collapses whitespace, drops empty runs and links, moves a link's edge spaces outside it, then strips breaks
        /// and spaces off both ends.
        static func normalize(_ runs: [Run]) -> [Run] {
            var expanded: [Run] = []
            for run in runs {
                guard case .link(let href, let target, let rel, let text) = run else {
                    expanded.append(run)
                    continue
                }
                let collapsed = collapse(text)
                let core = collapsed.trimmingCharacters(in: CharacterSet(charactersIn: " "))
                if core.isEmpty {
                    if !collapsed.isEmpty { expanded.append(.text(" ")) }
                    continue
                }
                if collapsed.hasPrefix(" ") { expanded.append(.text(" ")) }
                expanded.append(.link(href: href, target: target, rel: rel, text: core))
                if collapsed.hasSuffix(" ") { expanded.append(.text(" ")) }
            }
            // Adjacent text runs become one, so a space moved out of a link joins its neighbour's.
            var result: [Run] = []
            for run in expanded {
                guard case .text(let text) = run else {
                    result.append(run)
                    continue
                }
                let collapsed = collapse(text)
                if collapsed.isEmpty { continue }
                if case .text(let previous)? = result.last {
                    result[result.count - 1] = .text(collapse(previous + collapsed))
                } else {
                    result.append(.text(collapsed))
                }
            }
            while let first = result.first {
                if case .lineBreak = first {
                    result.removeFirst()
                } else if case .text(let text) = first, text.hasPrefix(" ") {
                    let trimmed = String(text.dropFirst())
                    if trimmed.isEmpty { result.removeFirst() } else { result[0] = .text(trimmed) }
                } else {
                    break
                }
            }
            while let last = result.last {
                if case .lineBreak = last {
                    result.removeLast()
                } else if case .text(let text) = last, text.hasSuffix(" ") {
                    let trimmed = String(text.dropLast())
                    if trimmed.isEmpty { result.removeLast() } else { result[result.count - 1] = .text(trimmed) }
                } else {
                    break
                }
            }
            return result
        }

        /// Every run of whitespace (including U+00A0) becomes one space.
        static func collapse(_ text: String) -> String {
            var out = ""
            var pendingSpace = false
            for character in text {
                if character.isWhitespace {
                    pendingSpace = true
                } else {
                    if pendingSpace { out += " " }
                    pendingSpace = false
                    out.append(character)
                }
            }
            return pendingSpace ? out + " " : out
        }
    }
}
