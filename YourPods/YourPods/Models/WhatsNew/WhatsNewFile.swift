import Foundation

/// A What's New file from yourpods.app or the bundled snapshot.
///
/// The whole file is unusable (`decode` answers nil, and the caller keeps its last good copy or the snapshot) when it is not JSON,
/// its top level is not an object, `schema` is not the number 1, or `releases` is not an array. Inside, each release and each
/// highlight decodes on its own: one missing a required field, or holding one of the wrong type, is dropped and the rest are kept.
/// Unknown fields are ignored. Strings are literal text, never markup.
struct WhatsNewFile: Equatable, Sendable {
    /// The file's `locale` code (`en`, `de-DE`, …), when it has a readable one.
    let locale: String?
    /// The releases, newest first as the site writes them.
    let releases: [WhatsNewRelease]

    /// The file in `data`, or nil when it is unusable as a whole.
    static func decode(_ data: Data) -> WhatsNewFile? {
        guard let wire = try? JSONDecoder().decode(Wire.self, from: data), wire.schema == 1 else { return nil }
        return WhatsNewFile(locale: wire.locale, releases: wire.releases.compactMap(\.value))
    }

    private struct Wire: Decodable {
        let schema: Int
        let locale: String?
        let releases: [LenientElement<WhatsNewRelease>]

        enum CodingKeys: String, CodingKey { case schema, locale, releases }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            schema = try c.decode(Int.self, forKey: .schema)
            locale = try? c.decodeIfPresent(String.self, forKey: .locale)
            releases = try c.decode([LenientElement<WhatsNewRelease>].self, forKey: .releases)
        }
    }
}

/// One release. `version` and a `highlights` array are required; a `url` that is missing or not a string is nil (the release
/// shows without its notes link); `date` and `dateText` are kept only together (one without
/// the other keeps neither); a `footnote` that is not a string is ignored.
struct WhatsNewRelease: Equatable, Sendable, Decodable {
    let version: String
    let date: String?
    let dateText: String?
    /// The release's page on the site: offered as a link only through `AnnouncementLinks.offered`.
    let url: String?
    /// Shown under the highlights only when a shown highlight has `footnote` set (`WhatsNewHighlights.card`).
    let footnote: String?
    let highlights: [WhatsNewHighlight]

    private enum CodingKeys: String, CodingKey { case version, date, dateText, url, footnote, highlights }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(String.self, forKey: .version)
        url = (try? c.decodeIfPresent(String.self, forKey: .url)) ?? nil
        let date = (try? c.decodeIfPresent(String.self, forKey: .date)) ?? nil
        let dateText = (try? c.decodeIfPresent(String.self, forKey: .dateText)) ?? nil
        if let date, let dateText {
            self.date = date
            self.dateText = dateText
        } else {
            self.date = nil
            self.dateText = nil
        }
        footnote = (try? c.decodeIfPresent(String.self, forKey: .footnote)) ?? nil
        highlights = try c.decode([LenientElement<WhatsNewHighlight>].self, forKey: .highlights).compactMap(\.value)
    }
}

/// One highlight. `id`, `icon`, `title`, `description` and a `platforms` array of strings are required: a non-string element drops
/// the highlight, while a platform name this build does not know is kept as a string (it is just not this device's). `footnote` counts only when it is
/// `true`. Of `links`, only `app` is read: `web` is a path inside the web player and never used here.
struct WhatsNewHighlight: Equatable, Sendable, Decodable {
    let id: String
    let icon: String
    let title: String
    let description: String
    let platforms: [String]
    let footnote: Bool
    /// `links.app` as written: offered as a link only through `AnnouncementLinks.offered`.
    let appLink: String?

    private enum CodingKeys: String, CodingKey { case id, icon, title, description, platforms, footnote, links }
    private enum LinkKeys: String, CodingKey { case app }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        icon = try c.decode(String.self, forKey: .icon)
        title = try c.decode(String.self, forKey: .title)
        description = try c.decode(String.self, forKey: .description)
        platforms = try c.decode([String].self, forKey: .platforms)
        footnote = ((try? c.decodeIfPresent(Bool.self, forKey: .footnote)) ?? nil) == true
        let links = try? c.nestedContainer(keyedBy: LinkKeys.self, forKey: .links)
        appLink = (try? links?.decodeIfPresent(String.self, forKey: .app)) ?? nil
    }
}
