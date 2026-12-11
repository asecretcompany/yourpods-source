import XCTest
@testable import YourPods

/// A sign-in token that cannot be had is a Pro client error like any other.
///
/// `buildRequest` used to await `getValidToken()` outside the error translation, so a revoked
/// account surfaced as a raw `AuthProviderError.networkError`: never `.unauthorized`, so the
/// server half of the cycle kept running every doomed step, and the banner read "Network error".
final class YourPodsProClientAuthTokenTests: XCTestCase {

    // Concurrency-safety: `error` is an immutable `let` set in `init`; nothing mutates it.
    private final class ThrowingAuth: AuthProvider, @unchecked Sendable {
        let error: Error
        init(_ error: Error) { self.error = error }
        var isAuthenticated: Bool { true }
        var currentUserEmail: String? { nil }
        func signIn(email: String, password: String) async throws -> String { "tok" }
        func createUser(email: String, password: String) async throws -> String { "tok" }
        func getValidToken() async throws -> String { throw error }
        func signOut() async {}
    }

    func test_tokenFailures_surfaceAsYourPodsProErrors_table() async {
        let offline = URLError(.notConnectedToInternet)
        let wrapped = NSError(domain: "FIRAuthErrorDomain", code: 17020, userInfo: [NSUnderlyingErrorKey: offline])
        let offlineError = YourPodsProError.connectionFailed(host: "api.yourpods.app", reason: SyncErrorCopy.reasonOffline)
        let cases: [(name: String, thrown: Error, expected: YourPodsProError)] = [
            ("signed out or revoked", AuthProviderError.notAuthenticated, .unauthorized),
            ("offline", AuthProviderError.networkError(underlying: offline), offlineError),
            ("Firebase networkError wrapping offline", AuthProviderError.networkError(underlying: wrapped), offlineError),
        ]
        for c in cases {
            let client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: ThrowingAuth(c.thrown),
                                           session: URLSession(configuration: .ephemeral))
            do { _ = try await client.getQueueWithVersion(); XCTFail("\(c.name): expected a throw") }
            catch { XCTAssertEqual(error as? YourPodsProError, c.expected, c.name) }
        }
    }
}

// MARK: - A 401 is retried once with a forced refresh

/// Records every request the client sends and answers with a scripted status sequence.
private final class SequenceProtocol: URLProtocol {
    struct Seen: Equatable { let url: String; let method: String; let body: Data; let authorization: String? }
    nonisolated(unsafe) static var statuses: [Int] = []
    nonisolated(unsafe) static var seen: [Seen] = []
    static var authorizations: [String?] { seen.map(\.authorization) }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                body.append(buffer, count: read)
            }
        }
        Self.seen.append(Seen(url: request.url?.absoluteString ?? "", method: request.httpMethod ?? "",
                              body: body, authorization: request.value(forHTTPHeaderField: "Authorization")))
        let status = Self.statuses.isEmpty ? 200 : Self.statuses.removeFirst()
        // swiftlint:disable:next force_unwrapping
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"queue":[],"version":1}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

// Concurrency-safety: `forcedCalls` is only touched under `lock`; `forcedFailure` is an immutable `let`.
private final class RefreshingAuth: AuthProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var forcedCalls = 0
    private let forcedFailure: Error?
    init(forcedFailure: Error? = nil) { self.forcedFailure = forcedFailure }
    var forced: Int { lock.withLock { forcedCalls } }
    var isAuthenticated: Bool { true }
    var currentUserEmail: String? { nil }
    func signIn(email: String, password: String) async throws -> String { "cached" }
    func createUser(email: String, password: String) async throws -> String { "cached" }
    func getValidToken() async throws -> String { "cached" }
    func getValidToken(forcingRefresh: Bool) async throws -> String {
        guard forcingRefresh else { return "cached" }
        lock.withLock { forcedCalls += 1 }
        if let forcedFailure { throw forcedFailure }
        return "fresh"
    }
    func signOut() async {}
}

final class YourPodsProClientUnauthorizedRetryTests: XCTestCase {

    /// A transient refresh failure after a 401: systemic, and not the "Session expired" sentence.
    private static func isRefreshFailure(_ error: Error) -> Bool {
        guard case .sessionRefreshFailed = error as? YourPodsProError else { return false }
        return YourPodsProError.isSystemic(error) && (error as? YourPodsProError)?.userMessage != SyncErrorCopy.sessionExpired
    }

