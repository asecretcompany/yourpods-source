// YourPodsTests/UltraPaymentRequiredWireTests.swift
import XCTest
@testable import YourPods

/// The three 402 shapes through a real `YourPodsProClient` over a `URLSession` that answers
/// from this file's own `MockURLProtocol`. `validateResponse(_:data:)` is private, so every case goes
/// through a route that reaches it: two existing Pro routes here, and the Ultra routes once the client
/// has them. One `Route` list drives every table, so classification cannot fork by route.
///
/// Fixture: `ultra-refusals.json`, the server's own.
@MainActor
final class UltraPaymentRequiredWireTests: XCTestCase {

    // MARK: - Mock URLProtocol

    /// The shape of `SyncConflictFetchWireTests`' mock, with a status code and a body per call instead of
    /// a fixed 200 (`ConflictStaleResolveTests` is the precedent for a status-carrying mock).
    private final class MockURLProtocol: URLProtocol {
        nonisolated(unsafe) static var status = 200
        nonisolated(unsafe) static var responseBody = Data()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let response = HTTPURLResponse(
                url: request.url!, statusCode: Self.status, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.responseBody)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private var client: YourPodsProClient!

    override func setUp() async throws {
        try await super.setUp()
        MockURLProtocol.status = 200
        MockURLProtocol.responseBody = Data()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        client = YourPodsProClient(
            baseUrl: "https://api.yourpods.app",
            authProvider: StubAuthProvider(),
            session: URLSession(configuration: config)
        )
    }

    override func tearDown() async throws {
        MockURLProtocol.status = 200
        MockURLProtocol.responseBody = Data()
        client = nil
        try await super.tearDown()
    }

    // MARK: - Routes and replay

    /// Two existing routes that reach `validateResponse(_:data:)` before they decode anything, and the
    /// first Ultra route, which reaches it through `ultraRequest`.
    private enum Route: CaseIterable, CustomStringConvertible {
        case profileSettings, syncConflicts, ultraCredits

        var description: String {
            switch self {
            case .profileSettings: return "GET /settings/profile"
            case .syncConflicts: return "GET /sync-conflicts"
            case .ultraCredits: return "GET /ultra/credits"
            }
        }

        func call(_ client: YourPodsProClient) async throws {
            switch self {
            case .profileSettings: _ = try await client.getProfileSettings(profileName: "default")
            case .syncConflicts: _ = try await client.getSyncConflicts()
            case .ultraCredits: _ = try await client.credits()
            }
        }
    }

    /// What a replayed answer arrived as, reduced to the facts the assertions compare.
    private enum Thrown: Equatable {
        case ultraRequired(requiredTier: String?)
        case ultraCreditsExhausted(balance: Double?, needed: Int?, refillAt: Date?)
        /// `hasInfo` is whether the 402 body decoded into a `PaymentRequiredInfo` at all.
        case subscriptionRequired(hasInfo: Bool, requiredTier: String?)
        case httpError(Int)
        case serverError(Int)
        /// An Ultra route's `{error, reason}` refusal (`UltraRefusal`). Only the Ultra routes throw it.
        case ultraRefusal(status: Int, reason: String)
        case returned
        case other(String)
    }

    private func send(_ route: Route, status: Int, body: Data) async -> Error? {
        MockURLProtocol.status = status
        MockURLProtocol.responseBody = body
        do {
            try await route.call(client)
            return nil
        } catch {
            return error
        }
    }

    private func replay(_ route: Route, status: Int, body: Data) async -> Thrown {
        guard let error = await send(route, status: status, body: body) else { return .returned }
        if let refusal = error as? UltraRefusal { return .ultraRefusal(status: refusal.status, reason: refusal.reason) }
        guard let proError = error as? YourPodsProError else { return .other(String(describing: error)) }
        switch proError {
        case .ultraRequired(let info):
            return .ultraRequired(requiredTier: info.requiredTier)
        case .ultraCreditsExhausted(let refusal):
            return .ultraCreditsExhausted(balance: refusal.balance, needed: refusal.needed, refillAt: refusal.refillAt)
        case .subscriptionRequired(let info):
            return .subscriptionRequired(hasInfo: info != nil, requiredTier: info?.requiredTier)
        case .httpError(let code):
            return .httpError(code)
        case .serverError(let code):
            return .serverError(code)
        default:
            return .other(String(describing: proError))
        }
    }

