import Foundation

enum MacAgentVisibility {
    static func publicShows(_ shows: [PodcastSnapshot]) -> [PodcastSnapshot] {
        let feeds = Dictionary(grouping: shows, by: \.feedUrl)
        return shows.filter { show in
            feeds[show.feedUrl]?.count == 1 && show.isPublishableToSystem
                && webAddress(show.feedUrl) && !ServerPrivateFeedRule.matches(show.feedUrl)
        }
    }

    static func publicEnclosure(_ address: String?) -> Bool {
        guard let address, webAddress(address) else { return false }
        return !ServerPrivateFeedRule.matches(address) && !FeedURLPrivacy.carriesSecret(address)
    }

    private static func webAddress(_ address: String) -> Bool {
        guard let url = URLComponents(string: address), let host = url.host, !host.isEmpty,
              let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme) else { return false }
        return url.user == nil && url.password == nil && url.fragment == nil
    }

    private static func exposes(_ identifier: String, in text: String) -> Bool {
        guard !identifier.isEmpty, text.contains(identifier) else { return false }
        // A short ordinary word ("lathe") or number ("2") may recur naturally in a title.
        return text == identifier || identifier.count >= 12 || identifier.contains { !$0.isLetter && !$0.isNumber }
    }

    /// Publisher text may itself contain the otherwise-withheld address or GUID.
    /// Omit the entire field in that case. Clipping before inspection can disclose a partial secret.
    static func display(_ title: String, identifiers: [String] = []) -> String? {
        guard !title.isEmpty, title.utf8.count <= 4_096 else { return nil }
        var text = title
        for _ in 0..<3 {
            guard let decoded = text.removingPercentEncoding, decoded != text else { break }
            text = decoded
        }
        guard !identifiers.contains(where: { exposes($0, in: text) }),
              text.range(of: #"(?:[a-z][a-z0-9+.-]*:/|(?<![\p{L}\p{N}])[/~]\S+|%(?:25|2f|3a)|www\.|[^\s/]+\.[a-z]{2,}/\S+|\S+@\S+\.\S+)"#,
                         options: [.regularExpression, .caseInsensitive]) == nil else { return nil }
        let output = title.components(separatedBy: .controlCharacters).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var bytes = 0
        let bounded = output.prefix(300).prefix { character in
            bytes += character.utf8.count
            return bytes <= 768
        }
        return bounded.isEmpty ? nil : String(bounded)
    }
}

/// Identity of the exact enclosure that passed the public-library check.
struct MacAgentVerifiedSource: Hashable, Sendable {
    let feed: String
    let guid: String
    let audioURL: String
}
