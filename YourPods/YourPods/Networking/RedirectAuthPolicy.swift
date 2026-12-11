import Foundation

/// Decides whether an `Authorization` header (or a stored credential) may follow
/// a redirect.
///
/// A redirect target is chosen by the server, not the user, so it is
/// attacker-influenceable: a compromised or hostile feed host — or anyone on the
/// path, since ATS is disabled app-wide (`NSAllowsArbitraryLoads`) and plain-HTTP
/// feeds are supported for self-hosted servers — can redirect an authenticated
/// request anywhere and collect whatever the client sends along. `URLSession`
/// strips the header on redirect by default for exactly this reason; every
/// re-attach is the app opting back out of that protection and owes a check.
///
/// This lives in one place instead of in each delegate because duplication is
/// what produced the original bug. `URLResolver`'s `RedirectTracker` carried the
/// correct host-parity and downgrade checks from the initial Swift port;
/// `RSSService`'s `FeedAuthDelegate`, written later, re-implemented the
/// re-attach without them and was never backfilled. A third delegate would have
/// been a third chance to forget.
enum RedirectAuthPolicy {

    /// Whether the `Authorization` header may be carried from `original` to
    /// `redirected`.
    ///
    /// Fails closed: anything it cannot positively verify — a missing URL, a URL
    /// with no host — denies. Two absent hosts are never a match, which a naive
    /// `original.host == redirected.host` would accept as `nil == nil`.
    static func allowsAuthHeader(from original: URL?, to redirected: URL?) -> Bool {
        guard let original, let redirected,
              let originalHost = original.host, let newHost = redirected.host,
              hostsMatch(originalHost, newHost) else { return false }

        // HTTPS → HTTP puts the credential on the wire in cleartext even though
        // the host is unchanged. http → http is already cleartext by the user's
        // own choice of feed URL, and http → https is strictly safer, so only
        // the downgrade is refused.
        if original.scheme?.lowercased() == "https", redirected.scheme?.lowercased() == "http" {
            return false
        }
        return true
    }

    /// Whether an HTTP Basic/Digest challenge from `host` may be answered with
    /// the credential held for `originalURL`.
    ///
    /// The challenge handler is the second escape route and needs its own check:
    /// a redirect chain that ends at a foreign host which then returns 401 would
    /// otherwise be handed the feed's username and password directly, without
    /// the header ever being "re-attached".
    ///
    /// Same host is not enough: a feed the user gave over HTTPS that redirects to
    /// `http://` on the same host and then challenges would get its username and
    /// password in cleartext. `challengeProtocol` is the protection space's
    /// `protocol`; after an HTTPS original anything but `https` (including an
    /// unknown protocol) is refused. Not `receivesCredentialSecurely`: that
    /// reports Digest over plain HTTP as secure.
    static func allowsCredentials(forChallengeHost host: String, challengeProtocol: String?, originalURL: URL?) -> Bool {
        guard let originalURL, let originalHost = originalURL.host else { return false }
        guard hostsMatch(originalHost, host) else { return false }
        if originalURL.scheme?.lowercased() == "https", challengeProtocol?.lowercased() != "https" {
            return false
        }
        return true
    }

    /// True only when both URLs have a non-empty host and the hosts match exactly, case-insensitively. Ports and
    /// schemes are not compared. Fails closed on a nil URL or a missing or empty host (`http://:8080/` has host "").
    static func sameHost(_ a: URL?, _ b: URL?) -> Bool {
        guard let aHost = a?.host, let bHost = b?.host, !aHost.isEmpty else { return false }
        return hostsMatch(aHost, bHost)
    }

    /// Exact host match, case-insensitively (RFC 3986 §3.2.2 — the host is
    /// case-insensitive, so rejecting `Feeds.Example.com` vs `feeds.example.com`
    /// would break real feeds for no security gain).
    ///
    /// Deliberately NOT a suffix or registrable-domain match: `evil.example.com`
    /// is a different host from `example.com` and must not inherit its
    /// credentials. Cookie-style domain scoping is the wrong model here.
    private static func hostsMatch(_ a: String, _ b: String) -> Bool {
        a.compare(b, options: .caseInsensitive) == .orderedSame
    }
}
