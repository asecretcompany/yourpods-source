import Foundation

/// A News file from yourpods.app: JSON Feed 1.1, with the app's data in each item's `_yourpods` extension. News is never
/// bundled.
///
/// The whole file is unusable (`decode` answers nil) when it is not JSON, its top level is not an object, `version` is not exactly
/// `https://jsonfeed.org/version/1.1`, or `items` is not an array. Each item decodes on its own: one whose `id` is missing or not in
/// the contract's form (`NewsItem.isWellFormedID`), or whose `title` or `content_text` is missing, not a string or empty, is dropped
/// and the rest are kept. A `url` that is missing or not a string keeps the item, shown with no link.
/// `content_html` is never read. Unknown fields are ignored everywhere except inside `target` (`NewsTargeting`).
struct NewsFeed: Equatable, Sendable {
    /// The JSON Feed version this build reads; any other is a different file.
    static let jsonFeedVersion = "https://jsonfeed.org/version/1.1"

    /// The items, newest first as the site writes them.
    let items: [NewsItem]

    /// The file in `data`, or nil when it is unusable as a whole.
    static func decode(_ data: Data) -> NewsFeed? {
        guard let wire = try? JSONDecoder().decode(Wire.self, from: data), wire.version == jsonFeedVersion else { return nil }
        return NewsFeed(items: wire.items.compactMap(\.value))
    }

    private struct Wire: Decodable {
        let version: String
        let items: [LenientElement<NewsItem>]
    }
}

/// One news item. Text only: `title` and `text` (`content_text`) are literal strings.
struct NewsItem: Equatable, Sendable, Decodable {
    /// Stable forever; dismissal is stored by it, so an edited item (`date_modified`) stays dismissed.
    let id: String
    /// The item's page on the site: offered as a link only through `AnnouncementLinks.offeredWebPage`. Nil when missing or not a
    /// string; the item then shows with no link.
    let url: String?
    let title: String
    /// `content_text`.
    let text: String
    /// Nil when absent or unreadable: it is only ever shown, never used to hide or order items, so it is read leniently
    /// (`AnnouncementTimestamp.parseLenient`) and never drops the item.
    let datePublished: Date?
    /// Nil when absent or unreadable, read like `datePublished`.
    let dateModified: Date?
    /// What `_yourpods` says about who may see the item, and until when.
    let targeting: NewsTargeting

    private enum CodingKeys: String, CodingKey {
        case id, url, title
        case text = "content_text"
        case datePublished = "date_published"
        case dateModified = "date_modified"
        case yourpods = "_yourpods"
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        guard Self.isWellFormedID(id) else {
            throw DecodingError.dataCorruptedError(forKey: .id, in: c, debugDescription: "id is not YYYY-MM-DD-slug")
        }
        url = (try? c.decodeIfPresent(String.self, forKey: .url)) ?? nil
        title = try c.decode(String.self, forKey: .title)
        text = try c.decode(String.self, forKey: .text)
        // Empty means zero length: a title of one space is kept, as the site and the web player read it.
        guard !title.isEmpty, !text.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .title, in: c, debugDescription: "title or content_text is empty")
        }
        datePublished = ((try? c.decodeIfPresent(String.self, forKey: .datePublished)) ?? nil).flatMap(AnnouncementTimestamp.parseLenient)
        dateModified = ((try? c.decodeIfPresent(String.self, forKey: .dateModified)) ?? nil).flatMap(AnnouncementTimestamp.parseLenient)
        targeting = c.contains(.yourpods) ? NewsTargeting(extensionIn: c, forKey: .yourpods) : .everyone
    }
}

extension NewsItem {
    /// Whether `id` is exactly `^[0-9]{4}-[0-9]{2}-[0-9]{2}-[a-z0-9]+(-[a-z0-9]+)*$` in ASCII: a date, then a slug of lowercase
    /// letters and digits in runs joined by single hyphens. Checked by hand, so no regex `$` can match before a trailing newline.
    static func isWellFormedID(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }
        func isSlugByte(_ byte: UInt8) -> Bool { isDigit(byte) || (byte >= 0x61 && byte <= 0x7A) }
        guard bytes.count > 11 else { return false }
        for (index, byte) in bytes.prefix(11).enumerated() {
            let wanted = index == 4 || index == 7 || index == 10
            guard wanted ? byte == 0x2D : isDigit(byte) else { return false }
        }
        let runs = bytes.dropFirst(11).split(separator: 0x2D, omittingEmptySubsequences: false)
        return runs.allSatisfy { !$0.isEmpty && $0.allSatisfy(isSlugByte) }
    }
}

