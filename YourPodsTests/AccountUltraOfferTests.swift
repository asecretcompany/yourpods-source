import XCTest
@testable import YourPods

/// `GET /account/ultra` as the app reads it: `AccountUltraOffer` and `YourPodsProClient.accountUltra()`.
///
/// The server's legacy fixture (`account-ultra-legacy-response.json`, vendored byte for byte from the server) is
/// what a server before the App Store change sends. The four fields this app reads that it does not carry
/// (`appStoreSalesOpen`, `appStoreSandboxOk`, `subscription.via`, `subscription.manageUrl`) are additive,
/// so an old server's body must decode with each of them nil. The decode is by hand: a missing or wrong-typed field is nil (false
/// for `cancelAtPeriodEnd`), and only a body that is not a JSON object throws. Every server fixture, the new fields included,
/// goes through the client and the offer policy in `AccountUltraFixtureTests`.
@MainActor
final class AccountUltraOfferTests: XCTestCase {

    // MARK: - Mock URLProtocol
    //
    // File-private copy of `TranslationsClientWireTests.MockURLProtocol` (its statics must not be shared across classes),
    // trimmed to what these cases use. URLSession hands a URLProtocol the body as `httpBodyStream`, never as `httpBody`.

    private final class MockURLProtocol: URLProtocol {
        struct Recorded {
            let method: String
            let url: URL
            let headers: [String: String]
        }

        struct Reply {
            var status = 200
            var headers: [String: String] = [:]
            var body = Data()
        }

        // Concurrency-safety: a test sets these before its call and reads them after it returns; the
        // URLProtocol loader thread touches them only in between, while the test is awaiting.
        nonisolated(unsafe) static var reply = Reply()
        // Concurrency-safety: as `reply`.
        nonisolated(unsafe) static var recorded: [Recorded] = []

        static func reset() {
            reply = Reply()
            recorded = []
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            Self.recorded.append(Recorded(method: request.httpMethod ?? "", url: url,
                                          headers: request.allHTTPHeaderFields ?? [:]))
            let reply = Self.reply
            guard let response = HTTPURLResponse(url: url, statusCode: reply.status,
                                                 httpVersion: nil, headerFields: reply.headers) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.body)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private var client: YourPodsProClient!

    override func setUp() async throws {
        try await super.setUp()
        MockURLProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        client = YourPodsProClient(
            baseUrl: "https://api.yourpods.app",
            authProvider: StubAuthProvider(),
            session: URLSession(configuration: config)
        )
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
        client = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func respond(_ status: Int = 200, headers: [String: String] = [:], text: String = "{}") {
        MockURLProtocol.reply = .init(status: status, headers: headers, body: Data(text.utf8))
    }

    private func decode(_ json: String) throws -> AccountUltraOffer {
        try JSONDecoder().decode(AccountUltraOffer.self, from: Data(json.utf8))
    }

    /// An instant written out here, never through `UltraTime`, so a wrong parser cannot agree with itself.
    private func instant(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Double = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let whole = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: 0))
        return (whole ?? .distantPast).addingTimeInterval(second)
    }

    // MARK: - The server's fixture

    func test_decodes_theLegacyFixture_withNoNewFields() throws {
        let offer = try JSONDecoder().decode(AccountUltraOffer.self, from: try ServerFixtures.data("account-ultra-legacy-response"))

        // The fields an old server has no answer for.
        XCTAssertNil(offer.appStoreSalesOpen)
        XCTAssertNil(offer.appStoreSandboxOk)
        XCTAssertNil(offer.subscription?.via)
        XCTAssertNil(offer.subscription?.manageUrl)
        // And the fields it does send, read, so an all-nil decode cannot pass.
        XCTAssertEqual(offer.proVia, "other")
        let subscription = try XCTUnwrap(offer.subscription, "the fixture's `subscription` object")
        XCTAssertEqual(subscription.status, "trialing")
        XCTAssertEqual(subscription.renewsAt, instant(2026, 10, 10, 12, 0))
        XCTAssertFalse(subscription.cancelAtPeriodEnd)
    }

    // MARK: - Decoding

