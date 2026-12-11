import Foundation
import os

/// How the Watch answers a download's auth challenge with a feed login the iPhone copied to it, what a failed
/// download means to the listener, and which headers a protected stream carries.
/// Shared so `YourPodsTests` covers it; the Watch's `WatchDownloadManager`, `WatchAudioManager` and
/// `WatchFeedAuthDelegate` are the callers.
///
/// Where a login may go is `RedirectAuthPolicy`'s decision, never re-implemented here: this only adds which
/// challenges are a login's to answer, and when the host has already refused it.
enum WatchAuthPolicy {

    enum ChallengeAnswer: Equatable {
        /// Answer with the feed's login. A download answers `.forSession`; the feed check answers `.none`.
        case useCredential
        /// The host already refused the login for this task.
        case rejectLogin
        /// Not ours to answer: let URLSession handle it.
        case defaultHandling
    }

    /// Whether `method` is a challenge a feed login can answer: HTTP Basic or HTTP Digest. Server trust, client
    /// certificates and the rest are left to URLSession.
    static func isLoginChallenge(method: String) -> Bool {
        method == NSURLAuthenticationMethodHTTPBasic || method == NSURLAuthenticationMethodHTTPDigest
    }

    /// Which login a repeat challenge says already failed on this task (`challenge.proposedCredential`), compared with
    /// the Watch's current login for the feed.
    enum FailedLogin: Equatable, Sendable {
        /// The Watch's current login failed: the host refused it.
        case current
        /// Another login failed, such as an older password URLSession presented again from its session cache. The
        /// current login hasn't been tried yet.
        case other
        /// The challenge names no login. Read as the current one (fail closed), so a host that keeps refusing never
        /// gets the same login over and over.
        case unknown
    }

    /// Compares the login a challenge proposes (the one that failed, on a repeat challenge) with the Watch's current
    /// login. Only a user and password that both match are the current login.
    static func failedLogin(proposedUser: String?, proposedPassword: String?,
                            current: WatchWireFormat.FeedCredential?) -> FailedLogin {
        guard let proposedUser else { return .unknown }
        guard let current, proposedUser == current.username, proposedPassword == current.password else { return .other }
        return .current
    }

    /// How to answer one auth challenge on a download.
    ///
    /// - Parameters:
    ///   - method: the protection space's `authenticationMethod`.
    ///   - host: the host that sent the challenge, which can be a redirect's target.
    ///   - challengeProtocol: the protection space's `protocol` (`"https"`, `"http"`, or nil when unknown).
    ///   - originalURL: the enclosure URL the download was started with (already P3-stripped).
    ///   - previousFailureCount: how many times this task's login was already refused.
    ///   - failedLogin: on a repeat challenge, which login failed (`failedLogin(proposedUser:proposedPassword:current:)`).
    ///     Ignored on a first challenge.
    ///   - hasCredential: whether the Watch holds a login for the episode's feed.
    static func answer(method: String, host: String, challengeProtocol: String?, originalURL: URL?,
                       previousFailureCount: Int, failedLogin: FailedLogin, hasCredential: Bool) -> ChallengeAnswer {
        guard isLoginChallenge(method: method) else { return .defaultHandling }
        guard RedirectAuthPolicy.allowsCredentials(forChallengeHost: host, challengeProtocol: challengeProtocol,
                                                   originalURL: originalURL) else { return .defaultHandling }
        guard hasCredential else { return .defaultHandling }
        // A repeat challenge refuses the current login only when that is the one that failed. An older login
        // URLSession presented from its session cache failing says nothing about the current one.
        guard previousFailureCount <= 0 || failedLogin == .other else { return .rejectLogin }
        return .useCredential
    }

    /// What a failed download tells the listener.
    enum DownloadFailure: String, Equatable, Sendable {
        /// The host wants a login the Watch doesn't have: the iPhone can fetch it.
        case needsPhone
        /// Anything else, including a login the host rejected.
        case failed
    }

    /// Classifies a failed download. Only a 401 or 403 with no login on the Watch means the iPhone can help; a
    /// login the host refused (401 with a login, or a cancelled login challenge) is a plain failure, since the
    /// iPhone holds the same login.
    static func failure(httpStatus: Int?, errorCode: URLError.Code?, hadCredential: Bool) -> DownloadFailure {
        if let httpStatus, httpStatus == 401 || httpStatus == 403, !hadCredential {
            return .needsPhone
        }
        return .failed
    }

