import Foundation

/// The rules of a phone-free feed check on the Apple Watch: what may be fetched, what an HTTP status or a thrown error means, and when a
/// streamed body has given enough. Shared so `YourPodsTests` can test it; `WatchFeedFetcher`
/// (Watch target) does the networking.
enum WatchFeedCheck {
    /// The three newest episodes.
    static let limit = 3
    /// Never read more than this much of a feed.
    static let maxBytes = 512 * 1024
    /// `RSSService.requestTimeout`, the iPhone's per-feed timeout.
    static let timeout: TimeInterval = 30

    enum Outcome: Equatable, Sendable {
        /// Up to `limit` playable episodes, newest first.
        case episodes([WatchFeedHead.Item])
        /// A feed whose whole body was read and parsed, with nothing playable in it.
        case noneFound
        /// Not something the Watch can fetch: the URL is not http(s), or the host wants credentials
        /// the Watch does not have.
        case needsPhone
        /// Network failure, an error status (a login the host refused included), a body that is not a
        /// feed or does not parse, or a read stopped at a cap (512 KB or 30 s) before anything playable.
        case failed
    }

    /// The feed's URL if the Watch may fetch it itself. http or https: the Watch matches the iPhone,
    /// whose App Transport Security exception it carries. A URL carrying a user or password still needs the iPhone. Cleans the stored string the
    /// way `URLSanitizer.sanitize` does before the iPhone fetches, except that another scheme stays
    /// unfetchable.
    static func fetchableURL(_ feedUrl: String) -> URL? {
        var raw = feedUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.contains("://") { raw = "https://" + raw }
        if raw.hasSuffix("/") { raw.removeLast() }
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else { return nil }
        return url
    }

    /// What an HTTP status means for the check, or nil when the body should be read. A 401 or 403 means the iPhone
    /// can read the feed only when the Watch sent no login. After a login the host refused, the
    /// check failed: the iPhone holds the same login (as `WatchAuthPolicy.failure` for downloads).
    static func outcome(forStatus status: Int, hadCredential: Bool) -> Outcome? {
        switch status {
        case 200..<300: return nil
        case 401, 403: return hadCredential ? .failed : .needsPhone
        default: return .failed
        }
    }

    /// What a thrown network error means for the check. An App Transport Security refusal means the
    /// iPhone may still read the feed. The Watch now carries the iPhone's exception,
    /// so that refusal is not expected. Anything else, cancellation included, is a failed check.
    static func outcome(forError error: Error) -> Outcome {
        (error as? URLError)?.code == .appTransportSecurityRequiresSecureConnection ? .needsPhone : .failed
    }

    /// Whether an episode screen with no rows shows the check row. Never once the iPhone has
    /// answered, even with an empty list. Otherwise once a check has started, so its result stays
    /// on screen when the iPhone comes back into reach without answering, or while the iPhone's
    /// request failed or it is out of reach.
    static func showsCheckRow(replyArrived: Bool, requestFailed: Bool, phoneReachable: Bool,
                              checkStarted: Bool) -> Bool {
        !replyArrived && (checkStarted || requestFailed || !phoneReachable)
    }

    /// Takes a feed body chunk by chunk and says when it has enough. Parses only when the
    /// `</item>` hint has reached `limit` and grown since the last parse.
    struct Reader {
        enum Step: Equatable {
            case needMore
            case done(Outcome)
        }

        private var data = Data()
        private var closedAtLastParse = 0
        /// The feed lists its oldest episode first, so its newest are at the end of the body: no
        /// parse until `finish`.
        private var readsToTheEnd = false

        mutating func consume(_ chunk: Data) -> Step {
            // Never past the cap, whatever the chunk size.
            data.append(chunk.prefix(WatchFeedCheck.maxBytes - data.count))
            let closed = WatchFeedHead.closedItemCount(in: data)
            if !readsToTheEnd && closed >= WatchFeedCheck.limit && closed > closedAtLastParse {
                closedAtLastParse = closed
                let head = WatchFeedHead.parse(data, limit: WatchFeedCheck.limit)
                if head.items.count >= WatchFeedCheck.limit {
                    if head.complete { return .done(.episodes(head.items)) }
                    // A full head the parser did not stop at the limit: an oldest-first feed read only part way.
                    readsToTheEnd = true
                }
            }
            if data.count >= WatchFeedCheck.maxBytes { return .done(finish(capped: true)) }
            return .needMore
        }

        /// The result from what has been read. `capped`: the read stopped at the byte or time cap
        /// rather than at the end of the body, so nothing playable yet is a failed check, not
        /// an empty feed. A whole body that does not parse is a failed check too.
        func finish(capped: Bool = false) -> Outcome {
            let head = WatchFeedHead.parse(data, limit: WatchFeedCheck.limit)
            if !head.items.isEmpty { return .episodes(head.items) }
            return head.isFeed && head.complete && !capped ? .noneFound : .failed
        }
    }
}
