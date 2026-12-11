// YourPods/YourPods/Services/OPMLReader.swift
import Foundation
import os

/// Reads the OPML files other podcast apps write.
///
/// Up to three passes, each tried only when the one before fails:
/// 1. a strict `XMLParser` pass;
/// 2. the same pass after escaping every `&` that doesn't begin an entity (Google Takeout's files);
/// 3. a forgiving scan of the `<outline …>` tags themselves, closing whatever a truncated file left open.
/// The folder rules then run on whichever outline tree a pass produced.
enum OPMLReader {
    fileprivate static let logger = Logger(subsystem: "com.yourpods", category: "import")

    /// One `<outline>` and the outlines it encloses.
    struct Node: Equatable {
        var attributes: [String: String]
        var children: [Node] = []

        /// The attribute called `name`, matched in any letter case (`xmlUrl`, `XMLURL`, `xmlurl`).
        func attribute(_ name: String) -> String? {
            if let exact = attributes[name] { return exact }
            let lower = name.lowercased()
            return attributes.first { $0.key.lowercased() == lower }?.value
        }
    }

    private static let wrapperNames: Set<String> = ["feeds", "podcasts", "subscriptions"]
    private static let skippedTypes: Set<String> = ["podcast-episode", "podcast-playlist"]

    static func read(_ data: Data) -> OPMLImportResult {
        let text = droppingDeclaredEncoding(decodedText(data))
        if let roots = StrictOutlineParser.parse(Data(text.utf8)) {
            return assemble(roots, recovered: false)
        }
        if let roots = StrictOutlineParser.parse(Data(escapingStrayAmpersands(text).utf8)) {
            logger.notice("OPML: read after escaping stray ampersands")
            return assemble(roots, recovered: true)
        }
        logger.notice("OPML: the file isn't well formed; reading its outline tags directly")
        return assemble(ForgivingOutlineScanner.scan(text), recovered: true)
    }

    // MARK: - Text