    /// The headers a protected feed's stream carries once its redirect chain is resolved, mirroring
    /// `AudioManager.playEpisode`: the login goes on the asset only when `RedirectAuthPolicy` lets it follow the chain
    /// from `requested` to `resolved`. A stream's tracking hops cross hosts by design, so a login on the raw enclosure
    /// URL would reach every one of them (the August 2026 bug).
    ///
    /// Pass nil for `resolved` when the chain was not positively resolved (a failure or a timeout): there is then no
    /// header, since the chain is unknown. Equal URLs mean a chain with no redirect.
    ///
    /// - Parameters:
    ///   - credential: the login for the episode's feed, or nil when the Watch has none.
    ///   - requested: the URL that was resolved (the enclosure as the Watch got it, already P3-stripped).
    ///   - resolved: the end of its redirect chain, or nil when it wasn't resolved or the answer isn't a URL.
    /// - Returns: `["Authorization": <Basic>]`, or nil for no login header.
    static func streamingHeaders(credential: WatchWireFormat.FeedCredential?, requested: URL?,
                                 resolved: URL?) -> [String: String]? {
        guard let credential, RedirectAuthPolicy.allowsAuthHeader(from: requested, to: resolved) else { return nil }
        return ["Authorization": credential.basicAuthHeader]
    }
}

/// The Watch feed check's task delegate for a feed with a login, mirroring `RSSService.FeedAuthDelegate`.
/// - On a redirect, it re-attaches the login only where `RedirectAuthPolicy` allows, and otherwise strips it
///   explicitly, never leaving that to CFNetwork.
/// - On a challenge, it answers through `WatchAuthPolicy.answer`, so only Basic or Digest from the feed's own host
///   (never after an https→http downgrade) gets the login, for that request only (persistence `.none`).
///
/// Sendable because URLSession calls it on its own queue: it holds only the immutable, Sendable login.
final class WatchFeedAuthDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private static let logger = Logger(subsystem: "com.yourpods", category: "WatchFeedCheck")
    private let credential: WatchWireFormat.FeedCredential

    init(credential: WatchWireFormat.FeedCredential) {
        self.credential = credential
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var redirected = request
        if RedirectAuthPolicy.allowsAuthHeader(from: task.originalRequest?.url, to: request.url) {
            redirected.setValue(credential.basicAuthHeader, forHTTPHeaderField: "Authorization")
        } else {
            Self.logger.info("⟦watch-logins⟧ feed check: a redirect left the feed's host or downgraded to http — dropping the login")
            redirected.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(redirected)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        let failedLogin = WatchAuthPolicy.failedLogin(proposedUser: challenge.proposedCredential?.user,
                                                      proposedPassword: challenge.proposedCredential?.password,
                                                      current: credential)
        let answer = WatchAuthPolicy.answer(
            method: space.authenticationMethod, host: space.host, challengeProtocol: space.protocol,
            originalURL: task.originalRequest?.url, previousFailureCount: challenge.previousFailureCount,
            failedLogin: failedLogin, hasCredential: true)
        switch answer {
        case .useCredential:
            // `.none`, not `.forSession`: the check runs on URLSession.shared, whose credential storage
            // lasts as long as the process, so a session credential would outlive Sync to Apple Watch being turned
            // off. Every check sends the login afresh anyway.
            Self.logger.info("⟦watch-logins⟧ feed check: answering a login challenge")
            completionHandler(.useCredential, URLCredential(user: credential.username, password: credential.password,
                                                            persistence: .none))
        case .rejectLogin:
            // The host refused the login. Default handling, as for downloads (spike E): the 401 then reaches
            // `WatchFeedCheck.outcome(forStatus:hadCredential:)`, which reads it as a failed check, rather than
            // ending as URLError.cancelled.
            Self.logger.info("⟦watch-logins⟧ feed check: the host refused the login")
            completionHandler(.performDefaultHandling, nil)
        case .defaultHandling:
            if WatchAuthPolicy.isLoginChallenge(method: space.authenticationMethod) {
                Self.logger.info("⟦watch-logins⟧ feed check: declined a login challenge: refusedByPolicy")
            }
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
