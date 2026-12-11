import Foundation

/// Which links in What's New and News may open. Anything this rejects renders its item read-only.
///
/// Accepted: an `https` URL whose host is exactly `yourpods.app` (scheme and host compared case-insensitively; no subdomain, no
/// trailing dot, no user info, no port but the default 443), or a `yourpods://screen?name=<id>` link whose name is on the
/// `DeepLinkScreen` allow-list. No other `yourpods://` link is accepted, not even a share link the parser understands.
///
/// Pure, and logs nothing (a view may ask on every render, so the caller logs its own decision): a `yourpods://screen` link is read
/// through the unlogged `DeepLinkScreen(screenLink:)`, never through `DeepLinkParser.parse`, which logs a name it ignores.
///
/// The policy does not know the account: `yourpods://screen?name=ultra` passes here, and the router ignores it for an account without
/// Ultra (`DeepLinkRouter.isUltraEnabled`). A card that wants such an item read-only must check Ultra itself.
enum AnnouncementLinkPolicy {
    /// The one web host a link may open.
    static let webHost = "yourpods.app"

    /// True when `url` may open; false renders the item read-only.
    static func allows(_ url: URL) -> Bool {
        if url.scheme == "yourpods" {
            return DeepLinkScreen(screenLink: url) != nil
        }
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https",
              parts.host?.lowercased() == webHost,
              parts.user == nil, parts.password == nil else { return false }
        return parts.port == nil || parts.port == 443
    }
}