    /// One entry of the vendored `ultra-refusals.json`: its status, and its body re-serialised.
    private func refusal(_ name: String) throws -> (status: Int, body: Data) {
        let all = try XCTUnwrap(UltraFixtures.object("ultra-refusals")["refusals"] as? [String: [String: Any]])
        let entry = try XCTUnwrap(all[name], "ultra-refusals.json has no '\(name)' entry")
        let status = try XCTUnwrap(entry["status"] as? Int)
        let body = try JSONSerialization.data(withJSONObject: try XCTUnwrap(entry["body"]))
        return (status, body)
    }

    private static func info(requiredTier: String? = nil, balance: Double? = nil, needed: Double? = nil,
                             refillAt: String? = nil) -> PaymentRequiredInfo {
        PaymentRequiredInfo(action: nil, accountTier: nil, requiredTier: requiredTier, upgradeUrl: nil,
                            allowedEndpoints: nil, reason: nil, balance: balance, needed: needed, refillAt: refillAt)
    }

    /// 2026-11-01T09:00:00Z: the `refillAt` of the fixture's allowance refusal.
    private static let refillAt = Date(timeIntervalSince1970: 1_793_523_600)

    // MARK: - Every refusal of the fixture, on every route

    func test_everyRefusalInTheFixture_isClassifiedTheSameWayOnEveryRoute() async throws {
        let expected: [String: Thrown] = [
            "ultra_required": .ultraRequired(requiredTier: "ultra"),
            "credits_exhausted": .ultraCreditsExhausted(balance: 12, needed: 66, refillAt: Self.refillAt),
            // Not 402s: classified exactly as before this change. (The Ultra routes turn these into
            // `UltraRefusal` in `ultraRequest`; the existing routes do not.)
            "private_feed": .httpError(422), "blocked": .httpError(422), "unsupported_language": .httpError(422),
            "no_guid": .httpError(422), "not_in_feed": .httpError(422), "too_large": .httpError(422),
            "follow_limit": .httpError(422),
            "feed_unreachable": .serverError(502),
            "not_unlocked": .httpError(404),
            // The four ratings refusals: on the existing routes `validateResponse` classifies their statuses as before.
            "feedback_invalid": .httpError(400), "comment_too_long": .httpError(400),
            "ratings_closed": .other(String(describing: YourPodsProError.forbidden)),
            "stale_generation": .other(String(describing: YourPodsProError.conflict)),
        ]
        let entries = try XCTUnwrap(UltraFixtures.object("ultra-refusals")["refusals"] as? [String: Any])
        XCTAssertEqual(Set(entries.keys), Set(expected.keys),
                       "ultra-refusals.json and this table list different refusals: a re-vendor added or removed one")
        for (name, want) in expected.sorted(by: { $0.key < $1.key }) {
            let (status, body) = try refusal(name)
            for route in Route.allCases {
                let got = await replay(route, status: status, body: body)
                // On an Ultra route `ultraRequest` turns a non-402 refusal into `UltraRefusal` (its status and
                // its reason word, which is the fixture's key); the existing routes keep their `httpError`.
                let wanted: Thrown = route == .ultraCredits && status != 402
                    ? .ultraRefusal(status: status, reason: name) : want
                XCTAssertEqual(got, wanted, "\(name) on \(route)")
            }
        }
    }

    func test_theUltraGateRefusal_carriesItsWholeBody() async throws {
        let (status, body) = try refusal("ultra_required")
        let error = await send(.profileSettings, status: status, body: body)
        guard case .ultraRequired(let info)? = error as? YourPodsProError else {
            return XCTFail("expected .ultraRequired, got \(String(describing: error))")
        }
        XCTAssertEqual(info.action, "subscribe")
        XCTAssertEqual(info.accountTier, "pro")
        XCTAssertEqual(info.requiredTier, "ultra")
        XCTAssertEqual(info.upgradeUrl, "https://account.yourpods.app/upgrade")
        XCTAssertEqual(info.allowedEndpoints, ["/api/yourpods/subscriptions/*", "/api/yourpods/playback/*"])
        XCTAssertNil(info.reason)
        XCTAssertNil(info.balance)
        XCTAssertNil(info.needed)
        XCTAssertNil(info.refillAt)
    }