/// Who may see a news item, from its `_yourpods` extension.
///
/// Malformed is never read as absent here: an absent restriction admits more people than any present one, so a value this build
/// can't read hides the item (`unreadable`) rather than lifting the restriction. Unreadable means: `_yourpods` that is not an object
/// (`null` included); an `expires` that is not exactly `YYYY-MM-DDTHH:MM:SSZ` naming a real instant (`AnnouncementTimestamp.parseStrict`;
/// `null` included); a `target` that is not an object
/// (`null` included), or that holds any key but `platforms`, `minVersion` and `maxVersion`; `platforms` that is not an array of
/// strings (`null` included, and an array with one non-string element: unknown platform names are fine, they are just not this
/// device's); a bound that is neither a string nor `null`. A bound that is a string not in the strict form, or a non-null bound
/// with no `platforms` key, also hides the item, at display time (`NewsVisibility`). Unknown keys in `_yourpods` outside `target` are ignored.
enum NewsTargeting: Equatable, Sendable {
    /// Absent or `null` fields are unbounded: no expiry, every platform, no version bound.
    case readable(expires: Date?, platforms: [String]?, minVersion: String?, maxVersion: String?)
    /// Something this build can't read; the item is hidden. The reason is for logs and tests.
    case unreadable(String)

    /// No `_yourpods` at all: everyone, on every platform and version, never expiring.
    static let everyone = NewsTargeting.readable(expires: nil, platforms: nil, minVersion: nil, maxVersion: nil)

    /// The keys a `target` may hold. Any other hides the item, so a later targeting rule never leaks it to builds it excludes.
    static let knownTargetKeys: Set<String> = ["platforms", "minVersion", "maxVersion"]

    init<Key: CodingKey>(extensionIn parent: KeyedDecodingContainer<Key>, forKey key: Key) {
        guard let ext = try? parent.nestedContainer(keyedBy: AnnouncementAnyKey.self, forKey: key) else {
            self = .unreadable("_yourpods is not an object")
            return
        }
        var expires: Date?
        let expiresKey = AnnouncementAnyKey("expires")
        if ext.contains(expiresKey) {
            guard let text = try? ext.decode(String.self, forKey: expiresKey), let date = AnnouncementTimestamp.parseStrict(text) else {
                self = .unreadable("expires is not a UTC whole-second timestamp")
                return
            }
            expires = date
        }
        let targetKey = AnnouncementAnyKey("target")
        guard ext.contains(targetKey) else {
            self = .readable(expires: expires, platforms: nil, minVersion: nil, maxVersion: nil)
            return
        }
        guard let target = try? ext.nestedContainer(keyedBy: AnnouncementAnyKey.self, forKey: targetKey) else {
            self = .unreadable("target is not an object")
            return
        }
        if let unknown = target.allKeys.first(where: { !Self.knownTargetKeys.contains($0.stringValue) }) {
            self = .unreadable("target holds unknown key \(unknown.stringValue)")
            return
        }
        var platforms: [String]?
        let platformsKey = AnnouncementAnyKey("platforms")
        if target.contains(platformsKey) {
            guard let list = try? target.decode([String].self, forKey: platformsKey) else {
                self = .unreadable("target.platforms is not an array of strings")
                return
            }
            platforms = list
        }
        guard let minVersion = Self.bound("minVersion", in: target), let maxVersion = Self.bound("maxVersion", in: target) else {
            self = .unreadable("a target version bound is neither a string nor null")
            return
        }
        self = .readable(expires: expires, platforms: platforms, minVersion: minVersion.value, maxVersion: maxVersion.value)
    }

    /// A version bound: `.some(nil)` when absent or `null` (unbounded), `.some(text)` for a string, nil when of another type.
    private static func bound(_ name: String, in target: KeyedDecodingContainer<AnnouncementAnyKey>) -> Bound? {
        let key = AnnouncementAnyKey(name)
        guard target.contains(key) else { return Bound(value: nil) }
        if (try? target.decodeNil(forKey: key)) == true { return Bound(value: nil) }
        guard let text = try? target.decode(String.self, forKey: key) else { return nil }
        return Bound(value: text)
    }

    private struct Bound { let value: String? }
}
