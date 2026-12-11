import Foundation

/// The Ultra feed key and the feed URL as sent on the wire.
///
/// The key is how the app compares its own rows with the server's answers; the server keys every Ultra
/// record on it. It is a string-only port of the server's feed-key
/// function, tested against `ultra-feed-keys.json`, the one tie to
/// that function. No `URL` or `URLComponents`: both rewrite hosts and paths in ways the server's function does
/// not. It works on UTF-8 bytes, not `Character`s, because Swift treats "\r\n" as one `Character` and a
/// `Character` trim would leave it. Every delimiter is ASCII, so splitting bytes never cuts a scalar.
enum UltraFeedKey {
    /// The six-step normaliser. `nil` means "not an Ultra feed": the server would answer
    /// `400 invalid_feed_url`.
    ///
    /// 1. Trim space, tab, CR and LF from both ends, nothing else.
    /// 2. The scheme is `http` or `https` in any letter case, then `://`; it is dropped.
    /// 3. The authority runs to the first `/`, `?` or `#`. Everything up to the last `@` is kept exactly.
    ///    In the host, ASCII `A`-`Z` are lower-cased and nothing else changes. A port is dropped when it is
    ///    empty or the scheme's default (80 for http, 443 for https). An empty host is `nil`.
    /// 4. Every trailing `/` of the path is dropped.
    /// 5. The query is kept exactly, except that a bare `?` is dropped.
    /// 6. The fragment is dropped.
    static func key(_ raw: String) -> String? {
        let input = trimmed(Array(raw.utf8))

        guard let (isHTTPS, afterScheme) = splitScheme(input) else { return nil }

        let authorityEnd = afterScheme.firstIndex { $0 == 0x2F || $0 == 0x3F || $0 == 0x23 } ?? afterScheme.endIndex
        let authority = afterScheme[..<authorityEnd]
        let tail = afterScheme[authorityEnd...]

        let hostStart = authority.lastIndex(of: 0x40).map { authority.index(after: $0) } ?? authority.startIndex
        let userinfo = authority[..<hostStart]
        var host = authority[hostStart...].map(lowerASCII)

        // A bracketed IPv6 host with no port ends in "]" and is left alone. After the last ":", only digits
        // make a port; anything else is part of the host.
        if host.last != 0x5D, let colon = host.lastIndex(of: 0x3A) {
            let port = host[(colon + 1)...]
            if port.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) {
                let defaultPort = isHTTPS ? "443" : "80"
                if port.isEmpty || String(decoding: port, as: UTF8.self) == defaultPort {
                    host.removeSubrange(colon...)
                }
            }
        }
        guard !host.isEmpty else { return nil }

        let pathEnd = tail.firstIndex { $0 == 0x3F || $0 == 0x23 } ?? tail.endIndex
        var path = tail[..<pathEnd]
        while path.last == 0x2F { path = path.dropLast() }

        var query = ArraySlice<UInt8>()
        if pathEnd < tail.endIndex, tail[pathEnd] == 0x3F {
            let queryEnd = tail[pathEnd...].firstIndex(of: 0x23) ?? tail.endIndex
            query = tail[pathEnd..<queryEnd]
            if query.count == 1 { query = [] }
        }

        var key: [UInt8] = []
        key.append(contentsOf: userinfo)
        key.append(contentsOf: host)
        key.append(contentsOf: path)
        key.append(contentsOf: query)
        return String(decoding: key, as: UTF8.self)
    }

    /// The feed URL as sent on the wire: trimmed of space, tab, CR and LF at both ends, nothing else
    /// Never the key: case, port, path slash and fragment all go as the app has them.
    static func wireValue(_ raw: String) -> String {
        String(decoding: trimmed(Array(raw.utf8)), as: UTF8.self)
    }

    // MARK: - Byte helpers

    private static func trimmed(_ bytes: [UInt8]) -> ArraySlice<UInt8> {
        var slice = bytes[...]
        while let first = slice.first, isEdgeSpace(first) { slice = slice.dropFirst() }
        while let last = slice.last, isEdgeSpace(last) { slice = slice.dropLast() }
        return slice
    }

    private static func isEdgeSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A
    }

    private static func splitScheme(_ input: ArraySlice<UInt8>) -> (isHTTPS: Bool, rest: ArraySlice<UInt8>)? {
        if hasPrefix(input, "https://") { return (true, input.dropFirst(8)) }
        if hasPrefix(input, "http://") { return (false, input.dropFirst(7)) }
        return nil
    }

    /// Case-insensitive over ASCII only.
    private static func hasPrefix(_ input: ArraySlice<UInt8>, _ literal: String) -> Bool {
        let expected = Array(literal.utf8)
        guard input.count >= expected.count else { return false }
        return zip(input, expected).allSatisfy { lowerASCII($0) == $1 }
    }

    /// `A`-`Z` only. Unicode case mapping differs between Go and JavaScript for a few letters; ASCII does not.
    private static func lowerASCII(_ byte: UInt8) -> UInt8 {
        byte >= 0x41 && byte <= 0x5A ? byte + 0x20 : byte
    }
}

/// Whether a podcast or an episode address must never reach Ultra: the listener's private and paid feeds stay
/// on the device. The server refuses them (`private_feed`), but only after it has the address, which for such a feed often holds the
/// listener's secret. Private here is everything the server's own rule would refuse (`ServerPrivateFeedRule`, its credential
/// parameters and user names), the paid-feed hosts (`PaidFeedHost`), and a feed with a login. Not `FeedURLPrivacy`, the system
/// surfaces' wider test: it calls any query string or UUID private, which would take Ultra from public feeds the server serves
/// (every Omny feed, a Squarespace `?format=rss`), so Ultra works exactly where the server would serve it.
enum UltraFeedPrivacy {
    /// Whether the feed at `feedUrl` is private or paid. `requiresLogin` is the podcast's `requiresAuth`.
    static func isPrivateFeed(_ feedUrl: String, requiresLogin: Bool = false) -> Bool {
        requiresLogin || isPrivateAddress(feedUrl)
    }

    /// Whether an address (an episode's audio, or a feed) is private to the server's rule, sits on a paid-feed host or carries a user
    /// name or password. Nil or empty is not.
    static func isPrivateAddress(_ address: String?) -> Bool {
        guard let address, !address.isEmpty else { return false }
        if ServerPrivateFeedRule.matches(address) || PaidFeedHost.matches(address) { return true }
        guard let parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return parts.user != nil || parts.password != nil
    }
}
