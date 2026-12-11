import XCTest
import SwiftData
@testable import YourPods

/// A 403 `{"error":"account pending", ...}` from our server means this YourPods account's sync is
/// locked. It used to land in `.forbidden` with the body discarded, so a locked
/// account failed every sync with a "subscription may have lapsed" banner and never paused.
///
/// The server's body is fixed (`RequireSync`, confirmed with the server session 2026-10-06). The
/// client keys on `error` only: `hint` is prose for logs and changes without notice.
@MainActor
final class AccountPendingResponseTests: XCTestCase {

    // MARK: - Mock URLProtocol

    private final class MockURLProtocol: URLProtocol {
        // Concurrency-safety: written on the main actor in setUp/tearDown and in the test body before
        // the request starts; read by URLSession's loading thread only while that request is in
        // flight. Tests in this class run serially.
        nonisolated(unsafe) static var statusCode = 200
        nonisolated(unsafe) static var responseBody = Data()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let response = HTTPURLResponse(
                url: request.url!, statusCode: Self.statusCode, httpVersion: nil, headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.responseBody)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private var session: URLSession!
    private var client: YourPodsProClient!

    override func setUp() async throws {
        try await super.setUp()
        MockURLProtocol.statusCode = 200
        MockURLProtocol.responseBody = Data()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        session = URLSession(configuration: config)
        client = YourPodsProClient(
            baseUrl: "https://api.yourpods.app",
            authProvider: StubAuthProvider(),
            session: session
        )
    }

    override func tearDown() async throws {
        MockURLProtocol.statusCode = 200
        MockURLProtocol.responseBody = Data()
        session = nil
        client = nil
        try await super.tearDown()
    }

    // MARK: - The wire: 403 bodies