    private func makeClient(_ statuses: [Int], auth: RefreshingAuth) -> YourPodsProClient {
        SequenceProtocol.statuses = statuses
        SequenceProtocol.seen = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SequenceProtocol.self]
        return YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: auth,
                                 session: URLSession(configuration: config))
    }

    func test_a401_isRetriedOnce_withAForcedRefreshToken() async {
        let auth = RefreshingAuth()
        let client = makeClient([401, 200], auth: auth)
        do { _ = try await client.getQueueWithVersion() } catch { XCTFail("a refreshable 401 failed the pull: \(error)") }
        XCTAssertEqual(SequenceProtocol.authorizations, ["Bearer cached", "Bearer fresh"])
        XCTAssertEqual(auth.forced, 1)
    }

    func test_a401AfterTheForcedRefresh_isUnauthorized_andNotRetriedAgain() async {
        let auth = RefreshingAuth()
        let client = makeClient([401, 401], auth: auth)
        do { _ = try await client.getQueueWithVersion(); XCTFail("expected a throw") }
        catch { XCTAssertEqual(error as? YourPodsProError, .unauthorized) }
        XCTAssertEqual(SequenceProtocol.authorizations, ["Bearer cached", "Bearer fresh"])
        XCTAssertEqual(auth.forced, 1)
    }

    /// The resend is the same request: same URL (query included), method and body bytes; only the token differs.
    func test_theRetry_resendsTheIdenticalRequest_withOnlyANewToken() async throws {
        let auth = RefreshingAuth()
        let client = makeClient([401, 200], auth: auth)
        _ = try await client.syncGroups(profileName: "Home Phone",
                                        groups: [ProGroup(id: "g1", name: "News", sortOrder: 0, iconName: nil, colorHex: nil)],
                                        baseVersion: 7, allowEmpty: false)
        let seen = SequenceProtocol.seen
        XCTAssertEqual(seen.count, 2)
        guard seen.count == 2 else { return }
        XCTAssertTrue(seen[0].url.contains("?profileName="), seen[0].url)
        XCTAssertEqual(seen[1].url, seen[0].url)
        XCTAssertEqual(seen[1].method, "POST")
        XCTAssertEqual(seen[1].method, seen[0].method)
        XCTAssertFalse(seen[0].body.isEmpty)
        XCTAssertEqual(seen[1].body, seen[0].body)
        XCTAssertEqual(seen.map(\.authorization), ["Bearer cached", "Bearer fresh"])
    }

    /// The forced refresh's own failure is classified like any token failure, through every request path.
    func test_aFailedForcedRefresh_isClassifiedLikeAnyTokenFailure_table() async {
        let rows: [(name: String, failure: Error, ultra: Bool, check: (Error) -> Bool)] = [
            ("revoked, queue pull", AuthProviderError.notAuthenticated, false, { ($0 as? YourPodsProError) == .unauthorized }),
            ("revoked, ultra", AuthProviderError.notAuthenticated, true, { ($0 as? YourPodsProError) == .unauthorized }),
            ("cancelled, queue pull", CancellationError(), false, { $0 is CancellationError }),
            ("cancelled, ultra", CancellationError(), true, { $0 is CancellationError }),
            // After a server 401, a refresh that failed for a transient reason is systemic (the drain stops, entries
            // stay) but is not "Session expired": only a revoked session (rows above) or a second 401 is.
            ("offline refresh, queue pull", AuthProviderError.networkError(underlying: URLError(.notConnectedToInternet)),
             false, { Self.isRefreshFailure($0) }),
            ("offline refresh, ultra", AuthProviderError.networkError(underlying: URLError(.notConnectedToInternet)),
             true, { Self.isRefreshFailure($0) }),
            ("other refresh failure (throttled, keychain)", AuthProviderError.unknown(message: "too many requests"), false,
             { Self.isRefreshFailure($0) }),
            ("cancellation wrapped by Firebase", AuthProviderError.networkError(underlying: CancellationError()), false,
             { $0 is CancellationError }),
        ]
        for row in rows {
            let auth = RefreshingAuth(forcedFailure: row.failure)
            let client = makeClient([401, 200], auth: auth)
            do {
                if row.ultra { _ = try await client.ultraRequest(method: "GET", path: "/api/yourpods/ultra/topics") }
                else { _ = try await client.getQueueWithVersion() }
                XCTFail("\(row.name): expected a throw")
            } catch {
                XCTAssertTrue(row.check(error), "\(row.name): got \(error)")
            }
            XCTAssertEqual(auth.forced, 1, row.name)
            XCTAssertEqual(SequenceProtocol.seen.count, 1, "\(row.name): no resend without a fresh token")
        }
    }
}
