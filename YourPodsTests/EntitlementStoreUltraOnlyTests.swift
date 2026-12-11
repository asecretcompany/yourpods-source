import XCTest
@testable import YourPods

/// In Ultra-only mode the Ultra account's Pro does not grant Sync Unlock.
/// With the mode absent, `status` reads as it does today.
@MainActor
final class EntitlementStoreUltraOnlyTests: XCTestCase {

    private var suiteNames: [String] = []

    override func tearDown() async throws {
        for name in suiteNames { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        suiteNames = []
        try await super.tearDown()
    }

    /// A store whose saved records hold the given verdicts and paid-app grant.
    private func makeStore(verdicts: [String: AccountVerdict] = [:], paidAppVerified: Bool = false) throws -> EntitlementStore {
        let name = "test.entitlements.ultraOnly.\(UUID().uuidString)"
        suiteNames.append(name)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        var records = EntitlementRecords()
        records.accountVerdicts = verdicts
        records.paidAppVerified = paidAppVerified
        defaults.set(try JSONEncoder().encode(records), forKey: EntitlementStore.recordsKey)
        let store = EntitlementStore(defaults: defaults, appStore: FakeAppStoreClient(), channel: .appStore,
                                     build: "26.11.0(1)")
        store.profileAccounts = { ["listener@example.com"] }
        return store
    }

    // MARK: - status

    /// The rows `status` and `status(assumingUltraOnly:)` share.
    private static let statusCases: [(isPro: Bool, verdict: AccountVerdict?, purchased: Bool, paidApp: Bool, ultraOnly: String?,
                                      expected: SyncAccessStatus, why: String)] = {
        let listener = "listener@example.com"
        return [
            // Mode absent: today's table, row for row.
            (true, nil, false, false, nil, .includedWithPro, "mode absent: Pro includes sync"),
            (false, .unlocked, false, false, nil, .includedWithAccount, "mode absent: a saved account's verdict counts"),
            (false, nil, false, false, nil, .locked, "mode absent: nothing grants sync"),
            (true, .unlocked, true, false, nil, .unlocked, "mode absent: a purchase still reads as one"),
            (true, .unlocked, false, true, nil, .includedWithPurchase, "mode absent: the paid-app grant still reads first"),
            // Ultra-only.
            (true, .unlocked, false, false, listener, .locked, "Ultra-only, no purchase: locked"),
            (true, .unlocked, true, false, listener, .unlocked, "Ultra-only, purchase: unlocked"),
            (true, .unlocked, false, true, listener, .includedWithPurchase, "Ultra-only, paid-app grant"),
            (true, .unlocked, false, false, "LISTENER@example.com ", .locked, "Ultra-only account compared by accountKey"),
            (false, .unlocked, false, false, listener, .locked,
             "cold launch: no session yet, the persisted verdict must not admit the gPodder client"),
            // A blank account is no Ultra-only account, as `isSameAccount` reads an empty key: never half the mode (the Pro arm
            // off while every verdict, the Ultra account's own included, still counts).
            (true, .unlocked, false, false, "", .includedWithPro, "a blank Ultra-only account reads as the mode absent"),
            (true, .unlocked, false, false, "  ", .includedWithPro, "a whitespace Ultra-only account reads as the mode absent"),
            (true, nil, false, false, "", .includedWithPro, "a blank Ultra-only account: Pro still includes sync, as today"),
        ]
    }()

    func test_status_table() throws {
        let listener = "listener@example.com"
        for c in Self.statusCases {
            let store = try makeStore(verdicts: c.verdict.map { [listener: $0] } ?? [:], paidAppVerified: c.paidApp)
            store.isPro = { c.isPro }
            store.ultraOnlyAccount = { c.ultraOnly }
            if c.purchased { store.record(.syncUnlock()) }
            XCTAssertEqual(store.status, c.expected, c.why)
        }
    }

    /// What `status` would be with the mode set for an account, without setting it ("Keep my sync" asks whether it needs a
    /// Sync Unlock before confirming). The same rows as `status`, with the live mode absent: the answer is the row's, `status` itself still reads the mode absent, and nothing is set or re-applied.
    func test_statusAssumingUltraOnly_table() throws {
        let listener = "listener@example.com"
        for c in Self.statusCases {
            let store = try makeStore(verdicts: c.verdict.map { [listener: $0] } ?? [:], paidAppVerified: c.paidApp)
            store.isPro = { c.isPro }
            if c.purchased { store.record(.syncUnlock()) }
            var gateRuns = 0
            store.onSyncAccessChanged = { gateRuns += 1 }

            XCTAssertEqual(store.status(assumingUltraOnly: c.ultraOnly), c.expected, c.why)
            let absent = store.status(assumingUltraOnly: nil)
            XCTAssertEqual(store.status, absent, "\(c.why): the mode is still absent, and `status` reads it the same way")
            XCTAssertNil(store.ultraOnlyAccount(), "\(c.why): the mode was not set")
            XCTAssertEqual(gateRuns, 0, "\(c.why): nothing changed, so the gate was not re-applied")

            // `status` is the same function of the live mode.
            store.ultraOnlyAccount = { c.ultraOnly }
            XCTAssertEqual(store.status, store.status(assumingUltraOnly: c.ultraOnly), "\(c.why): `status` shares the path")
        }
    }

    func test_status_aSecondSavedAccountsVerdict_stillCounts_inUltraOnlyMode() throws {
        let store = try makeStore(verdicts: ["listener@example.com": .unlocked, "other@example.com": .unlocked])
        store.profileAccounts = { ["listener@example.com", "other@example.com"] }
        store.isPro = { true }
        store.ultraOnlyAccount = { "listener@example.com" }
        XCTAssertEqual(store.status, .includedWithAccount)
    }

    // MARK: - Admission

    func test_admits_aGPodderClient_onlyWithAPurchase_inUltraOnlyMode() throws {
        let store = try makeStore(verdicts: ["listener@example.com": .unlocked])
        store.isPro = { true }
        store.ultraOnlyAccount = { "listener@example.com" }
        let gpodder = GPodderClient(baseUrl: "https://nc.example.com", username: "u", password: "p", deviceId: "d")
        XCTAssertFalse(store.admits(gpodder), "the Ultra-only account's Pro does not unlock gPodder sync")
        store.record(.syncUnlock())
        XCTAssertTrue(store.admits(gpodder), "a purchased Sync Unlock does")
    }

    // MARK: - Mode changes

    func test_ultraOnlyModeDidChange_reappliesTheGate() throws {
        let store = try makeStore()
        var fired = 0
        store.onSyncAccessChanged = { fired += 1 }
        store.ultraOnlyModeDidChange()
        XCTAssertEqual(fired, 1)
    }

    // MARK: - Recording

    func test_recordAccountTier_stillRecordsTheUltraOnlyAccountsVerdict() throws {
        let store = try makeStore()
        store.isPro = { true }
        store.ultraOnlyAccount = { "listener@example.com" }
        store.recordAccountTier("pro", isPro: true, account: "listener@example.com")
        XCTAssertEqual(store.records.accountVerdicts["listener@example.com"], .unlocked, "the lock memory is kept")
        XCTAssertEqual(store.status, .locked)
    }
}
