import Foundation
import os
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - HTML Utilities

extension String {

    /// Show notes larger than this skip the WebKit importer and render as plain text.
    static let showNotesImportByteLimit = 100_000

    // Elements whose content is code or embedded media are dropped whole, with their content.
    private static let showNotesDroppedElements: Set<String> = [
        "script", "style", "svg", "iframe", "object", "video", "audio", "template", "head",
    ]
    // Of those, an unclosed one takes the rest of the notes only when its content is raw text; the others lose
    // just their opening tag.
    private static let showNotesRawTextElements: Set<String> = ["script", "style"]
    // Block elements outside the allow-list are rewritten as `div`, so their text keeps its own line.
    private static let showNotesBlockElements: Set<String> = [
        "section", "article", "header", "footer", "dl", "dt", "dd", "figcaption", "caption", "address",
    ]
    private static let showNotesHref = try? NSRegularExpression(
        pattern: "\\bhref\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s\"'>]+))",
        options: .caseInsensitive)
    private static let showNotesAllowedTags: Set<String> = [
        "p", "br", "div", "span", "b", "strong", "i", "em", "u", "s", "small", "sub", "sup", "a", "ul", "ol", "li",
        "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "pre", "code", "hr",
        "table", "thead", "tbody", "tr", "td", "th",
    ]
    private static let showNotesLinkSchemes: Set<String> = ["http", "https", "mailto"]

