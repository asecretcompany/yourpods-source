import Foundation
import os

/// Reads the newest episodes straight from a podcast's feed, for when the iPhone does not answer.
/// Manual only: the episode screen's Check Feed button is the only caller. Requests only
/// the podcast's feed URL (following its redirects, as the iPhone does), with no cookies and the
/// same frozen User-Agent the iPhone sends. http and https both, like the iPhone.
/// A feed with a login copied from the iPhone sends it only
/// to the feed's host: a redirect carries it on only to the same host and never from https to
/// http, and only a challenge from that host is answered (`WatchFeedAuthDelegate`).
enum WatchFeedFetcher {
    private static let logger = Logger(subsystem: "com.yourpods", category: "WatchFeedCheck")
    private static let chunkSize = 16 * 1024

    /// - Parameter credential: the feed's login from `WatchFeedCredentialStore`, or nil for none. Without one, a
    ///   401 or 403 means the iPhone can read the feed; with one, the host refused it and the check failed
    ///   (`WatchFeedCheck.outcome(forStatus:hadCredential:)`).
    static func check(feedUrl: String, credential: WatchWireFormat.FeedCredential?,
                      session: URLSession = .shared) async -> WatchFeedCheck.Outcome {
        guard let url = WatchFeedCheck.fetchableURL(feedUrl) else {
            logger.info("Feed check: the feed URL isn't http(s), carries a login, or has no host — needs the iPhone")
            return .needsPhone
        }
        // Idle timeout per request; the loop below also caps the total. Cellular is allowed
        // even with Wi-Fi-only downloads on: URLRequest allows it by default.
        var request = URLRequest(url: url, timeoutInterval: WatchFeedCheck.timeout)
        request.applyYourPodsUserAgent()
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        // The login, if any, goes on the feed request; the delegate holds it to RedirectAuthPolicy after that.
        let delegate: WatchFeedAuthDelegate?
        if let credential {
            request.setValue(credential.basicAuthHeader, forHTTPHeaderField: "Authorization")
            delegate = WatchFeedAuthDelegate(credential: credential)
        } else {
            delegate = nil
        }
        // The total cap. The request's timeout above only bounds silence between bytes.
        let deadline = ContinuousClock.now + .seconds(WatchFeedCheck.timeout)
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
            // Stops the transfer once enough has been read, and is harmless after it ended.
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else {
                logger.error("Feed check: response is not HTTP")
                return .failed
            }
            if let early = WatchFeedCheck.outcome(forStatus: http.statusCode, hadCredential: credential != nil) {
                logger.info("Feed check: HTTP \(http.statusCode)")
                return early
            }
            var reader = WatchFeedCheck.Reader()
            var chunk = Data()
            chunk.reserveCapacity(chunkSize)
            for try await byte in bytes {
                chunk.append(byte)
                // Checked per byte, so a host trickling bytes cannot hold the check open much past
                // 30 s: the request's idle timeout bounds the last gap, about 60 s at worst.
                let timedOut = ContinuousClock.now >= deadline
                guard chunk.count >= chunkSize || timedOut else { continue }
                if case .done(let outcome) = reader.consume(chunk) { return outcome }
                chunk.removeAll(keepingCapacity: true)
                // Left the screen, or the iPhone answered: stop the transfer (the defer cancels it).
                if Task.isCancelled { return .failed }
                // Also after the parse: time spent in `consume` counts toward the cap.
                if timedOut || ContinuousClock.now >= deadline {
                    logger.info("Feed check: 30 s cap reached — using what was read")
                    // Past a cap, nothing playable yet is a failed check, not an empty feed.
                    return reader.finish(capped: true)
                }
            }
            if case .done(let outcome) = reader.consume(chunk) { return outcome }
            return reader.finish()
        } catch {
            logger.error("Feed check failed: \(error.localizedDescription)")
            return WatchFeedCheck.outcome(forError: error)
        }
    }
}
