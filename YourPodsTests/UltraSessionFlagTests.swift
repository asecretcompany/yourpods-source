// YourPodsTests/UltraSessionFlagTests.swift
import XCTest
@testable import YourPods

/// The YourPods Ultra flag on `POST /auth/session`.
/// - `ultra` is a boolean, absent on an older server, and absent reads as false;
/// - it is true only together with `isPro`; `ProSessionResponse.isUltra` re-applies that locally, so a
///   contradictory answer never enables Ultra without Pro;
/// - `SubscriptionManager.ultraAdvisory` carries it, and `onUltraAdvisoryChanged` hands it to the store
///   with the session's email, AFTER `onServerVerdict`, on every session (a revoke must reach the store);
/// - `signOut()` and `revokeUltraAdvisory()` clear it and fire nothing.
/// The flag is ADVISORY (up to five minutes stale): the 402 on an Ultra route stays authoritative.
///
/// iOS-only: this file names `SubscriptionManager`, a writer token of `MacHostedTestsReadOnlyGuardTests`,
/// so it must never be listed in the `YourPodsMacTests` sources.
@MainActor
final class UltraSessionFlagTests: XCTestCase {

    private func session(ultra: Bool?, isPro: Bool? = true, tier: String = "pro",
                         email: String = "Reader@Example.com", ratingsOpen: Bool? = nil) throws -> ProSessionResponse {
        var json = #"{"user":{"id":"u","email":"\#(email)"},"accountTier":"\#(tier)""#
        if let isPro { json += #","isPro":\#(isPro)"# }
        if let ultra { json += #","ultra":\#(ultra)"# }
        if let ratingsOpen { json += #","ultraRatingsOpen":\#(ratingsOpen)"# }
        json += "}"
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase   // the client's own session decoder
        return try decoder.decode(ProSessionResponse.self, from: Data(json.utf8))
    }

    // MARK: - The wire field

    func test_theUltraKey_isDecoded_andAbsentIsNil() throws {
        let rows: [(ultra: Bool?, expected: Bool?)] = [(true, true), (false, false), (nil, nil)]
        for row in rows {
            let decoded = try session(ultra: row.ultra)
            XCTAssertEqual(decoded.ultra, row.expected, "ultra=\(String(describing: row.ultra))")
        }
    }

    /// `ultraRatingsOpen` is always present from this server; an older one sends none, which reads as false. It is the same switch
    /// for every account, so only a sign-out clears it; an Ultra 402 (`revokeUltraAdvisory`) does not.
    func test_theRatingsSwitch_isDecoded_absentIsFalse_andTheManagerKeepsItUntilSignOut() throws {
        let rows: [(sent: Bool?, expected: Bool)] = [(true, true), (false, false), (nil, false)]
        for row in rows {
            let answer = try session(ultra: true, ratingsOpen: row.sent)
            XCTAssertEqual(answer.ultraRatingsOpen ?? false, row.expected, "sent \(String(describing: row.sent))")
            let manager = SubscriptionManager()
            manager.applyServerSession(answer)
            XCTAssertEqual(manager.ultraRatingsOpen, row.expected, "sent \(String(describing: row.sent))")
        }
        let manager = SubscriptionManager()
        manager.applyServerSession(try session(ultra: true, ratingsOpen: true))
        manager.revokeUltraAdvisory()
        XCTAssertTrue(manager.ultraRatingsOpen)
        manager.signOut()
        XCTAssertFalse(manager.ultraRatingsOpen)
    }

    // MARK: - isUltra and the advisory

    func test_isUltra_andTheAdvisory_needTheFlagTogetherWithPro() throws {
        let cases: [(ultra: Bool?, isPro: Bool?, tier: String, expected: Bool, why: String)] = [
            (true, true, "pro", true, "Ultra with Pro"),
            (nil, true, "pro", false, "an older server omits the key"),
            (false, true, "pro", false, "Pro without Ultra"),
            (true, false, "sync", false, "a contradictory answer: Ultra without Pro never enables Ultra"),
            (true, nil, "pro", true, "a server that omits isPro: the tier alone says Pro (isProEntitled)"),
            (true, nil, "sync", false, "a server that omits isPro, on the Sync tier"),
            (false, false, "sync", false, "neither"),
            (nil, false, "sync", false, "neither, from an older server"),
        ]
        for c in cases {
            let answer = try session(ultra: c.ultra, isPro: c.isPro, tier: c.tier)
            XCTAssertEqual(answer.isUltra, c.expected, c.why)

            let manager = SubscriptionManager()
            var fired: [(isUltra: Bool, account: String?)] = []
            manager.onUltraAdvisoryChanged = { isUltra, account in fired.append((isUltra, account)) }
            manager.applyServerSession(answer)

            XCTAssertEqual(manager.ultraAdvisory, c.expected, c.why)
            XCTAssertEqual(fired.count, 1, "exactly one callback per session: \(c.why)")
            XCTAssertEqual(fired.first?.isUltra, c.expected, c.why)
            XCTAssertEqual(fired.first?.account, "Reader@Example.com", "the email travels verbatim; the store lowercases it")
        }
    }

    // MARK: - The callback

    func test_theCallback_firesAfterTheVerdict_andSeesTheAdvisoryAlreadySet() throws {
        let manager = SubscriptionManager()
        var order: [String] = []
        manager.onServerVerdict = { isPro, _ in order.append("verdict:\(isPro)") }
        manager.onUltraAdvisoryChanged = { [unowned manager] isUltra, account in
            order.append("ultra:\(isUltra):\(account ?? "nil"):advisory=\(manager.ultraAdvisory)")
        }

        manager.applyServerSession(try session(ultra: true))

        XCTAssertEqual(order, ["verdict:true", "ultra:true:Reader@Example.com:advisory=true"])
    }

    func test_everySessionFiresTheCallback_includingFalse_soARevokeReachesTheStore() throws {
        let manager = SubscriptionManager()
        var fired: [Bool] = []
        manager.onUltraAdvisoryChanged = { isUltra, _ in fired.append(isUltra) }

        manager.applyServerSession(try session(ultra: true))
        XCTAssertTrue(manager.ultraAdvisory)
        manager.applyServerSession(try session(ultra: false))
        XCTAssertFalse(manager.ultraAdvisory)
        manager.applyServerSession(try session(ultra: nil))
        XCTAssertFalse(manager.ultraAdvisory)

        XCTAssertEqual(fired, [true, false, false])
    }

    func test_withNoCallbackWired_applyServerSessionStillSetsTheAdvisory() throws {
        let manager = SubscriptionManager()
        XCTAssertNil(manager.onUltraAdvisoryChanged)

        manager.applyServerSession(try session(ultra: true))

        XCTAssertTrue(manager.ultraAdvisory)
    }

    /// RevenueCat identity preparation has no authority over the session's Ultra flag.
    func test_identifyingRevenueCat_keepsTheServerUltraAdvisory() async throws {
        let client = RevenueCatSessionFake(identity: "firebase-user")
        let manager = SubscriptionManager(configureClient: { _ in client }, currentFirebaseUID: { "firebase-user" })
        manager.applyServerSession(try session(ultra: true))
        XCTAssertTrue(manager.ultraAdvisory, "precondition: the server granted Ultra")

        manager.identify(firebaseUID: "firebase-user", earlyAdopterPricingEligible: false)
        await manager.waitForPendingIdentityTransitionForTesting()

        XCTAssertTrue(manager.ultraAdvisory, "preparing RevenueCat must not erase the server's Ultra flag")
    }

    // MARK: - Clearing it

    func test_signOut_clearsTheAdvisory_andFiresNothing() throws {
        let manager = SubscriptionManager()
        var fired = 0
        manager.onUltraAdvisoryChanged = { _, _ in fired += 1 }
        manager.applyServerSession(try session(ultra: true))
        XCTAssertTrue(manager.ultraAdvisory, "precondition")
        XCTAssertEqual(fired, 1, "precondition")

        manager.signOut()

        XCTAssertFalse(manager.ultraAdvisory)
        XCTAssertEqual(fired, 1, "signOut fires nothing")
    }

    func test_revokeUltraAdvisory_clearsTheAdvisory_firesNothing_andLeavesProAlone() throws {
        let manager = SubscriptionManager()
        var ultraFired = 0
        var verdictFired = 0
        manager.onUltraAdvisoryChanged = { _, _ in ultraFired += 1 }
        manager.onServerVerdict = { _, _ in verdictFired += 1 }
        manager.applyServerSession(try session(ultra: true))
        XCTAssertTrue(manager.ultraAdvisory, "precondition")
        XCTAssertTrue(manager.isPro, "precondition")

        manager.revokeUltraAdvisory()

        XCTAssertFalse(manager.ultraAdvisory)
        XCTAssertEqual(ultraFired, 1, "the revoke fires nothing; only the session fired")
        XCTAssertEqual(verdictFired, 1, "the revoke is never a Pro verdict")
        XCTAssertTrue(manager.isPro, "an Ultra refusal says nothing about Pro")

        manager.revokeUltraAdvisory()
        XCTAssertFalse(manager.ultraAdvisory, "a second revoke is harmless")
        XCTAssertEqual(ultraFired, 1)
    }

    func test_aSessionAnsweredAfterARevoke_isAppliedAsSent() throws {
        let manager = SubscriptionManager()
        var fired: [Bool] = []
        manager.onUltraAdvisoryChanged = { isUltra, _ in fired.append(isUltra) }
        manager.applyServerSession(try session(ultra: true))
        XCTAssertTrue(manager.ultraAdvisory, "precondition")
        manager.revokeUltraAdvisory()
        XCTAssertFalse(manager.ultraAdvisory)

        manager.applyServerSession(try session(ultra: true))

        XCTAssertTrue(manager.ultraAdvisory, "the revoke does not latch: the flag is advisory and the next answer wins")
        XCTAssertEqual(fired, [true, true])
    }

}
