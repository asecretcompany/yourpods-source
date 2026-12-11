import CryptoKit
import XCTest
@testable import YourPods

/// Deleting Ultra history: the `DELETE /account/ultra/history` call and its two
/// vendored answers, `ultraPurgedAt` on `POST /auth/session`, the purge time kept per account and compared as a time, and the unsent
/// writes a purge drops (stamped at or before it) or keeps (stamped after it).
///
/// iOS-only: this file names `SubscriptionManager`, a writer token of `MacHostedTestsReadOnlyGuardTests`.
@MainActor
final class UltraHistoryPurgeTests: XCTestCase {

    private static let account = "listener@example.com"
    private static let other = "someone.else@example.com"
    /// The fixtures' `purgedAt`, written out here, never through the parser under test.
    private static let fixturePurgedAt: Date = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let whole = calendar.date(from: DateComponents(year: 2026, month: 11, day: 23, hour: 21, minute: 4, second: 5)) ?? .distantPast
        return whole.addingTimeInterval(0.512)
    }()

    private func makeDefaults() throws -> UserDefaults {
        let name = "UltraHistoryPurgeTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    // MARK: - The purge time's rules

    func test_aPurgeTime_parsesWithOrWithoutFractions_andNothingElse() {
        XCTAssertEqual(UltraPurgeClock.parse("2026-11-23T21:04:05.512Z")?.timeIntervalSince1970 ?? 0,
                       Self.fixturePurgedAt.timeIntervalSince1970, accuracy: 0.0005)
        XCTAssertEqual(UltraPurgeClock.parse("2026-11-23T21:04:05Z")?.timeIntervalSince1970 ?? 0,
                       Self.fixturePurgedAt.timeIntervalSince1970 - 0.512, accuracy: 0.0005)
        for junk in [nil, "", "yesterday", "2026-11-23"] {
            XCTAssertNil(UltraPurgeClock.parse(junk), String(describing: junk))
        }
    }

    /// The server writes both times as RFC 3339 UTC ending "Z" with 0 to 6 fractional digits, trailing zeros trimmed (Go's
    /// `RFC3339Nano`). Nine digits is the format's ceiling. Each row asserts the instant, read to the microsecond the wire can carry
    /// (a `Date` is a `Double`; whole milliseconds is the precision the purge time is compared in).
    private static let fractionRows: [(raw: String, fraction: Double)] = [
        ("2026-11-23T21:04:05Z", 0),
        ("2026-11-23T21:04:05.5Z", 0.5),
        ("2026-11-23T21:04:05.51Z", 0.51),
        ("2026-11-23T21:04:05.512Z", 0.512),
        ("2026-11-23T21:04:05.512345Z", 0.512345),
        ("2026-11-23T21:04:05.512345678Z", 0.512345678),
    ]

    private static var wholeSecond: Date { Date(timeIntervalSince1970: fixturePurgedAt.timeIntervalSince1970.rounded(.down)) }

    func test_aPurgeTime_parsesEveryFractionLengthTheServerSends() {
        for (raw, fraction) in Self.fractionRows {
            let parsed = UltraPurgeClock.parse(raw)
            XCTAssertNotNil(parsed, raw)
            XCTAssertEqual(parsed?.timeIntervalSince1970 ?? 0, Self.wholeSecond.timeIntervalSince1970 + fraction,
                           accuracy: 0.000_002, raw)
        }
    }

    /// The 0- and 6-digit forms through the real decode of both answers: the purge call's (through the client) and the session's
    /// (its own decoder, handed to the purger, which stores the instant it read).
    func test_bothAnswers_readTheZeroAndSixDigitForms() async throws {
        defer { CapturingURLProtocol.reset() }
        let client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: StubAuthProvider(),
                                       session: CapturingURLProtocol.session())
        for (raw, fraction) in Self.fractionRows where [0.0, 0.512345].contains(fraction) {
            let want = Self.wholeSecond.timeIntervalSince1970 + fraction
            CapturingURLProtocol.reset(responseBody: Data(#"{"purged":true,"purgedAt":"\#(raw)"}"#.utf8))
            let answer = try await client.deleteUltraHistory()
            XCTAssertEqual(answer.purgedAt.timeIntervalSince1970, want, accuracy: 0.000_002, "purgedAt \(raw)")

            let r = try rig(.success(ok))
            let sessionAnswer = try session(purgedAt: raw)
            await r.purger.purgeTimeArrived(sessionAnswer.ultraPurgedAt, account: sessionAnswer.user.email)
            XCTAssertEqual(r.cleared.count, 1, "ultraPurgedAt \(raw)")
            XCTAssertEqual(r.purger.storedPurgeTime(account: Self.account)?.timeIntervalSince1970 ?? 0, want,
                           accuracy: 0.000_002, "ultraPurgedAt \(raw)")
        }
    }

    /// Duty 1: any time while none is stored, else only a later one. The same value twice acts once; an earlier one never.
    func test_aPurgeTime_isActedOn_whenNoneIsStored_orItIsLater() {
        let t = Self.fixturePurgedAt
        let rows: [(String, Date, Date?, Bool)] = [
            ("none stored", t, nil, true),
            ("the same time again", t, t, false),
            ("a later time", t.addingTimeInterval(0.001), t, true),
            ("an earlier time", t.addingTimeInterval(-60), t, false),
            ("the same millisecond, read through another path", t.addingTimeInterval(0.0000002), t, false),
        ]
        for (why, incoming, stored, want) in rows {
            XCTAssertEqual(UltraPurgeClock.shouldAct(on: incoming, stored: stored), want, why)
        }
    }

    /// The server reads a write's stamp in whole seconds and drops it when that is at or before the purge.
    func test_anUnsentWrite_isTheServersToDrop_whenItsWholeSecondIsAtOrBeforeThePurge() {
        let t = Self.fixturePurgedAt   // 21:04:05.512
        let rows: [(String, Date, Bool)] = [
            ("a minute before", t.addingTimeInterval(-60), true),
            ("earlier in the purge's own second", t.addingTimeInterval(-0.5), true),
            ("later in the purge's own second: truncates to before it", t.addingTimeInterval(0.4), true),
            ("the next whole second", t.addingTimeInterval(0.488), false),
            ("a minute after", t.addingTimeInterval(60), false),
        ]
        for (why, stamp, want) in rows {
            XCTAssertEqual(UltraPurgeClock.isAtOrBefore(stamp, purgedAt: t), want, why)
        }
    }

    // MARK: - The call, through the real client (vendored fixtures)

    private func purgeAnswerBytes(_ name: String) throws -> Data {
        let whole = try ServerFixtures.object(name)
        XCTAssertEqual(whole["endpoint"] as? String, "DELETE /account/ultra/history", name)
        let responses = try XCTUnwrap(whole["responses"] as? [[String: Any]], name)
        XCTAssertEqual(responses.count, 1, "\(name): one answer; a new one needs a row here")
        XCTAssertEqual(responses.first?["status"] as? Int, 200, name)
        return try JSONSerialization.data(withJSONObject: try XCTUnwrap(responses.first?["body"] as? [String: Any]))
    }

    /// Both answers are vendored byte for byte from the server, each with a `.provenance.json` naming these bytes' SHA-256.
    func test_theVendoredAnswers_areTheServersBytes() throws {
        let bundle = Bundle(for: UltraHistoryPurgeTests.self)
        let vendored = (bundle.urls(forResourcesWithExtension: "json", subdirectory: nil) ?? [])
            .map(\.lastPathComponent).filter { $0.hasPrefix("account-ultra-history-") && $0.hasSuffix("-response.json") }
        XCTAssertEqual(Set(vendored), ["account-ultra-history-delete-response.json", "account-ultra-history-delete-empty-response.json"])
        for file in vendored {
            let name = (file as NSString).deletingPathExtension
            let bytes = try Data(contentsOf: XCTUnwrap(bundle.url(forResource: name, withExtension: "json")))
            let recordURL = try XCTUnwrap(bundle.url(forResource: "\(name).provenance", withExtension: "json"), file)
            let record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: recordURL)) as? [String: Any], file)
            let source = try XCTUnwrap(record["source"] as? String, file)
            let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            XCTAssertTrue(source.contains("docs/sync-contract/fixtures/\(file) at "), file)
            XCTAssertTrue(source.contains("sha256 \(hash), \(bytes.count) bytes"), file)
        }
    }

    func test_bothVendoredAnswers_decodeThroughTheRealClient_sentAsABodylessDelete() async throws {
        defer { CapturingURLProtocol.reset() }
        let client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: StubAuthProvider(),
                                       session: CapturingURLProtocol.session())
        for name in ["account-ultra-history-delete-response", "account-ultra-history-delete-empty-response"] {
            CapturingURLProtocol.reset(responseBody: try purgeAnswerBytes(name))

            let answer = try await client.deleteUltraHistory()

            XCTAssertTrue(answer.purged, name)
            XCTAssertEqual(answer.purgedAt.timeIntervalSince1970, Self.fixturePurgedAt.timeIntervalSince1970, accuracy: 0.0005, name)
            let sent = CapturingURLProtocol.requests
            XCTAssertEqual(sent.count, 1, name)
            XCTAssertEqual(sent.first?.method, "DELETE", name)
            XCTAssertEqual(sent.first?.path, "/account/ultra/history", name)
            XCTAssertNil(sent.first?.query, name)
            XCTAssertEqual(sent.first?.body.count, 0, "\(name): no body")
        }
    }

    /// `removed` is informational: absent, or carrying keys this build does not know, still decodes. A 200 without a readable
    /// `purgedAt`, or with `purged` not true, is not a purge.
    func test_theAnswer_toleratesRemovedAbsentOrUnknown_andNeedsAReadablePurgedAt() throws {
        let decodes: [String] = [
            #"{"purged":true,"purgedAt":"2026-11-23T21:04:05.512Z"}"#,
            #"{"purged":true,"purgedAt":"2026-11-23T21:04:05.512Z","removed":{"episodes":1,"somethingNew":4}}"#,
            #"{"purged":true,"purgedAt":"2026-11-23T21:04:05Z","removed":null}"#,
        ]
        for json in decodes {
            XCTAssertNoThrow(try JSONDecoder().decode(UltraHistoryPurgeAnswer.self, from: Data(json.utf8)), json)
        }
        let refused: [String] = [
            #"{"purged":true}"#,
            #"{"purged":true,"purgedAt":"not a time"}"#,
            #"{"purged":false,"purgedAt":"2026-11-23T21:04:05.512Z"}"#,
            #"{"purgedAt":"2026-11-23T21:04:05.512Z"}"#,
        ]
        for json in refused {
            XCTAssertThrowsError(try JSONDecoder().decode(UltraHistoryPurgeAnswer.self, from: Data(json.utf8)), json)
        }
    }

    // MARK: - `ultraPurgedAt` on POST /auth/session

    private func session(purgedAt: String?, email: String = "Listener@Example.com") throws -> ProSessionResponse {
        var json = #"{"user":{"id":"u","email":"\#(email)"},"accountTier":"pro","isPro":true,"ultra":true"#
        if let purgedAt { json += #","ultraPurgedAt":"\#(purgedAt)""# }
        json += "}"
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase   // the client's own session decoder
        return try decoder.decode(ProSessionResponse.self, from: Data(json.utf8))
    }

    /// Absent until the first purge and from an older server. Every session answer hands it on with the session's email, the
    /// Ultra-only account's included (its session goes through the same `applyServerSession`).
    func test_theSession_decodesUltraPurgedAt_andHandsItOnWithTheEmail_everyTime() throws {
        XCTAssertNil(try session(purgedAt: nil).ultraPurgedAt)
        XCTAssertEqual(try session(purgedAt: "2026-11-23T21:04:05.512Z").ultraPurgedAt, "2026-11-23T21:04:05.512Z")

        for ultraOnly in [false, true] {
            let manager = SubscriptionManager()
            manager.isUltraOnlyAccount = { _ in ultraOnly }
            var heard: [(String?, String?)] = []
            manager.onUltraPurgeTime = { heard.append(($0, $1)) }

            manager.applyServerSession(try session(purgedAt: "2026-11-23T21:04:05.512Z"))
            manager.applyServerSession(try session(purgedAt: nil))

            XCTAssertEqual(heard.map(\.0), ["2026-11-23T21:04:05.512Z", nil], "ultraOnly=\(ultraOnly)")
            XCTAssertEqual(heard.map(\.1), ["Listener@Example.com", "Listener@Example.com"], "ultraOnly=\(ultraOnly)")
        }
    }

    // MARK: - The purger

    private actor FakePurgeAPI: UltraAccountAPI {
        var answer: Result<UltraHistoryPurgeAnswer, Error>
        private(set) var calls = 0
        init(_ answer: Result<UltraHistoryPurgeAnswer, Error>) { self.answer = answer }
        func setAnswer(_ new: Result<UltraHistoryPurgeAnswer, Error>) { answer = new }
        func accountUltra() async throws -> AccountUltraOffer { throw URLError(.unsupportedURL) }
        /// Runs while the call is out, as another part of the app would.
        var during: (@MainActor @Sendable () -> Void)?
        func setDuring(_ work: @escaping @MainActor @Sendable () -> Void) { during = work }
        func deleteUltraHistory() async throws -> UltraHistoryPurgeAnswer {
            calls += 1
            if let during { await during() }
            return try answer.get()
        }
    }

    @MainActor
    private final class Rig {
        var account: String? = UltraHistoryPurgeTests.account
        var cleared: [(String, Date)] = []
        /// What the clear answers: whether the whole clear ran (the store was on the account).
        var clearRuns = true
        /// The re-reads of what Pro syncs (and the one sync each starts) asked for.
        var rereads = 0
        let api: FakePurgeAPI
        let purger: UltraHistoryPurger
        let defaults: UserDefaults

        init(api: FakePurgeAPI, defaults: UserDefaults) {
            self.api = api
            self.defaults = defaults
            var box: Rig?
            purger = UltraHistoryPurger(dependencies: UltraHistoryPurger.Dependencies(
                api: { api },
                account: { box?.account },
                clear: { account, at in
                    box?.cleared.append((account, at))
                    return box?.clearRuns ?? false
                },
                defaults: defaults,
                rereadSynced: { box?.rereads += 1 }))
            box = self
        }
    }

    private func rig(_ answer: Result<UltraHistoryPurgeAnswer, Error>) throws -> Rig {
        Rig(api: FakePurgeAPI(answer), defaults: try makeDefaults())
    }

    private var ok: UltraHistoryPurgeAnswer { UltraHistoryPurgeAnswer(purged: true, purgedAt: Self.fixturePurgedAt) }

    func test_aPurge_clearsTheAccount_andKeepsItsTime_soItsSessionEchoClearsNothing() async throws {
        let r = try rig(.success(ok))

        let outcome = await r.purger.purge()

        XCTAssertEqual(outcome, .deleted)
        XCTAssertEqual(r.cleared.map(\.0), [Self.account])
        XCTAssertEqual(r.cleared.first?.1, Self.fixturePurgedAt)
        XCTAssertEqual(r.purger.storedPurgeTime(account: Self.account), Self.fixturePurgedAt)

        await r.purger.purgeTimeArrived("2026-11-23T21:04:05.512Z", account: "Listener@Example.com")
        XCTAssertEqual(r.cleared.count, 1, "the session's echo of the same purge clears nothing twice")
    }

    /// A `5xx` (or any failure) means nothing was removed: nothing is cleared or stored, and the listener may try again.
    func test_aFailedPurge_clearsNothing_andCanBeSentAgain() async throws {
        let r = try rig(.failure(YourPodsProError.httpError(500)))

        let outcome = await r.purger.purge()

        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(r.cleared.isEmpty)
        XCTAssertNil(r.purger.storedPurgeTime(account: Self.account))
        let calls = await r.api.calls
        XCTAssertEqual(calls, 1)

        await r.api.setAnswer(.success(ok))
        let retried = await r.purger.purge()
        XCTAssertEqual(retried, .deleted)
        XCTAssertEqual(r.cleared.count, 1)
    }

    /// The account changed while the call was out: nothing is applied or shown for the new one.
    func test_aPurge_whoseAccountChangedMeanwhile_appliesNothing() async throws {
        let r = try rig(.success(ok))
        await r.api.setDuring { r.account = Self.other }

        let outcome = await r.purger.purge()

        XCTAssertEqual(outcome, .accountChanged)
        XCTAssertTrue(r.cleared.isEmpty)
    }

    func test_noAccount_sendsNothing() async throws {
        let r = try rig(.success(ok))
        r.account = nil
        let outcome = await r.purger.purge()
        XCTAssertEqual(outcome, .noAccount)
        let calls = await r.api.calls
        XCTAssertEqual(calls, 0)
    }

    /// Duty 1 over the session: per account, a later time or any time while none is stored clears; the same time twice, an
    /// earlier time, an unreadable one or none clears nothing. Another account's time is its own.
    func test_sessionPurgeTimes_clearOncePerNewTime_perAccount() async throws {
        let r = try rig(.success(ok))
        let purger = r.purger

        await purger.purgeTimeArrived(nil, account: Self.account)
        await purger.purgeTimeArrived("garbage", account: Self.account)
        XCTAssertTrue(r.cleared.isEmpty, "no time, or an unreadable one, clears nothing")

        await purger.purgeTimeArrived("2026-11-23T21:04:05.512Z", account: "Listener@Example.com")
        await purger.purgeTimeArrived("2026-11-23T21:04:05.512Z", account: Self.account)
        await purger.purgeTimeArrived("2026-11-23T21:04:05Z", account: Self.account)
        await purger.purgeTimeArrived("2026-11-23T21:04:06Z", account: Self.account)
        await purger.purgeTimeArrived("2026-11-23T21:04:05.512Z", account: Self.other)
        await purger.purgeTimeArrived(nil, account: nil)

        XCTAssertEqual(r.cleared.map(\.0), [Self.account, Self.account, Self.other])
        XCTAssertEqual(purger.storedPurgeTime(account: Self.account)?.timeIntervalSince1970,
                       Self.fixturePurgedAt.timeIntervalSince1970.rounded(.down) + 1)
    }

    /// At a sign-in the session is applied before the store moves to the account, so the clear finds the store elsewhere and runs only
    /// in part. Its time is not kept: the next session answer, once the store is on the account, clears in full and keeps it.
    func test_aPartialClear_keepsNoTime_soTheNextAnswerClearsInFull() async throws {
        let r = try rig(.success(ok))
        r.clearRuns = false

        await r.purger.purgeTimeArrived("2026-11-23T21:04:05.512Z", account: Self.account)
        XCTAssertNil(r.purger.storedPurgeTime(account: Self.account), "a partial clear keeps no time")

        r.clearRuns = true
        await r.purger.purgeTimeArrived("2026-11-23T21:04:05.512Z", account: Self.account)
        XCTAssertEqual(r.purger.storedPurgeTime(account: Self.account), Self.fixturePurgedAt)

        await r.purger.purgeTimeArrived("2026-11-23T21:04:05.512Z", account: Self.account)
        XCTAssertEqual(r.cleared.count, 2, "cleared in part, then in full, then never again")
    }

    /// A purge that cleared asks for exactly one re-read of what Pro syncs (and one sync); one that cleared nothing (this device's own
    /// purge echoed, an older time) or cleared only in part asks for none.
    func test_aPurgeThatCleared_asksForOneSync_andOneThatClearedNothing_asksForNone() async throws {
        let r = try rig(.success(ok))

        _ = await r.purger.purge()
        XCTAssertEqual(r.rereads, 1, "the Settings purge cleared: one sync")

        await r.purger.purgeTimeArrived("2026-11-23T21:04:05.512Z", account: Self.account)   // its own echo
        await r.purger.purgeTimeArrived("2026-11-23T21:04:05Z", account: Self.account)      // an older time
        XCTAssertEqual(r.rereads, 1, "nothing cleared: no sync")

        r.clearRuns = false
        await r.purger.purgeTimeArrived("2026-11-23T21:05:00Z", account: Self.account)
        XCTAssertEqual(r.cleared.count, 2)
        XCTAssertEqual(r.rereads, 1, "a partial clear (the store elsewhere): no sync")

        r.clearRuns = true
        await r.purger.purgeTimeArrived("2026-11-23T21:05:00Z", account: Self.account)
        XCTAssertEqual(r.rereads, 2, "a later purge from another device cleared: one more sync")
    }

    // MARK: - The foreground re-check (duty 1, as the web)

    private actor FakeSessionAPI: YourPodsAccountAPI {
        var answer: Result<ProSessionResponse, Error>
        private(set) var calls = 0
        var during: (@MainActor @Sendable () -> Void)?
        init(_ answer: Result<ProSessionResponse, Error>) { self.answer = answer }
        func setAnswer(_ new: Result<ProSessionResponse, Error>) { answer = new }
        func setDuring(_ work: @escaping @MainActor @Sendable () -> Void) { during = work }
        func validateSession() async throws -> ProSessionResponse {
            calls += 1
            if let during { await during() }
            return try answer.get()
        }
        func submitSyncUnlockProof(_ proof: SyncUnlockProof) async throws -> SyncUnlockProofResult { throw URLError(.unsupportedURL) }
    }

    @MainActor
    private final class RecheckRig {
        var account: String? = UltraHistoryPurgeTests.account
        var now = UltraHistoryPurgeTests.fixturePurgedAt
        var delivered: [(String?, String)] = []
        let api: FakeSessionAPI
        var recheck: UltraPurgeRecheck!

        init(api: FakeSessionAPI) {
            self.api = api
            recheck = UltraPurgeRecheck(dependencies: UltraPurgeRecheck.Dependencies(
                account: { [unowned self] in self.account },
                api: { [unowned self] in self.account == nil ? nil : self.api },
                deliver: { [unowned self] raw, account in self.delivered.append((raw, account)) },
                now: { [unowned self] in self.now }))
        }

        func foreground() async { await recheck.appBecameActive()?.value }
        func calls() async -> Int { await api.calls }
    }

    private func recheckRig(_ answer: Result<ProSessionResponse, Error>) -> RecheckRig {
        RecheckRig(api: FakeSessionAPI(answer))
    }

    func test_recheck_asksOnTheFirstForeground_andHandsOnOnlyThePurgeTime() async throws {
        let r = recheckRig(.success(try session(purgedAt: "2026-11-23T21:04:05.512345Z")))

        await r.foreground()

        let calls = await r.calls()
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(r.delivered.map(\.0), ["2026-11-23T21:04:05.512345Z"])
        XCTAssertEqual(r.delivered.map(\.1), ["Listener@Example.com"])
    }

    /// At most one ask per 10 minutes, counted from when the ask was made.
    func test_recheck_asksAtMostOncePerTenMinutes() async throws {
        let r = recheckRig(.success(try session(purgedAt: nil)))
        let start = r.now

        await r.foreground()
        r.now = start.addingTimeInterval(9 * 60 + 59)
        await r.foreground()
        var calls = await r.calls()
        XCTAssertEqual(calls, 1, "a second foreground inside 10 minutes asks nothing")

        r.now = start.addingTimeInterval(10 * 60)
        await r.foreground()
        calls = await r.calls()
        XCTAssertEqual(calls, 2, "a foreground 10 minutes after the ask asks again")
        XCTAssertEqual(r.delivered.count, 2)
    }

    /// A failure is no news, and still starts the window: no retry inside it.
    func test_recheck_aFailedAsk_deliversNothing_andStillStartsTheWindow() async throws {
        let failures: [Error] = [URLError(.notConnectedToInternet), YourPodsProError.rateLimited(retryAfterSec: 60),
                                 YourPodsProError.serverError(503), YourPodsProError.unauthorized]
        for failure in failures {
            let r = recheckRig(.failure(failure))
            let start = r.now

            await r.foreground()
            await r.api.setAnswer(.success(try session(purgedAt: "2026-11-23T21:04:05Z")))
            r.now = start.addingTimeInterval(5 * 60)
            await r.foreground()

            var calls = await r.calls()
            XCTAssertEqual(calls, 1, "\(failure): no retry inside the window")
            XCTAssertTrue(r.delivered.isEmpty, "\(failure)")

            r.now = start.addingTimeInterval(10 * 60)
            await r.foreground()
            calls = await r.calls()
            XCTAssertEqual(calls, 2, "\(failure)")
            XCTAssertEqual(r.delivered.count, 1, "\(failure)")
        }
    }

    /// The answer lands after the signed-in account changed: nothing is handed on for either account.
    func test_recheck_anAnswerAfterTheAccountChanged_appliesNothing() async throws {
        let r = recheckRig(.success(try session(purgedAt: "2026-11-23T21:04:05.512Z")))
        await r.api.setDuring { r.account = Self.other }

        await r.foreground()

        let calls = await r.calls()
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(r.delivered.isEmpty)
    }

    /// Vault and gPodder profiles have no YourPods account: no call, ever.
    func test_recheck_noAccount_makesNoCall() async throws {
        let r = recheckRig(.success(try session(purgedAt: "2026-11-23T21:04:05.512Z")))
        r.account = nil

        await r.foreground()
        r.now = r.now.addingTimeInterval(60 * 60)
        await r.foreground()

        let calls = await r.calls()
        XCTAssertEqual(calls, 0)
        XCTAssertTrue(r.delivered.isEmpty)
    }

    /// Going to the background while the ask is out cancels it: its answer is not handed on.
    func test_recheck_backgroundWhileAsking_deliversNothing() async throws {
        let r = recheckRig(.success(try session(purgedAt: "2026-11-23T21:04:05.512Z")))
        await r.api.setDuring { r.recheck.appWentToBackground() }

        await r.foreground()

        let calls = await r.calls()
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(r.delivered.isEmpty)
    }

    // MARK: - What a purge drops from the outboxes, and what it keeps

    func test_aPurge_dropsTheDoneMarksStampedAtOrBeforeIt_andKeepsLaterOnes() throws {
        let defaults = try makeDefaults()
        var now = Self.fixturePurgedAt.addingTimeInterval(-30)
        let outbox = UltraPlayedOutbox(defaults: defaults, account: { Self.account }, now: { now }, isEnabled: { true })
        outbox.record(clipId: "ultra-moment:before")
        now = Self.fixturePurgedAt.addingTimeInterval(0.3)   // its own whole second: the server drops it
        outbox.record(clipId: "ultra-moment:same-second")
        now = Self.fixturePurgedAt.addingTimeInterval(5)
        outbox.record(clipId: "ultra-moment:after")
        let otherOutbox = UltraPlayedOutbox(defaults: defaults, account: { Self.other }, now: { now }, isEnabled: { true })
        otherOutbox.record(clipId: "ultra-moment:other")

        outbox.dropMarks(account: Self.account, stampedAtOrBefore: Self.fixturePurgedAt)

        XCTAssertEqual(outbox.pending.map(\.clipId), ["ultra-moment:after"])
        XCTAssertEqual(otherOutbox.pending.map(\.clipId), ["ultra-moment:other"], "another account's marks stay")
    }

    func test_aPurge_dropsTheRatings_andTheUnsentVotesStampedAtOrBeforeIt_andKeepsLaterUnsentOnes() throws {
        let defaults = try makeDefaults()
        var now = Self.fixturePurgedAt.addingTimeInterval(-120)
        let book = UltraVoteBook(defaults: defaults, account: { Self.account }, now: { now }, locale: { "en" })
        func target(_ kind: UltraRatingKind) -> UltraVoteTarget {
            UltraVoteTarget(feedUrl: "https://feeds.example.com/show", guid: "ep-1", enclosureUrl: nil, generation: 1, kind: kind)
        }
        book.cast(.up, comment: nil, on: target(.summary), shownLanguage: nil)          // will be answered: a cached rating
        book.adoptAnswer(UltraFeedbackVote(kind: .summary, rating: .up, comment: nil, clientUpdatedAt: now),
                         sent: try XCTUnwrap(book.vote(for: target(.summary))), account: Self.account)
        book.cast(.up, comment: nil, on: target(.topics), shownLanguage: nil)           // unsent, before the purge
        now = Self.fixturePurgedAt.addingTimeInterval(10)
        book.cast(.down, comment: "Wrong", on: target(.moments), shownLanguage: nil)    // unsent, after the purge
        let otherBook = UltraVoteBook(defaults: defaults, account: { Self.other }, now: { now }, locale: { "en" })
        otherBook.cast(.up, comment: nil, on: target(.summary), shownLanguage: nil)

        book.dropForPurge(account: Self.account, purgedAt: Self.fixturePurgedAt)

        XCTAssertNil(book.vote(for: target(.summary)), "a rating the server held is gone")
        XCTAssertNil(book.vote(for: target(.topics)), "an unsent vote from before the purge is not sent")
        XCTAssertEqual(book.vote(for: target(.moments))?.comment, "Wrong", "new activity after the purge is kept")
        XCTAssertEqual(book.pendingVotes(account: Self.account).map(\.target.kind), [.moments])
        XCTAssertEqual(otherBook.vote(for: target(.summary))?.rating, .up, "another account's votes stay")
    }

    func test_aPurge_dropsTheUnfollowsOwedFromBeforeIt_andKeepsLaterOnes() throws {
        let defaults = try makeDefaults()
        var now = Self.fixturePurgedAt.addingTimeInterval(-60)
        let outbox = UltraUnfollowOutbox(defaults: defaults, account: { Self.account }, now: { now }, isEnabled: { true })
        outbox.record(feedUrl: "https://feeds.example.com/before.xml", account: Self.account)
        now = Self.fixturePurgedAt.addingTimeInterval(60)
        outbox.record(feedUrl: "https://feeds.example.com/after.xml", account: Self.account)

        outbox.dropEntries(account: Self.account, stampedAtOrBefore: Self.fixturePurgedAt)

        XCTAssertEqual(outbox.pending.map(\.feedUrl), ["https://feeds.example.com/after.xml"])
    }

    // MARK: - Who may see the control: `ultraHistory` on GET /account/ultra

    /// `true` when the account has any Ultra history, lapsed included; otherwise ABSENT, never `false`.
    func test_ultraHistory_isDecoded_andAbsentIsNil() throws {
        let rows: [(String, Bool?)] = [
            (#"{"ultraHistory":true}"#, true), (#"{}"#, nil), (#"{"ultraHistory":"yes"}"#, nil),
        ]
        for (json, want) in rows {
            XCTAssertEqual(try JSONDecoder().decode(AccountUltraOffer.self, from: Data(json.utf8)).ultraHistory, want, json)
        }
    }

    // MARK: - The words

    func test_theControlsWords_areTheWebs() {
        XCTAssertEqual(UltraHistoryCopy.button, "Delete Ultra history")
        XCTAssertEqual(UltraHistoryCopy.confirmTitle, "Delete your Ultra history?")
        XCTAssertEqual(UltraHistoryCopy.confirmBody,
                       "This removes the episodes you've unlocked, your automatic podcasts, your ratings, the moments and topics in your Up Next and your lists, and your translations of Ultra text, on all your devices. Your allowance isn't refunded, and unlocking an episode again uses allowance again.")
        XCTAssertEqual(UltraHistoryCopy.confirmButton, "Delete history")
        XCTAssertEqual(UltraHistoryCopy.cancelButton, "Not now")
        XCTAssertEqual(UltraHistoryCopy.inFlight, "One moment…")
        XCTAssertEqual(UltraHistoryCopy.done, "Your Ultra history is deleted.")
        XCTAssertEqual(UltraHistoryCopy.failed, "Your Ultra history couldn't be deleted. Try again.")
        for text in [UltraHistoryCopy.confirmBody, UltraHistoryCopy.button] {
            XCTAssertFalse(text.localizedCaseInsensitiveContains("credit"), "allowance, never credits")
        }
    }
}

