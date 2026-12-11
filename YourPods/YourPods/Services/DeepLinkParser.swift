import Foundation
import os

/// A parsed `yourpods://` deep link. `feed` is required for the two share kinds, `episode` and `podcast`; `screen` takes none.
///
/// `endSec` is the honored `tEnd` of a clip share, or nil for an open-ended link — see
/// `DeepLinkParser.honoredClipEnd`. Defaulted so every link built before clips existed
/// still spells the same value.
enum SharedLink: Equatable, Sendable {
    case episode(feed: String, guid: String?, audioUrl: String?, startSec: Int?, endSec: Int? = nil)
    case podcast(feed: String)
    /// `yourpods://screen?name=<id>`: open one of the app's own screens, from a What's New or News link.
    case screen(DeepLinkScreen)
}

/// The allow-list of screens a `yourpods://screen?name=<id>` link may open; the raw value is the `name`. A name not listed here parses
/// to nothing, so the link does nothing. `AnnouncementLinkPolicy` reads the same list, so a link the card offers is always one the app
/// can open. Home layout and auto-hide settings are not listed: Settings has no programmatic route to a category or a section today.
enum DeepLinkScreen: String, CaseIterable, Sendable {
    /// The Downloads screen (`NavigationState.switchToDownloads()`).
    case downloads
    /// The YourPods Ultra page, for an account with Ultra (`DeepLinkRouter.isUltraEnabled`).
    case ultra

    /// The screen a `yourpods://screen?name=<id>` link names, or nil when `url` is not such a link or its name is not on the
    /// allow-list. Pure and unlogged, so a view may ask on every render (`AnnouncementLinkPolicy`); `DeepLinkParser.parse` uses it
    /// too and logs, once per incoming URL, a link it ignores.
    init?(screenLink url: URL) {
        guard url.scheme == "yourpods",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false), comps.host == "screen",
              let name = comps.queryItems?.first(where: { $0.name == "name" })?.value, !name.isEmpty else { return nil }
        self.init(rawValue: name)
    }
}

/// Parser for `yourpods://` deep links. The `action` host is reserved for Live Activities.
enum DeepLinkParser {
    private static let logger = Logger(subsystem: "com.yourpods", category: "share")

    static func parse(_ url: URL) -> SharedLink? {
        guard url.scheme == "yourpods" else { return nil }
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let items = comps.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        if comps.host == "screen" {
            guard let screen = DeepLinkScreen(screenLink: url) else {
                // The name comes from whoever opened the link, so it stays out of the public log.
                logger.info("⟦DEEPLINK⟧ screen link ignored: name \(value("name") ?? "(none)", privacy: .private) is not on the allow-list")
                return nil
            }
            return .screen(screen)
        }
        guard let feed = value("feed") else { return nil }   // required for both share kinds

        switch comps.host {
        case "episode":
            let t = value("t").flatMap(Int.init)
            return .episode(feed: feed, guid: value("guid"), audioUrl: value("url"), startSec: t,
                            endSec: honoredClipEnd(startSec: t, rawEnd: value("tEnd")))
        case "podcast":
            return .podcast(feed: feed)
        default:
            return nil   // "action" (Live Activities) and anything else
        }
    }

    /// The `tEnd` a clip link may honor, or nil for today's open-ended behavior.
    ///
    /// Honored only when it is a whole number of seconds strictly after the start (an
    /// absent `t` starts at 0). Missing, `0`, empty, fractional, negative, or not after
    /// `t` all answer nil — a link from an older landing page, or one carrying a bad
    /// value, must behave exactly as links did before clips existed. The server enforces
    /// `endSec > startSec` at creation (`400 invalid_range`); this is the same rule on
    /// the way in, so a malformed link degrades to a timestamp rather than a clip that
    /// ends before it starts.
    static func honoredClipEnd(startSec: Int?, rawEnd: String?) -> Int? {
        guard let end = rawEnd.flatMap(Int.init) else { return nil }
        guard end > max(startSec ?? 0, 0) else { return nil }
        return end
    }
}
