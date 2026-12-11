import Foundation
import os

/// The newest playable episodes at the head of a podcast feed, read on the Apple Watch when the
/// iPhone does not answer.
///
/// Compiled into the iOS, Mac and Watch targets so `YourPodsTests` can test it. For the fields the
/// Watch uses, its rules mirror the iPhone's `RSSXMLParser` in `RSSService.swift`, so an episode found
/// here has the id the phone gives it. `WatchFeedHeadParityTests` fails if the two drift.
enum WatchFeedHead {

    private static let logger = Logger(subsystem: "com.yourpods", category: "WatchFeedHead")

    struct Item: Equatable, Sendable {
        let guid: String
        let title: String
        let audioUrl: String
        let pubDate: Date?
        let durationSeconds: Int?
        let imageUrl: String?
    }

    struct Head: Equatable, Sendable {
        /// Up to the requested number of playable episodes, newest first.
        let items: [Item]
        /// The body had an RSS `<channel>`. False for an HTML page or any other non-feed body.
        let isFeed: Bool
        /// The parser reached the end of the body without an error, or stopped itself at the limit.
        /// False for a body cut off mid-read or one with an XML error. An oldest-first feed is never
        /// stopped at the limit, since its newest items are at the end, so a cut-off one is not complete.
        let complete: Bool
    }

    /// How many `</item>` byte sequences `data` holds: a cheap hint for when a parse is worth trying,
    /// never the answer. CDATA can contain the same bytes, and items without audio are counted too.
    static func closedItemCount(in data: Data) -> Int {
        let marker = Data("</item>".utf8)
        var count = 0
        var searchRange = data.startIndex..<data.endIndex
        while let found = data.range(of: marker, options: [], in: searchRange) {
            count += 1
            searchRange = found.upperBound..<data.endIndex
        }
        return count
    }

    /// Up to `limit` playable episodes from the start of `head`, which may be cut off anywhere.
    /// Items completed before the cut are kept; the parser error a cut-off body ends in is expected and shows as `complete == false`.
    static func parse(_ head: Data, limit: Int) -> Head {
        let delegate = HeadParser(limit: limit)
        let parser = XMLParser(data: head)
        parser.delegate = delegate
        // The iPhone parser's settings: the rules compare local names plus namespace URI or prefix.
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        let finished = parser.parse()
        // `parse()` is false after the parser's own stop at the limit too; that read is complete.
        return Head(items: newestFirst(delegate.items), isFeed: delegate.sawChannel,
                    complete: finished || delegate.stoppedAtLimit)
    }

