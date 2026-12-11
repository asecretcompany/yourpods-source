import XCTest
@testable import YourPods

/// The single 402 arm in `YourPodsProClient.validateResponse`, driven through the REAL
/// client over a stub `URLProtocol`. `GET /api/yourpods/queue` is a Pro route that reaches
/// the same 402 handling used by the retired curated-playlist reads.
/// No assertions inside the stub (`ProWireCasingAuditTests` bans them): it records, the
/// test body asserts.
@MainActor
final class PaymentRequiredWireTests: XCTestCase {

    private final class StubProtocol: URLProtocol {
        nonisolated(unsafe) static var status = 200
        nonisolated(unsafe) static var responseBody = Data("{}".utf8)
        nonisolated(unsafe) static var requestedPaths: [String] = []

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            Self.requestedPaths.append(request.url?.path ?? "")
            let response = HTTPURLResponse(url: request.url!, statusCode: Self.status,
                                           httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.responseBody)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private final class StubAuth: AuthProvider, @unchecked Sendable {
        var isAuthenticated: Bool { true }
        var currentUserEmail: String? { "t@example.com" }
        func signIn(email: String, password: String) async throws -> String { "tok" }
        func createUser(email: String, password: String) async throws -> String { "tok" }
        func getValidToken() async throws -> String { "tok" }
        func signOut() async {}
    }

    private var client: YourPodsProClient!

    override func setUp() async throws {
        try await super.setUp()
        StubProtocol.status = 200
        StubProtocol.responseBody = Data("{}".utf8)
        StubProtocol.requestedPaths = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: StubAuth(),
                                   session: URLSession(configuration: config))
    }

    override func tearDown() async throws {
        StubProtocol.requestedPaths = []
        client = nil
        try await super.tearDown()
    }

    /// Table: what a 402 body decodes into. A body that is not the enriched shape still
    /// throws `.subscriptionRequired`, with `nil` info, never a decode error.
    func test_402_decodesPaymentRequiredInfo_orNil() async {
        let cases: [(body: String, expected: PaymentRequiredInfo?, note: String)] = [
            (#"""
             {"error":"pro tier required","action":"subscribe","accountTier":"sync",
              "requiredTier":"pro","upgradeUrl":"https://account.yourpods.app/upgrade",
              "allowedEndpoints":["/api/yourpods/settings"]}
             """#,
             PaymentRequiredInfo(action: "subscribe", accountTier: "sync", requiredTier: "pro",
                                 upgradeUrl: "https://account.yourpods.app/upgrade",
                                 allowedEndpoints: ["/api/yourpods/settings"], reason: nil, balance: nil, needed: nil, refillAt: nil),
             "the enriched body: all five fields"),
            (#"{"accountTier":"sync"}"#,
             PaymentRequiredInfo(action: nil, accountTier: "sync", requiredTier: nil, upgradeUrl: nil,
                                 allowedEndpoints: nil, reason: nil, balance: nil, needed: nil, refillAt: nil),
             "a partial body: the fields it has"),
            ("not json", nil, "a malformed body: nil info, still a 402"),
        ]

        for c in cases {
            StubProtocol.status = 402
            StubProtocol.responseBody = Data(c.body.utf8)
            do {
                _ = try await client.getQueue()
                XCTFail("a 402 must throw (\(c.note))")
            } catch let error as YourPodsProError {
                XCTAssertTrue(error.isSubscriptionRequired, "\(c.note): \(error)")
                XCTAssertEqual(error.paymentRequiredInfo, c.expected, c.note)
            } catch {
                XCTFail("\(c.note): unexpected error \(error)")
            }
        }
        XCTAssertEqual(StubProtocol.requestedPaths.count, cases.count, "every case reached the stub")
    }
}