    /// UTF-16 by its byte-order mark, else UTF-8 without its mark, else Latin-1.
    static func decodedText(_ data: Data) -> String {
        let bytes = [UInt8](data.prefix(3))
        if bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16) ?? ""
        }
        let body = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data
        return String(data: body, encoding: .utf8) ?? String(data: body, encoding: .isoLatin1) ?? ""
    }

    /// The text is parsed as UTF-8 whatever it was, so a declared encoding would no longer be true.
    /// Only the XML declaration is edited: it is legal only at the start of the document, so the search
    /// is confined to a short prefix and a long file is never rescanned.
    private static func droppingDeclaredEncoding(_ text: String) -> String {
        let prefix = text.prefix(1_024)
        guard let end = prefix.firstIndex(of: ">"),
              prefix.drop(while: { $0.isWhitespace }).hasPrefix("<?xml") else { return text }
        let declaration = text[...end]
        let edited = declaration.replacingOccurrences(of: #"(<\?xml[^>]*?)\s+encoding\s*=\s*["'][^"']*["']"#, with: "$1",
                                                      options: [.regularExpression, .caseInsensitive])
        return edited + text[text.index(after: end)...]
    }

    /// Escapes every `&` that doesn't begin one of XML's entities or a character reference.
    static func escapingStrayAmpersands(_ text: String) -> String {
        text.replacingOccurrences(of: #"&(?!(?:amp|lt|gt|quot|apos|#[0-9]+|#[xX][0-9A-Fa-f]+);)"#, with: "&amp;",
                                  options: .regularExpression)
    }

    // MARK: - Folder rules

    static func assemble(_ roots: [Node], recovered: Bool) -> OPMLImportResult {
        // Prune first, so Overcast's playlists folder doesn't hide its "feeds" wrapper (P1).
        var top = roots.filter(containsShow)
        if top.count == 1, feedAttribute(of: top[0]) == nil, !top[0].children.isEmpty,
           let name = folderName(top[0]), wrapperNames.contains(name.lowercased()) {
            top = top[0].children
        }
        var builder = Builder()
        for node in top { builder.visit(node, folder: nil) }
        return builder.result(recovered: recovered)
    }

    /// `xmlUrl` in any case, or `url` on `type="rss"`. Present-but-empty is returned as "".
    static func feedAttribute(of node: Node) -> String? {
        if let xmlUrl = node.attribute("xmlUrl") { return xmlUrl }
        if node.attribute("type")?.lowercased() == "rss" { return node.attribute("url") }
        return nil
    }

    static func folderName(_ node: Node) -> String? {
        for key in ["text", "title"] {
            if let value = node.attribute(key)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        return nil
    }

    static func isSkipped(_ node: Node) -> Bool {
        skippedTypes.contains(node.attribute("type")?.lowercased() ?? "")
    }

    static func containsShow(_ node: Node) -> Bool {
        if isSkipped(node) { return false }
        if let raw = feedAttribute(of: node), FeedAddress.normalize(raw) != nil { return true }
        return node.children.contains(where: containsShow)
    }

    /// Our own exports' per-podcast settings (unchanged from the old parser's `parseYourPodsAttributes`).
    static func settings(from attributes: [String: String]) -> PodcastSettings {
        var settings = PodcastSettings()
        if let speedStr = attributes["yourpods:playbackSpeed"], let speed = Double(speedStr) {
            // A hand-edited or third-party file can carry anything; a rate of 0 plays silence.
            if speed.isFinite && speed > 0 {
                settings.playbackSpeed = speed
            } else {
                OPMLReader.logger.warning("OPML: ignored a playback speed that is not a positive number")
            }
        }
        if let introStr = attributes["yourpods:skipIntro"], let intro = Int(introStr) {
            settings.skipIntroSeconds = intro
        }
        if let outroStr = attributes["yourpods:skipOutro"], let outro = Int(outroStr) {
            settings.skipOutroSeconds = outro
        }
        if let aqmStr = attributes["yourpods:autoQueueMode"], let aqm = AutoQueueMode(rawValue: aqmStr) {
            settings.autoQueueMode = aqm
        }
        if let autoDownStr = attributes["yourpods:autoDownload"] {
            settings.autoDownloadNewEpisodes = autoDownStr == "true"
        }
        if let cleanupStr = attributes["yourpods:downloadCleanup"], let cleanup = DownloadCleanupPolicy(rawValue: cleanupStr) {
            settings.downloadCleanupPolicy = cleanup
        }
        return settings
    }

    /// Walks the pruned tree once, in document order.
    private struct Builder {
        var folderOrder: [String] = []
        var grouped: [String: [String]] = [:]
        var ungrouped: [String] = []
        var settings: [String: PodcastSettings] = [:]
        var titles: [String: String] = [:]
        var credentials: [String: FeedCredentials] = [:]
        var seen: Set<String> = []

        mutating func visit(_ node: Node, folder: String?) {
            if OPMLReader.isSkipped(node) { return }
            if let raw = OPMLReader.feedAttribute(of: node) {
                guard let normalized = FeedAddress.normalize(raw) else {
                    // An unusable feed, never a folder. What it encloses belongs to the folder around it.
                    OPMLReader.logger.warning("OPML: skipped an outline with an empty feed address")
                    for child in node.children { visit(child, folder: folder) }
                    return
                }
                addShow(normalized, from: node, folder: folder)
                return    // a show's own children (Overcast's episodes) are never shows
            }
            guard !node.children.isEmpty else { return }    // a label like "Separator" is not a folder
            var inner = folder
            if let name = OPMLReader.folderName(node) {
                inner = name
                if !folderOrder.contains(name) { folderOrder.append(name) }
            }
            for child in node.children { visit(child, folder: inner) }
        }

        private mutating func addShow(_ normalized: FeedAddress.Normalized, from node: Node, folder: String?) {
            let url = normalized.address
            guard seen.insert(url).inserted else {
                OPMLReader.logger.info("OPML: a feed listed twice keeps its first folder")
                return
            }
            if let folder {
                grouped[folder, default: []].append(url)
            } else {
                ungrouped.append(url)
            }
            if let name = OPMLReader.folderName(node) { titles[url] = name }
            if let found = normalized.credentials { credentials[url] = found }
            let parsed = OPMLReader.settings(from: node.attributes)
            if parsed.hasOverrides { settings[url] = parsed }
        }

        func result(recovered: Bool) -> OPMLImportResult {
            let folders = folderOrder.filter { grouped[$0] != nil }
            return OPMLImportResult(
                groups: folders.enumerated().map { PodcastGroup(name: $0.element, sortOrder: $0.offset) },
                groupedUrls: grouped,
                ungroupedUrls: ungrouped,
                podcastSettings: settings,
                titles: titles,
                credentials: credentials,
                recoveredCount: recovered ? seen.count : nil
            )
        }
    }
}

// MARK: - Pass 1 and 2: strict

/// Builds the outline tree with `XMLParser`. Nil when the document isn't well formed.
private final class StrictOutlineParser: NSObject, XMLParserDelegate {
    /// Index 0 holds the top-level outlines.
    private var stack: [OPMLReader.Node] = [OPMLReader.Node(attributes: [:])]

    static func parse(_ data: Data) -> [OPMLReader.Node]? {
        let delegate = StrictOutlineParser()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false    // never fetch a DTD or an entity
        parser.delegate = delegate
        guard parser.parse() else { return nil }
        return delegate.stack.first?.children ?? []
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        guard elementName.lowercased() == "outline" else { return }
        stack.append(OPMLReader.Node(attributes: attributes))
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName: String?) {
        guard elementName.lowercased() == "outline", stack.count > 1 else { return }
        let node = stack.removeLast()
        stack[stack.count - 1].children.append(node)
    }
}

// MARK: - Pass 3: forgiving

/// Reads `<outline …>`, `<outline …/>` and `</outline>` tags with a regular expression, so one bad
/// character elsewhere in the file doesn't lose every show.
enum ForgivingOutlineScanner {
    /// Folders nest no deeper than this, the same limit libxml2 applies to the strict pass.
    static let maxDepth = 256

