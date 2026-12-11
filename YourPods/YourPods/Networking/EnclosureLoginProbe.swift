import Foundation
import os

/// One unauthenticated ranged GET that says whether an audio address is open or its own host wants a login.
///
/// It sends no `Authorization` header and keeps no credentials, so a host that answers 401 is asking for a login
/// on its own account, not being handed one. It stops at the response headers: the body is never read, so a
/// server that ignores `Range` and streams the whole episode costs one cancelled request.
///
/// `StreamLoginPolicy.probeResult` reads the answer. Nothing is cached, and nothing but a reason word is logged:
/// an audio URL is a listener's private information.
struct EnclosureLoginProbe: Sendable {
    private let makeConfiguration: @Sendable () -> URLSessionConfiguration
    private let timeout: TimeInterval

    private static let logger = Logger(subsystem: "com.yourpods", category: "EnclosureLoginProbe")

    /// - Parameters:
    ///   - configuration: A fresh session configuration for each probe; a test stubs the transport through it.
    ///   - timeout: The most the whole probe may take, every redirect hop included, before it gives up.
    init(configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral },
         timeout: TimeInterval = 5) {
        self.makeConfiguration = configuration
        self.timeout = timeout
    }

    /// Asks `audioURL`'s host once, with no login. `.unknown` for a string that isn't a URL, a local path, a
    /// thrown error or a timeout.
    func probe(_ audioURL: String) async -> StreamLoginPolicy.ProbeResult {
        guard !audioURL.hasPrefix("/"), let url = URL(string: audioURL) else {
            Self.logger.debug("probe: not a URL")
            return .unknown
        }

        let configuration = makeConfiguration()
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = timeout
        // `timeoutIntervalForRequest` is an idle timer that restarts on each hop's data. This one is a wall clock for
        // the whole probe, so a chain of slow hops can't hold up playback for longer than `timeout` in total.
        configuration.timeoutIntervalForResource = timeout
        // No delegate: redirects follow URLSession's default handling, and there is no login to protect.
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        request.applyYourPodsUserAgent()

        let response: URLResponse
        do {
            let (bytes, received) = try await session.bytes(for: request)
            // The headers are all this needs. Stop the transfer now: a host that ignores `Range` would
            // otherwise send the whole episode, and the bytes are never iterated.
            bytes.task.cancel()
            response = received
        } catch {
            Self.logger.debug("probe: no response")
            return .unknown
        }

        let http = response as? HTTPURLResponse
        let result = StreamLoginPolicy.probeResult(status: http?.statusCode, requested: url, final: http?.url)
        switch result {
        case .open: Self.logger.debug("probe: open")
        case .wantsLogin: Self.logger.debug("probe: wants a login")
        case .unknown: Self.logger.debug("probe: unknown")
        }
        return result
    }
}