    /// `appStoreSandboxProOk` is the server's Pro rule for a sandbox build, beside
    /// the Ultra one. Only a boolean is read; absent, null or another type is nil, which sells nothing. The Ultra flag never stands
    /// in for it.
    func test_decodes_theSandboxProFlag_onItsOwn() throws {
        let table: [(json: String, expected: Bool?)] = [
            (#"{"appStoreSandboxProOk":true}"#, true),
            (#"{"appStoreSandboxProOk":false}"#, false),
            (#"{}"#, nil),
            (#"{"appStoreSandboxProOk":null}"#, nil),
            (#"{"appStoreSandboxProOk":"true"}"#, nil),
            (#"{"appStoreSandboxProOk":1}"#, nil),
            (#"{"appStoreSandboxOk":true}"#, nil),
        ]
        for row in table {
            let offer = try JSONDecoder().decode(AccountUltraOffer.self, from: Data(row.json.utf8))
            XCTAssertEqual(offer.appStoreSandboxProOk, row.expected, row.json)
        }
    }

    func test_decode_table() throws {
        typealias Sub = AccountUltraOffer.Subscription
        let table: [(name: String, json: String, expected: AccountUltraOffer)] = [
            ("both flags true",
             #"{"appStoreSalesOpen":true,"appStoreSandboxOk":true}"#,
             AccountUltraOffer(appStoreSalesOpen: true, appStoreSandboxOk: true, proVia: nil, subscription: nil)),
            ("both flags false are kept, not nil",
             #"{"appStoreSalesOpen":false,"appStoreSandboxOk":false}"#,
             AccountUltraOffer(appStoreSalesOpen: false, appStoreSandboxOk: false, proVia: nil, subscription: nil)),
            ("flags as strings are nil",
             #"{"appStoreSalesOpen":"true","appStoreSandboxOk":"true"}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil, subscription: nil)),
            ("flags as numbers are nil",
             #"{"appStoreSalesOpen":1,"appStoreSandboxOk":0}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil, subscription: nil)),
            ("flags null are nil",
             #"{"appStoreSalesOpen":null,"appStoreSandboxOk":null}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil, subscription: nil)),
            ("an empty object",
             #"{}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil, subscription: nil)),
            ("proVia of a value this build does not know is kept",
             #"{"proVia":"banana"}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: "banana", subscription: nil)),
            ("proVia of the wrong type is nil",
             #"{"proVia":7}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil, subscription: nil)),
            ("subscription null is nil",
             #"{"subscription":null}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil, subscription: nil)),
            ("subscription of the wrong type is nil",
             #"{"subscription":"active"}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil, subscription: nil)),
            ("renewsAt without fractional seconds",
             #"{"subscription":{"renewsAt":"2026-12-19T10:00:00Z"}}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil,
                               subscription: Sub(status: nil, renewsAt: instant(2026, 12, 19, 10, 0),
                                                      cancelAtPeriodEnd: false, via: nil, manageUrl: nil))),
            ("renewsAt with fractional seconds",
             #"{"subscription":{"renewsAt":"2026-12-19T10:00:00.123Z"}}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil,
                               subscription: Sub(status: nil, renewsAt: instant(2026, 12, 19, 10, 0, 0.123),
                                                      cancelAtPeriodEnd: false, via: nil, manageUrl: nil))),
            ("renewsAt empty is nil",
             #"{"subscription":{"renewsAt":""}}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil,
                               subscription: Sub(status: nil, renewsAt: nil, cancelAtPeriodEnd: false, via: nil, manageUrl: nil))),
            ("renewsAt that is not a time is nil",
             #"{"subscription":{"renewsAt":"soon"}}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil,
                               subscription: Sub(status: nil, renewsAt: nil, cancelAtPeriodEnd: false, via: nil, manageUrl: nil))),
            ("renewsAt null is nil",
             #"{"subscription":{"renewsAt":null}}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil,
                               subscription: Sub(status: nil, renewsAt: nil, cancelAtPeriodEnd: false, via: nil, manageUrl: nil))),
            ("manageUrl of Apple's subscriptions page",
             #"{"subscription":{"manageUrl":"https://apps.apple.com/account/subscriptions"}}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil,
                               subscription: Sub(status: nil, renewsAt: nil, cancelAtPeriodEnd: false, via: nil,
                                                      manageUrl: URL(string: "https://apps.apple.com/account/subscriptions")))),
            ("manageUrl empty is nil",
             #"{"subscription":{"manageUrl":""}}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil,
                               subscription: Sub(status: nil, renewsAt: nil, cancelAtPeriodEnd: false, via: nil, manageUrl: nil))),
            // The link opens in the browser from the Settings pane, so only an https link with a host is kept.
            ("manageUrl over plain http is nil",
             #"{"subscription":{"manageUrl":"http://account.yourpods.app/"}}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil,
                               subscription: Sub(status: nil, renewsAt: nil, cancelAtPeriodEnd: false, via: nil, manageUrl: nil))),
            ("manageUrl that is a bare word is nil",
             #"{"subscription":{"manageUrl":"soon"}}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil,
                               subscription: Sub(status: nil, renewsAt: nil, cancelAtPeriodEnd: false, via: nil, manageUrl: nil))),
            ("manageUrl with a script scheme is nil",
             #"{"subscription":{"manageUrl":"javascript:alert(1)"}}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil,
                               subscription: Sub(status: nil, renewsAt: nil, cancelAtPeriodEnd: false, via: nil, manageUrl: nil))),
            ("manageUrl with https and no host is nil",
             #"{"subscription":{"manageUrl":"https:///account"}}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil,
                               subscription: Sub(status: nil, renewsAt: nil, cancelAtPeriodEnd: false, via: nil, manageUrl: nil))),
            ("manageUrl with an upper-case https scheme is kept",
             #"{"subscription":{"manageUrl":"HTTPS://apps.apple.com/account/subscriptions"}}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil,
                               subscription: Sub(status: nil, renewsAt: nil, cancelAtPeriodEnd: false, via: nil,
                                                      manageUrl: URL(string: "HTTPS://apps.apple.com/account/subscriptions")))),
            // Pins today's decode: an empty object is a subscription (the server says there is one), not "no subscription".
            ("an empty subscription object is a subscription with every member nil",
             #"{"subscription":{}}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil,
                               subscription: Sub(status: nil, renewsAt: nil, cancelAtPeriodEnd: false, via: nil, manageUrl: nil))),
            ("cancelAtPeriodEnd absent is false",
             #"{"subscription":{"status":"active"}}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil,
                               subscription: Sub(status: "active", renewsAt: nil, cancelAtPeriodEnd: false, via: nil, manageUrl: nil))),
            ("cancelAtPeriodEnd true",
             #"{"subscription":{"cancelAtPeriodEnd":true}}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil,
                               subscription: Sub(status: nil, renewsAt: nil, cancelAtPeriodEnd: true, via: nil, manageUrl: nil))),
            ("cancelAtPeriodEnd of the wrong type is false",
             #"{"subscription":{"cancelAtPeriodEnd":"true"}}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil,
                               subscription: Sub(status: nil, renewsAt: nil, cancelAtPeriodEnd: false, via: nil, manageUrl: nil))),
            ("status and via of values this build does not know are kept",
             #"{"subscription":{"status":"paused","via":"paypal"}}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil,
                               subscription: Sub(status: "paused", renewsAt: nil, cancelAtPeriodEnd: false, via: "paypal", manageUrl: nil))),
            ("status and via of the wrong type are nil",
             #"{"subscription":{"status":3,"via":false}}"#,
             AccountUltraOffer(appStoreSalesOpen: nil, appStoreSandboxOk: nil, proVia: nil,
                               subscription: Sub(status: nil, renewsAt: nil, cancelAtPeriodEnd: false, via: nil, manageUrl: nil))),
        ]

        for row in table {
            let decoded = try decode(row.json)
            // Field by field, because `renewsAt` is compared with an accuracy (the fractional-seconds row).
            XCTAssertEqual(decoded.appStoreSalesOpen, row.expected.appStoreSalesOpen, "\(row.name): appStoreSalesOpen")
            XCTAssertEqual(decoded.appStoreSandboxOk, row.expected.appStoreSandboxOk, "\(row.name): appStoreSandboxOk")
            XCTAssertEqual(decoded.proVia, row.expected.proVia, "\(row.name): proVia")
            XCTAssertEqual(decoded.subscription == nil, row.expected.subscription == nil, "\(row.name): subscription presence")
            guard let got = decoded.subscription, let want = row.expected.subscription else { continue }
            XCTAssertEqual(got.status, want.status, "\(row.name): status")
            XCTAssertEqual(got.cancelAtPeriodEnd, want.cancelAtPeriodEnd, "\(row.name): cancelAtPeriodEnd")
            XCTAssertEqual(got.via, want.via, "\(row.name): via")
            XCTAssertEqual(got.manageUrl, want.manageUrl, "\(row.name): manageUrl")
            XCTAssertEqual(got.renewsAt == nil, want.renewsAt == nil, "\(row.name): renewsAt presence")
            if let gotDate = got.renewsAt, let wantDate = want.renewsAt {
                XCTAssertEqual(gotDate.timeIntervalSinceReferenceDate, wantDate.timeIntervalSinceReferenceDate,
                               accuracy: 0.001, "\(row.name): renewsAt")
            }
        }
    }

    /// `appStoreYearlyOpen`: the server sends `true` or nothing, and only `true` is true. A missing,
    /// null or wrong-typed value is nil, never a guess; a `false` is kept as sent.
    func test_decode_appStoreYearlyOpen_table() throws {
        let rows: [(json: String, expected: Bool?)] = [
            (#"{"appStoreYearlyOpen":true}"#, true),
            (#"{"appStoreYearlyOpen":false}"#, false),
            (#"{}"#, nil),
            (#"{"appStoreYearlyOpen":null}"#, nil),
            (#"{"appStoreYearlyOpen":"yes"}"#, nil),
            (#"{"appStoreYearlyOpen":"true"}"#, nil),
            (#"{"appStoreYearlyOpen":1}"#, nil),
        ]
        for row in rows {
            XCTAssertEqual(try decode(row.json).appStoreYearlyOpen, row.expected, row.json)
        }
        // Beside the fields it sits with, each read from its own key.
        let all = try decode(#"{"appStoreSalesOpen":false,"appStoreSandboxOk":true,"appStoreYearlyOpen":true,"ultraHistory":true}"#)
        XCTAssertEqual(all.appStoreSalesOpen, false)
        XCTAssertEqual(all.appStoreSandboxOk, true)
        XCTAssertEqual(all.appStoreYearlyOpen, true)
        XCTAssertEqual(all.ultraHistory, true)
    }

    func test_decode_aBodyThatIsNotAnObject_throws() {
        for body in ["[]", #""ultra""#, "null", "7"] {
            XCTAssertThrowsError(try decode(body), "\(body) is not an object") { error in
                XCTAssertTrue(error is DecodingError, "\(body): \(error)")
            }
        }
    }

    // MARK: - The web-only fields stay out of the model

    func test_model_neverNamesWebOnlyFields() throws {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Models/Ultra/AccountUltraOffer.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        XCTAssertFalse(text.isEmpty, "read nothing from \(source.path)")
        XCTAssertTrue(text.contains("appStoreSalesOpen"), "the guard is reading the wrong file")

        // The web checkout reads these; the app never does. `salesOpen"` is the bare wire key (`appStoreSalesOpen` is allowed).
        let banned = ["salesOpen\"", "priceCents", "trial", "episodesPerMonth", "hoursPerMonth",
                      "switchToProAt", "proFirstChargeAt", "keptProUntil"]
        for word in banned {
            XCTAssertFalse(text.contains(word), "AccountUltraOffer.swift names the web-only field `\(word)`")
        }
    }

    // MARK: - The route

    func test_accountUltra_requestsTheRoute() async throws {
        respond(text: #"{"appStoreSalesOpen":true,"proVia":"app_store"}"#)

        let offer = try await client.accountUltra()

        let sent = try XCTUnwrap(MockURLProtocol.recorded.first, "no request was sent")
        XCTAssertEqual(MockURLProtocol.recorded.count, 1)
        XCTAssertEqual(sent.method, "GET")
        XCTAssertEqual(sent.url.path, "/account/ultra")
        XCTAssertNil(sent.url.query)
        XCTAssertEqual(sent.headers["Authorization"], "Bearer stub-token")
        XCTAssertEqual(offer.appStoreSalesOpen, true)
        XCTAssertEqual(offer.proVia, "app_store")
    }

    func test_accountUltra_throwsOnEveryFailureStatus() async throws {
        let table: [(status: Int, matches: (YourPodsProError) -> Bool)] = [
            (404, { $0 == .httpError(404) }),
            (429, { if case .rateLimited = $0 { return true } else { return false } }),
            (500, { $0 == .serverError(500) }),
        ]
        for row in table {
            MockURLProtocol.reset()
            respond(row.status, headers: row.status == 429 ? ["Retry-After": "30"] : [:], text: "nope")
            do {
                _ = try await client.accountUltra()
                XCTFail("\(row.status) did not throw")
            } catch let error as YourPodsProError {
                XCTAssertTrue(row.matches(error), "\(row.status): \(error)")
            } catch {
                XCTFail("\(row.status) threw \(error), not a YourPodsProError")
            }
        }
    }
}