    func test_theNewCases_areNotWhatTheFourteenProReadersCatch() async throws {
        for name in ["ultra_required", "credits_exhausted"] {
            let (status, body) = try refusal(name)
            for route in Route.allCases {
                let sent = await send(route, status: status, body: body)
                let error = try XCTUnwrap(sent as? YourPodsProError, "\(name) on \(route)")
                XCTAssertFalse(error.isSubscriptionRequired,
                               "\(name) on \(route): the 14 `isSubscriptionRequired` readers would record a Pro verdict for it")
                XCTAssertNil(error.paymentRequiredInfo, "\(name) on \(route)")
            }
        }
        // The Pro-shaped 402 is unchanged.
        let pro = Data(#"{"action":"subscribe","accountTier":"sync","requiredTier":"pro"}"#.utf8)
        let sent = await send(.syncConflicts, status: 402, body: pro)
        let error = try XCTUnwrap(sent as? YourPodsProError)
        XCTAssertTrue(error.isSubscriptionRequired)
        XCTAssertEqual(error.paymentRequiredInfo?.requiredTier, "pro")
    }

    // MARK: - Other 402 bodies

    func test_402Bodies_areClassifiedByTheOneDecodeOfSpec2_2() async {
        let paywall: Thrown = .subscriptionRequired(hasInfo: true, requiredTier: nil)
        let noBody: Thrown = .subscriptionRequired(hasInfo: false, requiredTier: nil)
        let allowance: Thrown = .ultraCreditsExhausted(balance: 3, needed: 9, refillAt: nil)
        let noFigures: Thrown = .ultraCreditsExhausted(balance: nil, needed: nil, refillAt: nil)
        let rows: [(label: String, body: String, expected: Thrown)] = [
            // Unchanged: everything that is not an Ultra shape stays the Pro paywall.
            ("the Pro paywall",
             #"{"error":"payment required","action":"subscribe","accountTier":"sync","requiredTier":"pro","upgradeUrl":"https://account.yourpods.app/upgrade"}"#,
             .subscriptionRequired(hasInfo: true, requiredTier: "pro")),
            ("a future tier paywall", #"{"action":"subscribe","requiredTier":"future_tier"}"#,
             .subscriptionRequired(hasInfo: true, requiredTier: "future_tier")),
            ("a plain 402 with no tier", #"{"error":"payment required"}"#, paywall),
            ("an unknown reason without a tier", #"{"error":"x","reason":"something_else"}"#, paywall),
            ("the tier word is compared exactly", #"{"requiredTier":"Ultra"}"#,
             .subscriptionRequired(hasInfo: true, requiredTier: "Ultra")),
            ("a body that is not JSON", "<html><body>Payment Required</body></html>", noBody),
            ("an empty body", "", noBody),
            ("a JSON array", "[]", noBody),
            ("a JSON string", #""credits_exhausted""#, noBody),
            // The Ultra gate: requiredTier "ultra", whatever else the body carries.
            ("the Ultra gate with an unknown reason", #"{"requiredTier":"ultra","reason":"something_else"}"#,
             .ultraRequired(requiredTier: "ultra")),
            // The allowance refusal wins over any requiredTier.
            ("an allowance refusal that also names the Pro tier",
             #"{"reason":"credits_exhausted","requiredTier":"pro","balance":3,"needed":9}"#, allowance),
            ("an allowance refusal that also names the Ultra tier",
             #"{"reason":"credits_exhausted","requiredTier":"ultra","balance":3,"needed":9}"#, allowance),
            ("an allowance refusal with every figure null",
             #"{"reason":"credits_exhausted","balance":null,"needed":null,"refillAt":null}"#, noFigures),
            ("an allowance refusal with no figures", #"{"reason":"credits_exhausted"}"#, noFigures),
            // Hostile figures: never a trap, never a paywall.
            ("needed far beyond Int", #"{"reason":"credits_exhausted","balance":12,"needed":1e300}"#,
             .ultraCreditsExhausted(balance: 12, needed: nil, refillAt: nil)),
            ("needed negative", #"{"reason":"credits_exhausted","balance":12,"needed":-5}"#,
             .ultraCreditsExhausted(balance: 12, needed: nil, refillAt: nil)),
            ("needed with a fraction is rounded up", #"{"reason":"credits_exhausted","balance":12,"needed":65.2}"#,
             .ultraCreditsExhausted(balance: 12, needed: 66, refillAt: nil)),
        ]
        for row in rows {
            for route in Route.allCases {
                let got = await replay(route, status: 402, body: Data(row.body.utf8))
                XCTAssertEqual(got, row.expected, "\(row.label) on \(route)")
            }
        }
    }

    // MARK: - Beyond the contract: malformed allowance figures

    /// `PaymentRequiredInfo`'s four allowance fields decode leniently: a wrong-typed or overflowing value
    /// reads as nil instead of failing the whole body. Otherwise a malformed allowance refusal reaches the
    /// Ultra store as `.subscriptionRequired(nil)`, which records a Pro verdict and disables Ultra.
    func test_malformedAllowanceFields_neverBecomeAPaywall() async {
        let rows: [(label: String, body: String, expected: Thrown)] = [
            ("needed is a string", #"{"reason":"credits_exhausted","balance":12,"needed":"66"}"#,
             .ultraCreditsExhausted(balance: 12, needed: nil, refillAt: nil)),
            ("balance is a string", #"{"reason":"credits_exhausted","balance":"12","needed":66}"#,
             .ultraCreditsExhausted(balance: nil, needed: 66, refillAt: nil)),
            ("balance is an object", #"{"reason":"credits_exhausted","balance":{"a":1},"needed":66}"#,
             .ultraCreditsExhausted(balance: nil, needed: 66, refillAt: nil)),
            ("needed overflows a Double", #"{"reason":"credits_exhausted","balance":12,"needed":1e999}"#,
             .ultraCreditsExhausted(balance: 12, needed: nil, refillAt: nil)),
            ("refillAt is a number", #"{"reason":"credits_exhausted","balance":12,"needed":66,"refillAt":5}"#,
             .ultraCreditsExhausted(balance: 12, needed: 66, refillAt: nil)),
            ("refillAt is not a date", #"{"reason":"credits_exhausted","balance":12,"needed":66,"refillAt":"soon"}"#,
             .ultraCreditsExhausted(balance: 12, needed: 66, refillAt: nil)),
            ("reason is a number beside the Ultra gate", #"{"reason":5,"requiredTier":"ultra"}"#,
             .ultraRequired(requiredTier: "ultra")),
        ]
        for row in rows {
            for route in Route.allCases {
                let got = await replay(route, status: 402, body: Data(row.body.utf8))
                XCTAssertEqual(got, row.expected, "\(row.label) on \(route)")
            }
        }
    }

    // MARK: - The enum's compile-forced arms

    func test_equality_ignoresPayloads_andKeepsTheThreeCasesApart() {
        let a = Self.info(requiredTier: "ultra"), b = Self.info(requiredTier: "other")
        let r1 = UltraCreditsRefusal(balance: 1, needed: 2, refillAt: nil)
        let r2 = UltraCreditsRefusal(balance: 9, needed: 8, refillAt: Date(timeIntervalSince1970: 1))
        let rows: [(label: String, lhs: YourPodsProError, rhs: YourPodsProError, equal: Bool)] = [
            ("the Ultra gate ignores its payload", .ultraRequired(a), .ultraRequired(b), true),
            ("the allowance refusal ignores its payload", .ultraCreditsExhausted(r1), .ultraCreditsExhausted(r2), true),
            ("the Ultra gate is not the Pro paywall", .ultraRequired(a), .subscriptionRequired(a), false),
            ("the allowance refusal is not the Pro paywall", .ultraCreditsExhausted(r1), .subscriptionRequired(nil), false),
            ("the two new cases differ", .ultraRequired(a), .ultraCreditsExhausted(r1), false),
            ("the Ultra gate is not an existing case", .ultraRequired(a), .conflictStale, false),
            ("the allowance refusal is not an existing case", .ultraCreditsExhausted(r1), .httpError(402), false),
        ]
        for row in rows {
            XCTAssertEqual(row.lhs == row.rhs, row.equal, row.label)
        }
    }

    func test_userMessage_ofTheNewCases_isTheirOwnSentence() {
        let rows: [(error: YourPodsProError, sentence: String)] = [
            (.ultraRequired(Self.info(requiredTier: "ultra")), "YourPods Ultra isn't active on this account."),
            (.ultraCreditsExhausted(UltraCreditsRefusal(balance: 12, needed: 66, refillAt: nil)),
             "Not enough of your Ultra allowance is left for this episode."),
        ]
        for row in rows {
            XCTAssertEqual(row.error.userMessage, row.sentence)
            XCTAssertEqual(row.error.errorDescription, row.sentence)
            XCTAssertNotEqual(row.error.userMessage, YourPodsProError.subscriptionRequired(nil).userMessage,
                              "neither new case may read as the Pro paywall sentence")
        }
        XCTAssertEqual(SyncErrorCopy.ultraRequired, rows[0].sentence)
        XCTAssertEqual(SyncErrorCopy.ultraAllowance, rows[1].sentence)
    }



    // MARK: - UltraCreditsRefusal

    func test_creditsRefusal_roundsNeededUp_andNeverTraps() {
        let rows: [(needed: Double?, expected: Int?)] = [
            (66, 66), (65.2, 66), (0.2, 1), (0, 0), (nil, nil),
            (-5, nil), (-0.5, nil), (-.infinity, nil), (.infinity, nil), (.nan, nil),
            (1e300, nil), (1e15, nil), (999_999_999_999_999.5, nil),
            (999_999_999_999_999, 999_999_999_999_999),
        ]
        for row in rows {
            let refusal = UltraCreditsRefusal(Self.info(balance: 12, needed: row.needed))
            XCTAssertEqual(refusal.needed, row.expected, "needed \(String(describing: row.needed))")
        }
    }

    func test_creditsRefusal_carriesBalanceAndParsesRefillAt() {
        XCTAssertEqual(
            UltraCreditsRefusal(Self.info(balance: 12.5, needed: 66, refillAt: "2026-11-01T09:00:00Z")),
            UltraCreditsRefusal(balance: 12.5, needed: 66, refillAt: Self.refillAt))
        XCTAssertEqual(
            UltraCreditsRefusal(Self.info(balance: nil, needed: nil, refillAt: "soon")),
            UltraCreditsRefusal(balance: nil, needed: nil, refillAt: nil))
    }

    // MARK: - UltraTime

    func test_ultraTime_acceptsBothRFC3339Forms_andNothingElse() {
        let rows: [(raw: String?, epoch: TimeInterval?)] = [
            ("2026-11-01T09:00:00Z", 1_793_523_600),
            ("2026-11-01T09:00:00.250Z", 1_793_523_600.25),
            ("2026-11-01T09:00:00.512Z", 1_793_523_600.512),
            ("2026-11-01T10:00:00+01:00", 1_793_523_600),
            ("2026-11-01T09:00:00.250+00:00", 1_793_523_600.25),
            ("2026-11-01T09:00:00", nil),      // no zone designator: not an Ultra wire form
            ("2026-11-01", nil),
            ("soon", nil), ("   ", nil), ("", nil), (nil, nil),
        ]
        for row in rows {
            let parsed = UltraTime.parse(row.raw)
            if let epoch = row.epoch {
                XCTAssertEqual(parsed?.timeIntervalSince1970 ?? .nan, epoch, accuracy: 0.0005, "\(row.raw ?? "nil")")
            } else {
                XCTAssertNil(parsed, "\(row.raw ?? "nil")")
            }
        }
    }
}