    /// `validateSession()` goes through `performPOST` → `validateResponse(_:data:)`, the one place
    /// every Pro route classifies its status code.
    func test_403_table() async throws {
        let cases: [(body: String, expected: YourPodsProError)] = [
            (#"{"error":"account pending","action":"subscribe","hint":"Buy the Sync Unlock"}"#, .accountLocked),
            // Keyed on `error` alone: a different `hint` changes nothing, and an absent one is fine.
            (#"{"error":"account pending"}"#, .accountLocked),
            // EDGE: every other 403 stays the old "not authorized" answer.
            (#"{"error":"forbidden"}"#, .forbidden),
            (#"{"hint":"account pending"}"#, .forbidden),
            (#"{"error":null}"#, .forbidden),
            ("", .forbidden),
            ("not json", .forbidden),
        ]
        for c in cases {
            MockURLProtocol.statusCode = 403
            MockURLProtocol.responseBody = Data(c.body.utf8)
            do {
                _ = try await client.validateSession()
                XCTFail("expected a throw for body \(c.body)")
            } catch let error as YourPodsProError {
                XCTAssertEqual(error, c.expected, "body \(c.body)")
            }
        }
    }

    /// The route the Pro sync reads first (`syncSubscriptions` → `pullSubscriptionChanges` →
    /// `performGET`) classifies the same body the same way.
    func test_403_onTheSubscriptionPull_isAccountLocked() async throws {
        MockURLProtocol.statusCode = 403
        MockURLProtocol.responseBody = Data(#"{"error":"account pending","action":"subscribe","hint":"x"}"#.utf8)
        do {
            _ = try await client.pullSubscriptionChanges(deviceId: "d", since: 0)
            XCTFail("expected a throw")
        } catch let error as YourPodsProError {
            XCTAssertEqual(error, .accountLocked)
        }
    }

    /// EDGE: only a 403 can mean "account pending". The same body on another status keeps that
    /// status's own meaning.
    func test_theAccountPendingBody_onOtherStatuses_keepsTheirMeaning() async throws {
        let cases: [(status: Int, expected: YourPodsProError)] = [
            (401, .unauthorized),
            (500, .serverError(500)),
        ]
        for c in cases {
            MockURLProtocol.statusCode = c.status
            MockURLProtocol.responseBody = Data(#"{"error":"account pending"}"#.utf8)
            do {
                _ = try await client.validateSession()
                XCTFail("expected a throw for status \(c.status)")
            } catch let error as YourPodsProError {
                XCTAssertEqual(error, c.expected, "status \(c.status)")
            }
        }
    }

    // MARK: - One boundary reports the lock (gap5-1)

    /// Counts calls from the client's actor.
    private final class ReportCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func bump() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    /// Every route a sync writer uses, across the four verbs. Each is behind the server's `RequireSync`, so each
    /// answers a locked account the same 403, and each used to log it as an ordinary failure and retry.
    private static let routes: [(name: String, call: @Sendable (YourPodsProClient) async throws -> Void)] = [
        ("GET /queue", { _ = try await $0.getQueue() }),
        ("GET episode actions", { _ = try await $0.getEpisodeActions(since: 0) }),
        ("GET settings/profile", { _ = try await $0.getProfileSettings(profileName: "p") }),
        ("POST playback/sync", { _ = try await $0.syncPlayback(
            podcastUrl: "p", episodeUrl: "e", episodeGuid: "g", positionSec: 1, durationSec: 2, nowPlaying: false,
            completed: true, deviceId: "d", clientUpdatedAt: nil, baseVersion: nil, metadata: nil) }),
        ("POST episodes/hide", { try await $0.hideEpisodes([ProHideEpisodeRequest(episodeUrl: "e", podcastUrl: "p")]) }),
        ("POST episodes/unfavorite", { try await $0.unfavoriteEpisode(episodeUrl: "e") }),
        ("PATCH settings/profile", { try await $0.patchProfileSettings(profileName: "p", payload: ["k": .string("v")]) }),
        ("DELETE queue", { try await $0.deleteQueueItem(episodeUrl: "e") }),
    ]

    /// The lock is reported where responses are classified, once per refused request, not from the one call site
    /// (the subscription pull) that used to know about it.
    func test_theLockIsReportedAtTheResponseBoundary_whicheverRouteAnswers() async {
        for route in Self.routes {
            let reports = ReportCounter()
            client.accountLockHook.set { reports.bump() }
            MockURLProtocol.statusCode = 403
            MockURLProtocol.responseBody = Data(#"{"error":"account pending","action":"subscribe","hint":"x"}"#.utf8)
            do {
                try await route.call(client)
                XCTFail("\(route.name): expected a throw")
            } catch let error as YourPodsProError {
                XCTAssertEqual(error, .accountLocked, route.name)
            } catch {
                XCTFail("\(route.name): unexpected \(error)")
            }
            XCTAssertEqual(reports.count, 1, "\(route.name): the lock is reported once")
        }
    }

    /// EDGE: only the account-pending 403 is a lock. A 402 is Pro-required, another 403 is a plain refusal, and a
    /// 401 or a failing server say nothing about the account's tier.
    func test_otherRefusals_doNotReportALock() async {
        let cases: [(status: Int, body: String)] = [
            (402, #"{"error":"account pending"}"#),
            (403, #"{"error":"forbidden"}"#),
            (403, ""),
            (401, #"{"error":"account pending"}"#),
            (500, #"{"error":"account pending"}"#),
        ]
        for c in cases {
            let reports = ReportCounter()
            client.accountLockHook.set { reports.bump() }
            MockURLProtocol.statusCode = c.status
            MockURLProtocol.responseBody = Data(c.body.utf8)
            _ = try? await client.getQueue()
            XCTAssertEqual(reports.count, 0, "status \(c.status) body \(c.body)")
        }
    }

    /// Wired through the app's single entry point: a real client given to `PodcastManager.setSyncClient` tells the
    /// Sync Unlock gate about a lock answered on a route that is not the subscription pull.
    func test_aWiredClient_reportsTheLockToTheGate_fromAnyRoute() async throws {
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let manager = PodcastManager(modelContext: container.mainContext)
        let admission = LockCountingAdmission()
        manager.syncAdmission = admission
        manager.setSyncClient(client, deviceId: "test-device")
        MockURLProtocol.statusCode = 403
        MockURLProtocol.responseBody = Data(#"{"error":"account pending"}"#.utf8)

        _ = try? await client.getQueue()

        // The report hops to the main actor; poll for it rather than sleep.
        var polls = 0
        while admission.lockedReports == 0 && polls < 2000 { await Task.yield(); polls += 1 }
        XCTAssertEqual(admission.lockedReports, 1, "the gate was told the account is locked")
        _ = manager
    }

    /// EDGE: a client that has been unwired (a pause, a sign-out, a profile switch) can still have requests in
    /// flight, and a late "account pending" answer to one of them must not re-lock an account the user has since
    /// unlocked. The hook goes with the wiring.
    func test_anUnwiredClient_noLongerReportsTheLock() async throws {
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let manager = PodcastManager(modelContext: container.mainContext)
        let admission = LockCountingAdmission()
        manager.syncAdmission = admission
        manager.setSyncClient(client, deviceId: "test-device")
        manager.setSyncClient(nil, deviceId: "local")
        MockURLProtocol.statusCode = 403
        MockURLProtocol.responseBody = Data(#"{"error":"account pending"}"#.utf8)

        _ = try? await client.getQueue()

        for _ in 0..<500 { await Task.yield() }
        XCTAssertEqual(admission.lockedReports, 0, "the unwired client no longer speaks for the account")
        _ = manager
    }

    // MARK: - The error itself

    func test_accountLocked_readsTheLockedSentence_andIsNotTheOldNotAuthorizedOne() {
        XCTAssertEqual(YourPodsProError.accountLocked.errorDescription, SyncErrorCopy.accountLocked)
        XCTAssertFalse(SyncErrorCopy.accountLocked.isEmpty)
        XCTAssertNotEqual(SyncErrorCopy.accountLocked, SyncErrorCopy.notAuthorized)
    }

    /// EDGE: `==` falls through to `discriminant`, so the new case must be equal to itself and to
    /// nothing else.
    func test_accountLocked_equalsOnlyItself() {
        let others: [YourPodsProError] = [
            .invalidURL, .invalidResponse, .unauthorized, .forbidden, .subscriptionRequired(nil),
            .serverError(500), .httpError(400), .connectionFailed(host: "h", reason: "r"),
            .requestCancelled, .rateLimited(retryAfterSec: 10), .conflict, .conflictStale,
        ]
        XCTAssertEqual(YourPodsProError.accountLocked, .accountLocked)
        for other in others {
            XCTAssertNotEqual(YourPodsProError.accountLocked, other, "\(other)")
        }
    }
}

/// A `SyncAdmission` that only counts "the server says this account is locked" reports. Shared by
/// the three orchestrator test files that pin who may report one. `PodcastManager.syncAdmission` is
/// weak, so the test holds this strongly.
@MainActor
final class LockCountingAdmission: SyncAdmission {
    private(set) var lockedReports = 0
    func admits(_ client: any SyncClient) -> Bool { true }
    func serverReportedAccountLocked() { lockedReports += 1 }
}
