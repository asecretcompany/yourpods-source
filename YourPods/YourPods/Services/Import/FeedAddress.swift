import Foundation

/// A username and password for a protected feed: split out of `https://user:pass@host/feed`, or typed
/// in Needs attention. Kept in the Keychain, never in a stored address, never logged.
struct FeedCredentials: Sendable, Equatable {
    let username: String
    let password: String

    /// The `Authorization` header a fetch sends: the same Basic form `addSubscription` builds.
    var basicAuthHeader: String {
        "Basic \(Data("\(username):\(password)".utf8).base64EncodedString())"
    }
}

/// The longest feed address the app accepts, in UTF-8 bytes.
///
/// The YourPods server's `UNIQUE(user_id, device_id, podcast_url)` index rejects an address over about
/// 2,700 bytes. Its batched add is all or nothing, so one such address would fail its whole chunk on
/// every sync. No real feed address is this long.
enum FeedURLLimit {
    static let maxBytes = 2_048

    static func isAcceptable(_ url: String) -> Bool {
        url.utf8.count <= maxBytes
    }
}

/// Turns what an OPML file or a paste calls a feed address into the address the app stores.
enum FeedAddress {
    struct Normalized: Sendable, Equatable {
        let address: String
        let credentials: FeedCredentials?
    }

    private static let podcastSchemes = ["feed:", "pcast:", "itpc:", "podcast:"]

    /// Trims whitespace, maps `feed:`, `pcast:`, `itpc:` and `podcast:` to `https:` (keeping an `http:` or
    /// `https:` that follows), and moves a `user:pass@` part into `credentials`. Nothing else is rewritten.
    /// Nil for an empty string.
    static func normalize(_ raw: String) -> Normalized? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let scheme = podcastSchemes.first(where: { text.lowercased().hasPrefix($0) }) {
            text = String(text.dropFirst(scheme.count))
            if text.hasPrefix("//") { text = String(text.dropFirst(2)) }
            let rest = text.lowercased()
            if !(rest.hasPrefix("http://") || rest.hasPrefix("https://")) {
                text = "https://" + text
            }
        }
        return splitCredentials(text)
    }

    /// Whether the app can fetch and store this address: http or https, a host, and within the limit.
    static func isAddable(_ address: String) -> Bool {
        let lower = address.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return false }
        guard FeedURLLimit.isAcceptable(address) else { return false }
        guard let host = URL(string: address)?.host, !host.isEmpty else { return false }
        return true
    }

    /// Removes `user:pass@` from the authority by hand, so the rest of the address is left as written.
    private static func splitCredentials(_ text: String) -> Normalized {
        guard let schemeEnd = text.range(of: "://") else { return Normalized(address: text, credentials: nil) }
        let afterScheme = text[schemeEnd.upperBound...]
        let authorityEnd = afterScheme.firstIndex(where: { "/?#".contains($0) }) ?? afterScheme.endIndex
        let authority = afterScheme[..<authorityEnd]
        guard let at = authority.lastIndex(of: "@") else { return Normalized(address: text, credentials: nil) }
        let userInfo = authority[..<at]
        let host = authority[authority.index(after: at)...]
        let parts = userInfo.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let rawUser = String(parts.first ?? "")
        let rawPassword = parts.count > 1 ? String(parts[1]) : ""
        let address = String(text[..<schemeEnd.upperBound]) + host + afterScheme[authorityEnd...]
        let username = rawUser.removingPercentEncoding ?? rawUser
        guard !username.isEmpty else { return Normalized(address: address, credentials: nil) }
        return Normalized(address: address,
                          credentials: FeedCredentials(username: username,
                                                       password: rawPassword.removingPercentEncoding ?? rawPassword))
    }
}
