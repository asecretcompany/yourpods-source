import Foundation

/// What the What's New card shows for this build: one release's highlights for this platform, ready to draw. Every string is literal
/// text; a link is nil when it may not open (`AnnouncementLinks.offered`), and the text then shows without one.
struct WhatsNewCardContent: Equatable, Sendable {
    struct Highlight: Equatable, Sendable {
        let id: String
        let icon: String
        let title: String
        let description: String
        /// `links.app`, when it may open.
        let link: URL?
    }

    let version: String
    let dateText: String?
    /// The release's page ("Full release notes"), when it may open.
    let notesLink: URL?
    let highlights: [Highlight]
    /// The release footnote, only when a shown highlight is marked for it.
    let footnote: String?
}

/// One news item the card shows, ready to draw.
struct NewsCardItem: Equatable, Sendable {
    let id: String
    let title: String
    let text: String
    /// Nil when the file's date can't be read.
    let datePublished: Date?
    /// The item's page, when it may open.
    let link: URL?
}

/// Which highlights show. Pure and unlogged; the caller passes this build's marketing version
/// (`SettingsManager.bundleMarketingVersion`), `AnnouncementPlatform.current`, and whether the account has Ultra.
enum WhatsNewHighlights {
    /// The highlights of the release whose `version` equals `appVersion` (numerically: `26.11` is `26.11.0`) that list `platform`, or
    /// nil when there is no such release or none of its highlights lists `platform`. The release footnote comes along only when at
    /// least one shown highlight has `footnote: true`. Whether the card shows at all is `WhatsNewVisibility.showsHighlights`.
    static func card(from file: WhatsNewFile, appVersion: String, platform: AnnouncementPlatform,
                     accountHasUltra: Bool) -> WhatsNewCardContent? {
        guard let release = file.releases.first(where: { WhatsNewVisibility.compare($0.version, appVersion) == .orderedSame }) else {
            return nil
        }
        let shown = release.highlights.filter { $0.platforms.contains(platform.rawValue) }
        guard !shown.isEmpty else { return nil }
        return WhatsNewCardContent(
            version: release.version,
            dateText: release.dateText,
            notesLink: AnnouncementLinks.offeredWebPage(release.url),
            highlights: shown.map {
                .init(id: $0.id, icon: $0.icon, title: $0.title, description: $0.description,
                      link: AnnouncementLinks.offeredAppLink($0.appLink, accountHasUltra: accountHasUltra))
            },
            footnote: shown.contains(where: \.footnote) ? release.footnote : nil)
    }
}

/// Which news items show. Pure and unlogged.
enum NewsVisibility {
    /// The items of `feed` that show, in the file's order: an item shows when it has not expired at `now` (the reader enforces
    /// `expires`; at the instant itself it has), its targeting is readable and admits `platform` (absent platforms admit all) and
    /// `appVersion` (within `minVersion`…`maxVersion` inclusive, compared numerically; absent or `null` is unbounded; a bound not in the
    /// strict form of `isStrictBound`, a non-null bound with no `platforms` key (the contract says a version-bounded item lists its
    /// platforms, so it fails closed), or with a bound an app version that can't be read, hides it), and its `id` is not in
    /// `dismissed`.
    static func visibleItems(in feed: NewsFeed, platform: AnnouncementPlatform, appVersion: String, now: Date,
                             dismissed: Set<String>, accountHasUltra: Bool) -> [NewsCardItem] {
        feed.items.filter { shows($0, platform: platform, appVersion: appVersion, now: now, dismissed: dismissed) }.map {
            NewsCardItem(id: $0.id, title: $0.title, text: $0.text, datePublished: $0.datePublished,
                         link: AnnouncementLinks.offeredWebPage($0.url))
        }
    }

    static func shows(_ item: NewsItem, platform: AnnouncementPlatform, appVersion: String, now: Date, dismissed: Set<String>) -> Bool {
        guard !dismissed.contains(item.id) else { return false }
        guard case .readable(let expires, let platforms, let minVersion, let maxVersion) = item.targeting else { return false }
        if let expires, now >= expires { return false }
        if let platforms, !platforms.contains(platform.rawValue) { return false }
        if platforms == nil, minVersion != nil || maxVersion != nil { return false }
        if let minVersion {
            guard isStrictBound(minVersion), let order = WhatsNewVisibility.compare(appVersion, minVersion),
                  order != .orderedAscending else { return false }
        }
        if let maxVersion {
            guard isStrictBound(maxVersion), let order = WhatsNewVisibility.compare(appVersion, maxVersion),
                  order != .orderedDescending else { return false }
        }
        return true
    }

    /// Whether a targeting bound is in the site contract's form, exactly `^[0-9]+(\.[0-9]+){1,2}$`: two or three dot-separated runs
    /// of ASCII digits (leading zeros allowed: `26.09` is `26.9`), nothing else, not even whitespace. A bound in any other form
    /// (`26`, `26.9.0.1`, `v26.9.0`) hides the item rather than being read loosely.
    static func isStrictBound(_ version: String) -> Bool {
        let parts = version.utf8.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count) else { return false }
        return parts.allSatisfy { part in !part.isEmpty && part.allSatisfy { $0 >= 0x30 && $0 <= 0x39 } }
    }
}

/// Which links in What's New and News are offered as tappable. Pure and unlogged, like the policy.
enum AnnouncementLinks {
    /// `raw` as a URL when `AnnouncementLinkPolicy` accepts it, and, for `yourpods://screen?name=ultra`, only when the account has
    /// Ultra (the policy does not know the account, and the router ignores that link without Ultra, so offering it would be a dead
    /// tap). Nil otherwise: the item's text then shows without a link.
    static func offered(_ raw: String?, accountHasUltra: Bool) -> URL? {
        guard let raw, let url = URL(string: raw), AnnouncementLinkPolicy.allows(url) else { return nil }
        if DeepLinkScreen(screenLink: url) == .ultra, !accountHasUltra { return nil }
        return url
    }

    /// A release's or a news item's `url`, its page on the site: offered only as an `https` page on yourpods.app that
    /// `AnnouncementLinkPolicy` accepts, never as a `yourpods://` link (`links.app` is the only place an in-app link may come from).
    static func offeredWebPage(_ raw: String?) -> URL? {
        guard let url = offered(raw, accountHasUltra: false), url.scheme?.lowercased() == "https" else { return nil }
        return url
    }

    /// A highlight's `links.app`: `offered`, and only a `yourpods://` link, which is what the contract says `links.app` holds. A web
    /// page there, even one on yourpods.app, is not offered (the release `url` is the way to the site).
    static func offeredAppLink(_ raw: String?, accountHasUltra: Bool) -> URL? {
        guard let url = offered(raw, accountHasUltra: accountHasUltra), url.scheme == "yourpods" else { return nil }
        return url
    }
}