    /// An allow-listed rewrite of show-notes HTML for the WebKit importer: formatting tags without attributes,
    /// and links whose `href` is http(s) or mailto. Nothing that would make the importer load a resource survives.
    /// Text between tags has its `<` and `>` escaped, so only tags written here reach the importer; entities
    /// (`&amp;`, `&nbsp;`) pass through as text. One forward pass, so a hostile feed can't make it rescan.
    func showNotesImportHTML() -> String {
        let bytes = Array(utf8)
        let count = bytes.count
        var output: [UInt8] = []
        output.reserveCapacity(count)
        // The next `>` at or after a position; one forward search serves every opener before it.
        var nextGT = -1
        func gt(from start: Int) -> Int? {
            if nextGT == count { return nil }   // an earlier search found none, so none follows
            if nextGT >= start { return nextGT }
            nextGT = bytes[start...].firstIndex(of: UInt8(ascii: ">")) ?? count
            return nextGT == count ? nil : nextGT
        }
        // The next occurrence of a byte at or after a position, cached per byte like `gt`: searches only move forward.
        var nextByte: [UInt8: Int] = [:]
        func next(_ target: UInt8, from start: Int) -> Int? {
            if let cached = nextByte[target], cached == count || cached >= start { return cached == count ? nil : cached }
            let found = start < count ? (bytes[start...].firstIndex(of: target) ?? count) : count
            nextByte[target] = found
            return found == count ? nil : found
        }
        // The `>` that ends a tag. A quoted attribute value (a quote right after `=`) may contain `>`; one that is
        // unterminated before the next `<` falls back to the plain next `>`, as does a tag broken by a `<`. Each scan
        // stops at the first `<` outside quotes, and the caller resumes at or before it, so the work stays linear.
        func tagEnd(from start: Int) -> Int? {
            guard let plain = gt(from: start) else { return nil }
            var position = start
            var afterEquals = false
            while position < count {
                let byte = bytes[position]
                if byte == UInt8(ascii: ">") { return position }
                if byte == UInt8(ascii: "<") { return plain }
                if afterEquals, byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                    let close = next(byte, from: position + 1) ?? count
                    guard close < (next(UInt8(ascii: "<"), from: position + 1) ?? count) else {
                        return gt(from: position)
                    }
                    position = close + 1
                    afterEquals = false
                    continue
                }
                if byte == UInt8(ascii: "=") {
                    afterEquals = true
                } else if !(byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t")
                            || byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r")) {
                    afterEquals = false
                }
                position += 1
            }
            return plain
        }
        // Where a dropped element's closer starts: `</name` followed by a non-name byte, so `</head` never matches
        // `</header`. Cached per name; a failed search means no closer follows.
        var closers: [String: Int] = [:]
        func closer(of name: String, from start: Int) -> Int? {
            if let cached = closers[name], cached == count || cached >= start { return cached == count ? nil : cached }
            let needle = Array("</\(name)".utf8)
            var from = start
            var found = count
            while let hit = Self.find(bytes, needle, from: from, caseInsensitive: true) {
                let after = hit + needle.count
                if after >= count || !(Self.isASCIILetter(bytes[after]) || Self.isASCIIDigit(bytes[after])) {
                    found = hit
                    break
                }
                from = hit + 1
            }
            closers[name] = found
            return found == count ? nil : found
        }
        var index = 0
        while index < count {
            let byte = bytes[index]
            guard byte == UInt8(ascii: "<") else {
                if byte == UInt8(ascii: ">") { output += Array("&gt;".utf8) } else { output.append(byte) }
                index += 1
                continue
            }
            if Self.hasPrefix(bytes, "<!--", at: index) {
                index = Self.find(bytes, "-->", from: index + 4).map { $0 + 3 } ?? count
                continue
            }
            if index + 1 < count, bytes[index + 1] == UInt8(ascii: "!") || bytes[index + 1] == UInt8(ascii: "?") {
                // A doctype or processing instruction: drop it up to its `>`.
                index = gt(from: index + 2).map { $0 + 1 } ?? count
                continue
            }
            var cursor = index + 1
            let closing = cursor < count && bytes[cursor] == UInt8(ascii: "/")
            if closing { cursor += 1 }
            let nameStart = cursor
            while cursor < count, Self.isASCIILetter(bytes[cursor])
                    || (cursor > nameStart && Self.isASCIIDigit(bytes[cursor])) {
                cursor += 1
            }
            guard cursor > nameStart, let end = tagEnd(from: cursor) else {
                output += Array("&lt;".utf8)
                index += 1
                continue
            }
            let name = String(decoding: bytes[nameStart..<cursor], as: UTF8.self).lowercased()
            index = end + 1
            if !closing && Self.showNotesDroppedElements.contains(name) {
                // Drop the element with its content. A self-closed one has none; an unclosed one loses only its
                // opening tag, except script and style, which take the rest of the notes with them.
                if bytes[end - 1] == UInt8(ascii: "/") { continue }
                if let close = closer(of: name, from: index) {
                    index = gt(from: close).map { $0 + 1 } ?? count
                } else if Self.showNotesRawTextElements.contains(name) {
                    index = count
                }
                continue
            }
            let emitted = Self.showNotesBlockElements.contains(name) ? "div" : name
            guard Self.showNotesAllowedTags.contains(emitted) else { continue }
            if closing {
                output += Array("</\(emitted)>".utf8)
            } else if name == "a",
                      let href = Self.showNotesLink(in: String(decoding: bytes[cursor..<end], as: UTF8.self)) {
                output += Array("<a href=\"\(href.replacingOccurrences(of: "\"", with: "&quot;"))\">".utf8)
            } else {
                output += Array("<\(emitted)>".utf8)
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    private static func isASCIILetter(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte | 0x20)
    }

    private static func isASCIIDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    private static func hasPrefix(_ bytes: [UInt8], _ prefix: String, at index: Int) -> Bool {
        let needle = Array(prefix.utf8)
        return index + needle.count <= bytes.count && Array(bytes[index..<index + needle.count]) == needle
    }

    /// First occurrence of `needle` at or after `start`. The needles are a few bytes long, so this stays linear.
    private static func find(_ bytes: [UInt8], _ needle: String, from start: Int) -> Int? {
        find(bytes, Array(needle.utf8), from: start, caseInsensitive: false)
    }

    private static func find(_ bytes: [UInt8], _ needle: [UInt8], from start: Int, caseInsensitive: Bool) -> Int? {
        guard !needle.isEmpty, start + needle.count <= bytes.count else { return nil }
        let fold: (UInt8) -> UInt8 = { caseInsensitive && isASCIILetter($0) ? $0 | 0x20 : $0 }
        let folded = needle.map(fold)
        var index = start
        while index + folded.count <= bytes.count {
            var offset = 0
            while offset < folded.count, fold(bytes[index + offset]) == folded[offset] { offset += 1 }
            if offset == folded.count { return index }
            index += 1
        }
        return nil
    }

    private static func showNotesLink(in attributes: String) -> String? {
        let range = NSRange(attributes.startIndex..., in: attributes)
        guard let match = showNotesHref?.firstMatch(in: attributes, range: range) else { return nil }
        let value = (1...3).lazy.compactMap { Range(match.range(at: $0), in: attributes) }.first
            .map { String(attributes[$0]).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let value, let colon = value.firstIndex(of: ":"),
              showNotesLinkSchemes.contains(value[..<colon].lowercased()) else { return nil }
        return value
    }
    
    /// Strips HTML tags using a lightweight regex approach.
    /// Suitable for list views where full HTML rendering isn't needed.
    func strippingHTML() -> String {
        // Tags first, then decode entities exactly once (`&amp;` last), then strip again so stored
        // double-escaped markup such as `&lt;p&gt;` is still removed. Decoding first would let the tag
        // pattern eat text such as `x &lt; y &gt; z`.
        var result = self
        if result.contains("<") || result.contains("&") {
            result = StrippingHTMLPattern.strippingTags(result)
            result = TranscriptService.decodingHTMLEntities(result)
            result = StrippingHTMLPattern.strippingTags(result)
        }

        // Clean up excessive whitespace/newlines
        let lines = result.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        
        return lines.joined(separator: "\n")
    }
    
    /// Converts an HTML string to an `AttributedString` for SwiftUI `Text`.
    /// Falls back to `strippingHTML()` if conversion fails.
    /// Injects base CSS to match the system font appearance.
    @MainActor
    func htmlAttributedString(baseSize: CGFloat = 15) -> AttributedString {
        let byteCount = utf8.count
        guard byteCount <= Self.showNotesImportByteLimit else {
            Logger(subsystem: "com.yourpods", category: "html")
                .notice("Show notes are \(byteCount) bytes, over the import limit; rendering plain text")
            return AttributedString(self.strippingHTML())
        }
        // Build a color hex for the label color
        let colorHex: String
        #if os(iOS)
        do {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            UIColor.label.getRed(&r, green: &g, blue: &b, alpha: &a)
            colorHex = String(format: "#%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255))
        }
        #else
        // macOS: NSColor.labelColor is a catalog color — must convert to sRGB first
        if let rgbColor = NSColor.labelColor.usingColorSpace(.sRGB) {
            colorHex = String(format: "#%02X%02X%02X",
                              Int(rgbColor.redComponent * 255),
                              Int(rgbColor.greenComponent * 255),
                              Int(rgbColor.blueComponent * 255))
        } else {
            colorHex = "#FFFFFF" // Fallback for dark mode
        }
        #endif
        
        let css = """
        <style>
        body {
            font-family: -apple-system, system-ui;
            font-size: \(baseSize)px;
            line-height: 1.4;
            color: \(colorHex);
        }
        a { color: #007AFF; }
        </style>
        """
        // The CSS block is ours, so it is prepended after sanitizing.
        let html = css + showNotesImportHTML()
        
        guard let data = html.data(using: .utf8) else {
            return AttributedString(self.strippingHTML())
        }
        
        // NSAttributedString(data:options:.html) internally uses WebKit, which can
        // throw an Objective-C assertion failure (NSException) when called during
        // certain run loop phases (e.g., FBSSceneSnapshotAction for the app switcher).
        // Swift's try/catch cannot intercept ObjC exceptions, so we use an ObjC
        // @try/@catch wrapper to prevent the crash and fall back to strippingHTML().
        var nsAttr: NSAttributedString?
        let error = ObjCExceptionCatcher.catch {
            nsAttr = try? NSAttributedString(
                data: data,
                options: [
                    .documentType: NSAttributedString.DocumentType.html,
                    .characterEncoding: String.Encoding.utf8.rawValue
                ],
                documentAttributes: nil
            )
        }
        
        if let error {
            Logger(subsystem: "com.yourpods", category: "html")
                .warning("HTML rendering threw ObjC exception, falling back to stripped text: \(error.localizedDescription)")
            return AttributedString(self.strippingHTML())
        }
        
        guard let nsAttr else {
            return AttributedString(self.strippingHTML())
        }
        
        return AttributedString(nsAttr)
    }
}

extension String {
    /// A show's description for its page: links work, and the view's own caption font (with Dynamic Type) and secondary style draw
    /// the text. HTML goes through the notes' import, for its links and paragraphs, minus the import's fixed font and body color. A
    /// plain-text description skips WebKit, which would join its lines into one paragraph, and keeps them. WebKit-backed: call it
    /// from a task, never from `body`.
    @MainActor
    func showDescriptionAttributedString() -> AttributedString {
        guard range(of: "<[A-Za-z!/]", options: .regularExpression) != nil else {
            return AttributedString(strippingHTML()).linkingBareAddresses()
        }
        return htmlAttributedString(baseSize: 12).linkingBareAddresses().withoutImportedTextStyle()
    }
}

/// The patterns `strippingHTML()` applies, compiled once.
private enum StrippingHTMLPattern {
    /// `<br>`, `<br/>`, `<br />`.
    static let lineBreak = try? NSRegularExpression(pattern: "<br\\s*/?>", options: .caseInsensitive)
    /// Block closes that separate paragraphs.
    static let blockClose = try? NSRegularExpression(pattern: "</(?:p|div|li|h[1-6])>", options: .caseInsensitive)
    /// Comments, and tags that start with a letter, so text such as `< y` or `<3` survives.
    static let tag = try? NSRegularExpression(pattern: "<!--[\\s\\S]*?-->|</?[A-Za-z][^>]*>", options: [])

    /// Turns line breaks and block closes into newlines and removes every other tag.
    static func strippingTags(_ string: String) -> String {
        var result = string
        for (regex, template) in [(lineBreak, "\n"), (blockClose, "\n"), (tag, "")] {
            guard let regex else { continue }
            result = regex.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..., in: result),
                withTemplate: template
            )
        }
        return result
    }
}
