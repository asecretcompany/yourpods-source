import Foundation
import os

/// Manages the Nextcloud Login Flow v2 HTTP protocol.
///
/// The flow has two phases:
/// 1. **Initiate** — `POST /index.php/login/v2` returns a poll token and login URL.
/// 2. **Poll** — `POST /login/v2/poll` with the token until the user grants access
///    or the 20-minute token expires.
///
/// On success, the server returns a `loginName` and `appPassword` that are used
/// identically to a manually-created app password for gPodder sync Basic Auth.
///
/// **Reference:** https://docs.nextcloud.com/server/latest/developer_manual/client_apis/LoginFlow/index.html
actor LoginFlowClient {

    /// The result of a successful `POST /index.php/login/v2` initiation.
    struct LoginFlowSession {
        let pollToken: String
        let pollEndpoint: URL
        let loginURL: URL
    }

    /// The credentials returned after a successful Login Flow grant.
    struct LoginFlowResult {
        let server: String
        let loginName: String
        let appPassword: String
    }

    static let pollInterval: Duration = .seconds(2)

    /// The connection failures a poll waits out and retries; every other error ends the poll.
    static let transientPollErrors: Set<URLError.Code> = [
        .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .dnsLookupFailed,
    ]
    static let tokenTimeout: TimeInterval = 20 * 60 // 20 minutes

    private let session: URLSession
    private let pollDelay: Duration
    private let logger = Logger(subsystem: "com.yourpods", category: "sync")

    init(session: URLSession = .shared, pollDelay: Duration = LoginFlowClient.pollInterval) {
        self.session = session
        self.pollDelay = pollDelay
    }

    // MARK: - Initiate

    /// Initiates Login Flow v2 by requesting a poll token and login URL from the server.
    ///
    /// - Parameter serverURL: The normalized base URL (e.g. `https://cloud.example.com`).
    /// - Returns: A `LoginFlowSession` containing the poll token and browser login URL.
    func initiate(serverURL: String) async throws -> LoginFlowSession {
        guard !serverURL.isEmpty, let url = URL(string: "\(serverURL)/index.php/login/v2") else {
            throw LoginFlowError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.applyYourPodsUserAgent()
        request.setValue("true", forHTTPHeaderField: "OCS-APIREQUEST")

        let (data, response) = try await session.data(for: request)

        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw LoginFlowError.serverRejected
        }

        let decoded = try JSONDecoder().decode(InitiateResponse.self, from: data)

        guard let pollURL = URL(string: decoded.poll.endpoint),
              let loginURL = URL(string: decoded.login) else {
            throw LoginFlowError.invalidResponse
        }

        // Both URLs come from the server. Only a web URL may reach the browser sheet or the poll request:
        // a `javascript:` or `file:` login URL must never be handed to the web authentication session.
        let webSchemes: Set<String> = ["http", "https"]
        guard let pollScheme = pollURL.scheme?.lowercased(), webSchemes.contains(pollScheme),
              let loginScheme = loginURL.scheme?.lowercased(), webSchemes.contains(loginScheme) else {
            logger.error("Login Flow initiate refused: non-web URL scheme (poll: \(pollURL.scheme ?? "none", privacy: .public), login: \(loginURL.scheme ?? "none", privacy: .public))")
            throw LoginFlowError.invalidResponse
        }

        return LoginFlowSession(
            pollToken: decoded.poll.token,
            pollEndpoint: pollURL,
            loginURL: loginURL
        )
    }

    // MARK: - Poll

    /// Polls the Login Flow endpoint until the user grants access or the token expires.
    ///
    /// - Parameter session: The session from `initiate()`.
    /// - Returns: The `LoginFlowResult` containing server URL, login name, and app password.
    func poll(session pollSession: LoginFlowSession) async throws -> LoginFlowResult {
        let deadline = Date().addingTimeInterval(Self.tokenTimeout)

        while Date() < deadline {
            try Task.checkCancellation()

            var request = URLRequest(url: pollSession.pollEndpoint)
            request.httpMethod = "POST"
            request.applyYourPodsUserAgent()
            request.setValue("true", forHTTPHeaderField: "OCS-APIREQUEST")
            request.setValue(
                "application/x-www-form-urlencoded",
                forHTTPHeaderField: "Content-Type"
            )
            request.httpBody = "token=\(pollSession.pollToken)".data(using: .utf8)

            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch let error as URLError where Self.transientPollErrors.contains(error.code) {
                // One dropped connection must not end a sign-in the user may still be completing in the
                // browser: wait and poll again until the token's deadline. A permanent failure (an untrusted
                // certificate, an unknown host, a bad URL) and cancellation end the poll at once.
                logger.warning("Login Flow poll failed (URLError \(error.code.rawValue, privacy: .public)); polling again")
                try await Task.sleep(for: pollDelay)
                continue
            }

            if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                let result = try JSONDecoder().decode(PollResponse.self, from: data)
                // Normalize: strip trailing slashes to prevent double-slash
                // URLs in gPodder API path construction.
                var normalizedServer = result.server
                while normalizedServer.hasSuffix("/") {
                    normalizedServer = String(normalizedServer.dropLast())
                }

                return LoginFlowResult(
                    server: normalizedServer,
                    loginName: result.loginName,
                    appPassword: result.appPassword
                )
            }

            // 404 = user hasn't granted access yet — keep polling
            try await Task.sleep(for: pollDelay)
        }

        throw LoginFlowError.timeout
    }

    // MARK: - Codable Response Types

    struct InitiateResponse: Codable {
        let poll: PollInfo
        let login: String

        struct PollInfo: Codable {
            let token: String
            let endpoint: String
        }
    }

    struct PollResponse: Codable {
        let server: String
        let loginName: String
        let appPassword: String
    }
}

// MARK: - Errors

/// Errors from the Nextcloud Login Flow v2 protocol.
enum LoginFlowError: Error, LocalizedError {
    case invalidURL
    case serverRejected
    case invalidResponse
    case timeout

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return SyncErrorCopy.invalidServerURL
        case .serverRejected:
            return NetworkErrorCopy.loginFlowServerRejected
        case .invalidResponse:
            return NetworkErrorCopy.loginFlowInvalidResponse
        case .timeout:
            return NetworkErrorCopy.loginFlowTimeout
        }
    }
}
