import Foundation

/// Decides where a password-protected feed's login may go when one of its episodes is played or downloaded.
///
/// The login belongs to the feed's host. An episode's audio is often served from somewhere else (a hosting
/// provider, a CDN, a tracking prefix), and that host must not receive the login just because the feed has one.
/// It gets the login only when it is the feed's own host, or when it asks for one itself by answering 401.
///
/// Pure decisions only: no I/O, no logging. The unauthenticated probe that produces a `ProbeResult` is a
/// separate type, so these rules can be tested without a network.
enum StreamLoginPolicy {

    /// Which way an episode's audio URL relates to its feed.
    enum Route: Equatable, Sendable {
        /// The audio is on the feed's own host: the login may go with it, as it always has.
        case feedHost
        /// The audio is on another host: it gets the login only if a probe shows it asks for one.
        case otherHost
    }

    /// What one unauthenticated probe of an audio URL showed.
    enum ProbeResult: Equatable, Sendable {
        /// The chain ended below 400 at this URL.
        case open(String)
        /// The audio's own host answered 401.
        case wantsLogin
        /// Anything else: no response, an error status, or a 401 from a host the audio was sent on to.
        case unknown
    }

    /// What to do with an audio URL once it has been probed.
    struct Target: Equatable, Sendable {
        /// What to resolve or play next.
        let url: String
        /// True: continue on today's login path for `url`.
        let sendsLogin: Bool
        /// True: `url` is already the end of the chain, so the resolver is skipped.
        let isResolved: Bool
    }

    /// `.feedHost` only when the feed and the audio share a host. Fails closed: a missing, empty or unparseable
    /// URL on either side is `.otherHost`.
    static func route(feedURL: String?, audioURL: String) -> Route {
        let feed = feedURL.flatMap { URL(string: $0) }
        return RedirectAuthPolicy.sameHost(feed, URL(string: audioURL)) ? .feedHost : .otherHost
    }

    /// Reads one unauthenticated probe of `requested`. `status` is nil when there was no HTTP response, and
    /// `final` is the URL the response came from.
    ///
    /// A 401 counts as `.wantsLogin` only if the chain stayed on the audio's own host, over a transport no
    /// weaker than the one requested (`RedirectAuthPolicy.allowsAuthHeader`): a 401 from a host the audio was
    /// redirected to says nothing about whether the audio's host wants this login.
    static func probeResult(status: Int?, requested: URL, final: URL?) -> ProbeResult {
        guard let status, let final else { return .unknown }
        if status < 400 { return .open(final.absoluteString) }
        if status == 401, RedirectAuthPolicy.allowsAuthHeader(from: requested, to: final) { return .wantsLogin }
        return .unknown
    }

    /// What to do after a probe of `audioURL`: use the end of an open chain as it is, send the login to a host
    /// that asked for it, and otherwise carry on without one.
    static func target(after probe: ProbeResult, audioURL: String) -> Target {
        switch probe {
        case .open(let resolved): Target(url: resolved, sendsLogin: false, isResolved: true)
        case .wantsLogin: Target(url: audioURL, sendsLogin: true, isResolved: false)
        case .unknown: Target(url: audioURL, sendsLogin: false, isResolved: false)
        }
    }
}