    /// Newest first, undated last, document order on ties: the iPhone's `episodesByFeedOrder`
    /// without season and episode numbers, which the Watch does not read.
    fileprivate static func newestFirst(_ items: [Item]) -> [Item] {
        items.enumerated().sorted { a, b in
            let ad = a.element.pubDate ?? .distantPast, bd = b.element.pubDate ?? .distantPast
            if ad != bd { return ad > bd }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// Every item dated, each newer than the one before: a feed listing its oldest episode first.
    fileprivate static func ascends(_ items: [Item]) -> Bool {
        let dates = items.compactMap(\.pubDate)
        guard dates.count == items.count, dates.count > 1 else { return false }
        return zip(dates, dates.dropFirst()).allSatisfy { $0 < $1 }
    }

    // MARK: - The iPhone's rules, copied

    /// `TitleCandidates` in `RSSService.swift`: a clean `<itunes:title>` wins; `<title>` takes over
    /// when the iTunes one is empty or still carries an escaped entity (libsyn's "&amp;amp;").
    private struct TitleRule {
        var core: String?
        var itunes: String?

        var resolved: String {
            if let itunes, !itunes.isEmpty,
               itunes.range(of: #"&(#[0-9]+|#[xX][0-9a-fA-F]+|[A-Za-z][A-Za-z0-9]*);"#,
                            options: .regularExpression) == nil {
                return itunes
            }
            if let core, !core.isEmpty { return core }
            return itunes ?? ""
        }
    }

    /// `parseDuration` in `RSSService.swift`: "HH:MM:SS", "MM:SS", or plain seconds.
    fileprivate static func parseDuration(_ text: String) -> Int? {
        if let seconds = Int(text) { return seconds }
        let parts = text.split(separator: ":").compactMap { Int($0) }
        switch parts.count {
        case 2, 3: return clockSeconds(parts)
        default: return nil
        }
    }

    /// `clockSeconds` in `RSSService.swift`: nil when the total does not fit in an `Int`.
    private static func clockSeconds(_ parts: [Int]) -> Int? {
        var total = 0
        for part in parts {
            let (scaled, scaleOverflow) = total.multipliedReportingOverflow(by: 60)
            let (sum, sumOverflow) = scaled.addingReportingOverflow(part)
            guard !scaleOverflow, !sumOverflow else {
                logger.debug("Clock time \(parts) overflows an Int — dropped")
                return nil
            }
            total = sum
        }
        return total
    }

    /// The item-level half of `RSSXMLParser`, for the fields the Watch shows. Used on one thread,
    /// inside one `parse` call.
    private final class HeadParser: NSObject, XMLParserDelegate {
        private let itunesNS = "http://www.itunes.com/dtds/podcast-1.0.dtd"
        private let limit: Int
        private(set) var items: [Item] = []
        private(set) var sawChannel = false
        /// The parser ended the read itself once it had `limit` items.
        private(set) var stoppedAtLimit = false
        /// The first `limit` items ascend, so the feed lists its oldest first and the newest are at
        /// the end: the parser reads on, keeping the newest `limit`.
        private var readsToTheEnd = false

        private var skipDepth = 0
        private var inItem = false
        private var text = ""
        private var guid = ""
        private var titles = TitleRule()
        private var audioUrl: String?
        private var pubDateText: String?
        private var durationSeconds: Int?
        private var imageUrl: String?

        init(limit: Int) {
            self.limit = limit
        }

        /// No namespace URI and no prefix: core RSS 2.0, as the iPhone's `isCoreRSS` decides it.
        private func isCore(_ namespaceURI: String?, _ qualifiedName: String?, _ name: String) -> Bool {
            (namespaceURI ?? "").isEmpty && (qualifiedName == nil || qualifiedName == name)
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            text = ""
            if skipDepth > 0 {
                skipDepth += 1
                return
            }
            // A namespaced item (Acast's <podaccess:item>) is skipped whole, as on the iPhone.
            if !(namespaceURI ?? "").isEmpty && elementName == "item" {
                skipDepth = 1
                return
            }
            switch elementName {
            case "channel":
                sawChannel = true
            case "item" where isCore(namespaceURI, qualifiedName, "item"):
                inItem = true
                guid = ""
                titles = TitleRule()
                audioUrl = nil
                pubDateText = nil
                durationSeconds = nil
                imageUrl = nil
            case "enclosure" where inItem:
                // Last audio enclosure wins; a missing or non-audio type is not playable.
                if let url = attributes["url"], let type = attributes["type"], type.hasPrefix("audio") {
                    audioUrl = url
                }
            case "image" where inItem && (namespaceURI == itunesNS || qualifiedName == "itunes:image"):
                if let href = attributes["href"] { imageUrl = href }
            default:
                break
            }
        }

        // No `foundCDATA`: like the iPhone parser, CDATA text arrives here.
        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard skipDepth == 0 else { return }
            text += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                    qualifiedName: String?) {
            if skipDepth > 0 {
                skipDepth -= 1
                return
            }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            text = ""
            guard inItem else { return }
            switch elementName {
            case "title" where isCore(namespaceURI, qualifiedName, "title"):
                titles.core = value
            case "title" where namespaceURI == itunesNS || qualifiedName == "itunes:title":
                titles.itunes = value
            case "guid":
                // Any namespace, last one wins: the iPhone matches the local name only.
                guid = value
            case "pubDate":
                // Parsed at the item's end, and only for a playable item: a head of many unplayable
                // items is re-parsed up to 32 times, and `FeedDateParser` is not cheap. The last one
                // wins, as on the iPhone.
                pubDateText = value
            case "duration" where namespaceURI == itunesNS || qualifiedName == "itunes:duration":
                durationSeconds = WatchFeedHead.parseDuration(value)
            case "item" where isCore(namespaceURI, qualifiedName, "item"):
                inItem = false
                guard let audioUrl else {
                    WatchFeedHead.logger.debug("Skipped an item with no audio enclosure")
                    return
                }
                items.append(Item(guid: guid.isEmpty ? audioUrl : guid, title: titles.resolved,
                                  audioUrl: audioUrl, pubDate: pubDateText.flatMap { FeedDateParser.parse($0) },
                                  durationSeconds: durationSeconds, imageUrl: imageUrl))
                if readsToTheEnd {
                    items = Array(WatchFeedHead.newestFirst(items).prefix(limit))
                } else if items.count >= limit {
                    if WatchFeedHead.ascends(items) {
                        readsToTheEnd = true
                    } else {
                        stoppedAtLimit = true
                        parser.abortParsing()
                    }
                }
            default:
                break
            }
        }
    }
}