    static func scan(_ text: String) -> [OPMLReader.Node] {
        let bytes = Array(text.utf8)
        var stack: [OPMLReader.Node] = [OPMLReader.Node(attributes: [:])]
        // Opens past the depth cap are kept as childless nodes; their closing tags are swallowed here.
        var cappedOpens = 0
        var position = 0
        while let tag = nextOutlineTag(in: bytes, from: position) {
            position = tag.end
            if tag.isClosing {
                if cappedOpens > 0 { cappedOpens -= 1 } else { close(&stack) }
                continue
            }
            let node = OPMLReader.Node(attributes: attributes(in: String(decoding: bytes[tag.attributes], as: UTF8.self)))
            if tag.isSelfClosing {
                stack[stack.count - 1].children.append(node)
            } else if stack.count > maxDepth {
                stack[stack.count - 1].children.append(node)
                cappedOpens += 1
            } else {
                stack.append(node)
            }
        }
        while stack.count > 1 { close(&stack) }    // a truncated file: close what's still open
        return stack[0].children
    }

    private struct Tag {
        let isClosing: Bool
        let isSelfClosing: Bool
        let attributes: Range<Int>
        /// The index just past the `>`.
        let end: Int
    }

    /// The next `<outline …>`, `<outline …/>` or `</outline>` at or after `start`. One pass over the bytes:
    /// a `<outline` with no `>` after it ends the scan, because no later start can find one either.
    private static func nextOutlineTag(in bytes: [UInt8], from start: Int) -> Tag? {
        let name = Array("outline".utf8)
        var i = start
        while i < bytes.count {
            guard bytes[i] == UInt8(ascii: "<") else { i += 1; continue }
            var j = i + 1
            skipSpaces(bytes, &j)
            let isClosing = j < bytes.count && bytes[j] == UInt8(ascii: "/")
            if isClosing { j += 1; skipSpaces(bytes, &j) }
            guard j + name.count <= bytes.count,
                  zip(name, bytes[j..<(j + name.count)]).allSatisfy({ $0 == $1 | 0x20 }) else { i += 1; continue }
            j += name.count
            if j < bytes.count, isWordByte(bytes[j]) { i += 1; continue }    // "<outlines", not an outline
            guard let close = tagEnd(in: bytes, from: j) else { return nil }
            var attributesEnd = close
            while attributesEnd > j, isSpace(bytes[attributesEnd - 1]) { attributesEnd -= 1 }
            let isSelfClosing = attributesEnd > j && bytes[attributesEnd - 1] == UInt8(ascii: "/")
            if isSelfClosing { attributesEnd -= 1 }
            return Tag(isClosing: isClosing, isSelfClosing: isSelfClosing, attributes: j..<attributesEnd, end: close + 1)
        }
        return nil
    }

    /// The tag's `>`: the first one outside a quoted attribute value (`>` is legal inside one). When a quote never closes
    /// (a truncated file, or a stray quote: a `<` inside a value means one ran into the next tag, since a value can't hold
    /// a raw `<`), the first `>` from `start`, as before.
    private static func tagEnd(in bytes: [UInt8], from start: Int) -> Int? {
        var quote: UInt8?
        for index in start..<bytes.count {
            let byte = bytes[index]
            if let open = quote {
                if byte == open { quote = nil } else if byte == UInt8(ascii: "<") { break }
            } else if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                quote = byte
            } else if byte == UInt8(ascii: ">") {
                return index
            }
        }
        return bytes[start...].firstIndex(of: UInt8(ascii: ">"))
    }

    private static func skipSpaces(_ bytes: [UInt8], _ index: inout Int) {
        while index < bytes.count, isSpace(bytes[index]) { index += 1 }
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private static func isWordByte(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A) || byte == 0x5F
    }

    private static func close(_ stack: inout [OPMLReader.Node]) {
        guard stack.count > 1 else { return }
        let node = stack.removeLast()
        stack[stack.count - 1].children.append(node)
    }

    static func attributes(in text: String) -> [String: String] {
        let pair = /([A-Za-z_][-A-Za-z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)')/
        var result: [String: String] = [:]
        for match in text.matches(of: pair) {
            let name = String(match.output.1)
            guard result[name] == nil else { continue }
            result[name] = decodeEntities(String(match.output.2 ?? match.output.3 ?? ""))
        }
        return result
    }

    /// Decodes what `XMLParser` would have: the five named entities and numeric character references.
    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        let entity = /&(#[0-9]+|#[xX][0-9A-Fa-f]+|amp|lt|gt|quot|apos);/
        return text.replacing(entity) { match -> String in
            switch match.output.1 {
            case "amp": return "&"
            case "lt": return "<"
            case "gt": return ">"
            case "quot": return "\""
            case "apos": return "'"
            default:
                let name = match.output.1
                let isHex = name.hasPrefix("#x") || name.hasPrefix("#X")
                guard let value = UInt32(name.dropFirst(isHex ? 2 : 1), radix: isHex ? 16 : 10),
                      let scalar = Unicode.Scalar(value) else { return String(match.output.0) }
                return String(Character(scalar))
            }
        }
    }
}
