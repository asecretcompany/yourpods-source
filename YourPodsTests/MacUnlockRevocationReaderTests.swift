import XCTest
import StoreKit
import StoreKitTest
@testable import YourPods

@MainActor
final class MacUnlockRevocationReaderTests: XCTestCase {
    // MARK: - The history is walked once, not once per snapshot (entitlements-3)

    private final class ScanCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func bump() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    nonisolated private static func refund(_ id: String, _ seconds: TimeInterval, _ environment: StoreEnvironment = .production) -> MacUnlockRevocation {
        MacUnlockRevocation(transactionID: id, revocationDate: Date(timeIntervalSince1970: seconds), environment: environment)
    }

    /// A Mac owner who is also a long-time Pro subscriber has dozens of renewal transactions, and every customer snapshot
    /// asked for the refund, each time walking all of them. The environment's Mac refunds are read once per process.
    func test_theRefundHistory_isWalkedOncePerEnvironment_andAnswersEveryQuestionFromIt() async {
        let counter = ScanCounter()
        let history = [Self.refund("101", 100), Self.refund("202", 200), Self.refund("303", 300, .sandbox)]
        let reader = StoreKitMacUnlockRevocationReader(
            scan: { environment in counter.bump(); return history.filter { $0.environment == environment } },
            updates: { AsyncStream { $0.finish() } })

        for _ in 0..<3 { _ = await reader.latestRevocation(environment: .production, transactionID: "101") }
        XCTAssertEqual(counter.count, 1, "three snapshots, one walk")

        let byID = await reader.latestRevocation(environment: .production, transactionID: "101")
        let latest = await reader.latestRevocation(environment: .production)
        let unknown = await reader.latestRevocation(environment: .production, transactionID: "999")
        XCTAssertEqual(byID?.transactionID, "101", "the transaction ID narrows the answer")
        XCTAssertEqual(latest?.transactionID, "202", "no ID: the latest refund in the environment")
        XCTAssertNil(unknown)
        XCTAssertEqual(counter.count, 1, "every question was answered from the one walk")

        let sandbox = await reader.latestRevocation(environment: .sandbox)
        XCTAssertEqual(sandbox?.transactionID, "303", "the environment filter is kept: a sandbox refund is not a production one")
        XCTAssertEqual(counter.count, 2, "another environment is another walk")
        let xcode = await reader.latestRevocation(environment: .xcode)
        XCTAssertNil(xcode)
        XCTAssertEqual(counter.count, 2, "the Xcode environment never reads StoreKit")
    }

    /// A refund made while the app runs arrives on `Transaction.updates`; the cached answer is dropped before it is
    /// delivered, so the next question walks the history again and finds it.
    func test_aRevocationOnTheUpdatesStream_invalidatesTheCachedHistory() async {
        let counter = ScanCounter()
        let (stream, feed) = AsyncStream.makeStream(of: MacUnlockRevocation.self)
        let reader = StoreKitMacUnlockRevocationReader(
            scan: { _ in counter.bump(); return [] }, updates: { stream })
        _ = await reader.latestRevocation(environment: .production)
        _ = await reader.latestRevocation(environment: .production)
        XCTAssertEqual(counter.count, 1, "precondition: cached")

        var delivered = reader.revocations().makeAsyncIterator()
        feed.yield(Self.refund("101", 100))
        let event = await delivered.next()
        XCTAssertEqual(event?.transactionID, "101", "the event is still delivered to the purchase service")

        _ = await reader.latestRevocation(environment: .production)
        XCTAssertEqual(counter.count, 2, "the revocation made the cached history stale")
        _ = await reader.latestRevocation(environment: .sandbox)
        XCTAssertEqual(counter.count, 3)
        feed.finish()
    }

    /// EDGE: a walk that did not finish (cancelled) is not an answer: nothing is cached, and the next question walks.
    func test_anUnfinishedWalk_isNotCached() async {
        let counter = ScanCounter()
        let reader = StoreKitMacUnlockRevocationReader(
            scan: { _ in counter.bump(); return counter.count == 1 ? nil : [Self.refund("101", 100)] },
            updates: { AsyncStream { $0.finish() } })

        let first = await reader.latestRevocation(environment: .production)
        XCTAssertNil(first)
        let second = await reader.latestRevocation(environment: .production)
        XCTAssertEqual(second?.transactionID, "101")
        XCTAssertEqual(counter.count, 2)
    }

    func test_readerAdmitsOnlyKnownOwnedMacRefundFields() {
        let date = Date(timeIntervalSince1970: 300)
        let cases: [(String, Product.ProductType, Transaction.OwnershipType, AppStore.Environment, Date?, Bool)] = [
            ("com.yourpods.mac.unlock", .nonConsumable, .purchased, .production, date, true),
            ("com.yourpods.mac.unlock", .nonConsumable, .purchased, .sandbox, date, true),
            ("com.yourpods.mac.unlock", .nonConsumable, .purchased, .xcode, date, false),
            ("com.yourpods.mac.unlock", .nonConsumable, .purchased, .init(rawValue: "Future"), date, false),
            ("com.yourpods.sync.unlock", .nonConsumable, .purchased, .production, date, false),
            ("pro_yearly", .autoRenewable, .purchased, .production, date, false),
            ("com.yourpods.mac.unlock", .nonConsumable, .familyShared, .production, date, false),
            ("com.yourpods.mac.unlock", .nonConsumable, .purchased, .production, nil, false)]
        for (sku, type, owner, environment, refund, expected) in cases {
            let value = StoreKitMacUnlockRevocationReader.revocation(productID: sku, productType: type,
                ownership: owner, environment: environment, transactionID: 42, revocationDate: refund)
            XCTAssertEqual(value != nil, expected, "\(sku)/\(environment)")
            if expected {
                XCTAssertEqual(value?.transactionID, "42")
                XCTAssertEqual(value?.revocationDate, date)
                XCTAssertEqual(value?.environment, environment == .production ? .production : .sandbox)
            }
        }
    }
    func test_environmentScopedWatermarksRetainBothRefundsAndLaterRepurchases() {
        for first in [StoreEnvironment.production, .sandbox] {
            let name = "test.mac.refund.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: name)!
            defer { defaults.removePersistentDomain(forName: name) }
            let store = EntitlementStore(defaults: defaults, appStore: FakeAppStoreClient(), channel: .development)
            let other: StoreEnvironment = first == .production ? .sandbox : .production
            store.recordMacGrant(.macUnlock(environment: first))
            store.recordMacRevocation(MacUnlockRevocation(transactionID: "first", revocationDate: Date(timeIntervalSince1970: 300), environment: first))
            XCTAssertFalse(store.macUnlocked)
            store.recordMacGrant(.macUnlock(environment: other, purchaseDate: Date(timeIntervalSince1970: 200), observedAt: Date(timeIntervalSince1970: 400)))
            XCTAssertTrue(store.macUnlocked, "cross-environment refund must not suppress valid older purchase")
            store.recordMacRevocation(MacUnlockRevocation(transactionID: "other", revocationDate: Date(timeIntervalSince1970: 500), environment: other))
            XCTAssertFalse(store.macUnlocked)
            store.recordMacGrant(.macUnlock(environment: first, purchaseDate: Date(timeIntervalSince1970: 250), observedAt: Date(timeIntervalSince1970: 600)))
            XCTAssertFalse(store.macUnlocked, "first refund cannot be forgotten across other environment activity")
            XCTAssertEqual(store.records.macRevocation?.environment, .production)
            XCTAssertEqual(store.records.macSandboxRevocation?.environment, .sandbox)
            store.recordMacGrant(.macUnlock(environment: first, purchaseDate: Date(timeIntervalSince1970: 700), observedAt: Date(timeIntervalSince1970: 800)))
            XCTAssertTrue(store.macUnlocked)
            let offline = EntitlementStore(defaults: defaults, appStore: FakeAppStoreClient(), channel: .development)
            XCTAssertTrue(offline.macUnlocked)
            XCTAssertEqual(offline.records, store.records)
        }
    }
    func test_sandboxOrXcodeRefundCannotSuppressProductionCache() {
        let name = "test.mac.production.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let store = EntitlementStore(defaults: defaults, appStore: FakeAppStoreClient(), channel: .unknown)
        store.recordMacGrant(.macUnlock())
        store.record(.syncUnlock())
        for environment in [StoreEnvironment.sandbox, .xcode] {
            store.recordMacRevocation(MacUnlockRevocation(transactionID: "test", revocationDate: Date(timeIntervalSince1970: 300), environment: environment))
            XCTAssertTrue(store.macUnlocked)
            XCTAssertTrue(store.syncUnlocked)
        }
        XCTAssertNil(store.records.macRevocation)
    }
    func test_legacyRevocationDecodesProductionWithoutNewSlotAndPreservesSync() {
        let json = #"{"macRevocation":{"transactionID":"old","revocationDate":300},"unlocks":{"com.yourpods.sync.unlock":{"environment":"production","transactionID":1,"originalTransactionID":1}}}"#
        do {
            let records = try JSONDecoder().decode(EntitlementRecords.self, from: Data(json.utf8))
            XCTAssertEqual(records.macRevocation?.environment, .production)
            XCTAssertNil(records.macSandboxRevocation)
            XCTAssertEqual(records.unlocks["com.yourpods.sync.unlock"]?.transactionID, 1)
            XCTAssertEqual(try JSONDecoder().decode(EntitlementRecords.self, from: JSONEncoder().encode(records)), records)
        } catch { XCTFail("old JSON must decode and roundtrip: \(error)") }
    }
    func test_nativeMacTransactionEnvironmentIsRejectedAndReaderNeverFinishes() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "YourPods", withExtension: "storekit"))
        let session = try SKTestSession(contentsOf: url)
        session.resetToDefaultState(); session.clearTransactions(); session.disableDialogs = true
        defer { session.clearTransactions() }
        let transaction = try await session.buyProduct(identifier: "com.yourpods.mac.unlock")
        try session.refundTransaction(identifier: UInt(transaction.id))
        let reader = StoreKitMacUnlockRevocationReader()
        let production = await reader.latestRevocation(environment: .production)
        let sandbox = await reader.latestRevocation(environment: .sandbox)
        XCTAssertNil(production); XCTAssertNil(sandbox)
        let products = try await Product.products(for: ["com.yourpods.mac.unlock"])
        XCTAssertEqual(products.first?.type, .nonConsumable)
        XCTAssertFalse(products.first?.isFamilyShareable ?? true)
    }
    func test_identifiedRefundsRetainOlderKeysAcrossUnrelatedRefundAndRestart() {
        for environment in [StoreEnvironment.production, .sandbox] {
            let name = "test.mac.identity-refunds.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: name)!
            defer { defaults.removePersistentDomain(forName: name) }
            var store = EntitlementStore(defaults: defaults, appStore: FakeAppStoreClient(), channel: .development)
            let grant = identified("202", environment: environment, date: 200, observed: 400)
            store.recordMacGrant(grant)
            store.recordMacRevocation(MacUnlockRevocation(transactionID: "101", revocationDate: Date(timeIntervalSince1970: 900), environment: environment))
            XCTAssertTrue(store.macUnlocked, "unrelated later refund cannot suppress B")
            store.recordMacRevocation(MacUnlockRevocation(transactionID: "202", revocationDate: Date(timeIntervalSince1970: 300), environment: environment))
            XCTAssertFalse(store.macUnlocked, "older definitive B refund must be retained behind later A")
            store = EntitlementStore(defaults: defaults, appStore: FakeAppStoreClient(), channel: .development)
            store.recordMacGrant(identified("202", environment: environment, date: 200, observed: 1000))
            XCTAssertFalse(store.macUnlocked, "restart and fresh stale B cannot erase its retained refund")
            store.recordMacGrant(identified("303", environment: environment, date: 100, observed: 1100))
            XCTAssertTrue(store.macUnlocked, "a different valid older purchase can replace refunded B")
            let other: StoreEnvironment = environment == .production ? .sandbox : .production
            store.recordMacRevocation(MacUnlockRevocation(transactionID: "303", revocationDate: Date(timeIntervalSince1970: 1200), environment: other))
            XCTAssertTrue(store.macUnlocked, "same ID in another environment has separate authority")
        }
    }
    func test_legacyCanonicalRefundMigratesButAmbiguousRefundRemainsConservative() throws {
        for refundID in ["00101", "unknown-legacy"] {
            let name = "test.mac.identity-legacy.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: name)!
            defer { defaults.removePersistentDomain(forName: name) }
            let json = """
            {"macRevenueCatGrant":{"productID":"com.yourpods.mac.unlock","purchaseDate":100,"observedAt":200,"environment":"production","verification":"verified"},
             "macRevocation":{"transactionID":"\(refundID)","revocationDate":300},
             "unlocks":{"com.yourpods.sync.unlock":{"environment":"production","transactionID":1,"originalTransactionID":1}}}
            """
            defaults.set(Data(json.utf8), forKey: EntitlementStore.recordsKey)
            var store = EntitlementStore(defaults: defaults, appStore: FakeAppStoreClient(), channel: .development)
            XCTAssertFalse(store.macUnlocked); XCTAssertTrue(store.syncUnlocked)
            let b = MacUnlockGrant(productID: "com.yourpods.mac.unlock", purchaseDate: Date(timeIntervalSinceReferenceDate: 200),
                observedAt: Date(timeIntervalSinceReferenceDate: 400), environment: .production, verification: .verified, storeTransactionID: "202")
            store.recordMacGrant(b)
            XCTAssertEqual(store.macUnlocked, refundID == "00101")
            if refundID == "00101" {
                store.recordMacRevocation(MacUnlockRevocation(transactionID: "303", revocationDate: Date(timeIntervalSinceReferenceDate: 500)))
                store = EntitlementStore(defaults: defaults, appStore: FakeAppStoreClient(), channel: .development)
                store.recordMacGrant(MacUnlockGrant(productID: "com.yourpods.mac.unlock", purchaseDate: Date(timeIntervalSinceReferenceDate: 100),
                    observedAt: Date(timeIntervalSinceReferenceDate: 600), environment: .production, verification: .verified, storeTransactionID: "101"))
                XCTAssertEqual(store.records.macRevenueCatGrant?.storeTransactionID, "202", "migrated A key survives a newer refund")
                XCTAssertTrue(store.macUnlocked)
            }
            if refundID == "unknown-legacy" {
                store.recordMacRevocation(MacUnlockRevocation(transactionID: "303", revocationDate: Date(timeIntervalSinceReferenceDate: 500)))
                store = EntitlementStore(defaults: defaults, appStore: FakeAppStoreClient(), channel: .development)
                store.recordMacGrant(b)
                XCTAssertFalse(store.macUnlocked, "unrelated identified refund cannot erase ambiguous legacy suppression")
            }
            XCTAssertTrue(store.syncUnlocked)
        }
    }
    func test_mixedLegacyRefundDatesProtectUnknownCacheWithoutConflatingIdentifiedPurchases() {
        let name = "test.mac.mixed-legacy.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let json = #"{"macRevenueCatGrant":{"productID":"com.yourpods.mac.unlock","purchaseDate":400,"observedAt":450,"environment":"production","verification":"verified"},"macRevocation":{"transactionID":"unknown","revocationDate":300}}"#
        defaults.set(Data(json.utf8), forKey: EntitlementStore.recordsKey)
        var store = EntitlementStore(defaults: defaults, appStore: FakeAppStoreClient(), channel: .development)
        XCTAssertTrue(store.macUnlocked)
        store.recordMacRevocation(MacUnlockRevocation(transactionID: "101", revocationDate: Date(timeIntervalSinceReferenceDate: 500)))
        XCTAssertFalse(store.macUnlocked, "unknown cache400 must be suppressed by actual identified refund500")
        store = EntitlementStore(defaults: defaults, appStore: FakeAppStoreClient(), channel: .development)
        XCTAssertFalse(store.macUnlocked, "all legacy date evidence must survive restart")
        for (date, observed, expected) in [(200.0, 600.0, false), (400.0, 700.0, true)] {
            store.recordMacGrant(MacUnlockGrant(productID: "com.yourpods.mac.unlock", purchaseDate: Date(timeIntervalSinceReferenceDate: date),
                observedAt: Date(timeIntervalSinceReferenceDate: observed), environment: .production, verification: .verified, storeTransactionID: "202"))
            XCTAssertEqual(store.macUnlocked, expected, "unknown300 suppresses B200; unrelated A500 must not suppress B400")
        }
        XCTAssertEqual(store.records.macRevocation?.transactionID, "unknown")
        XCTAssertEqual(store.records.macRevocation?.revocationDate, Date(timeIntervalSinceReferenceDate: 300), "never fabricate unknown500")
    }
    private func identified(_ id: String, environment: StoreEnvironment, date: TimeInterval, observed: TimeInterval) -> MacUnlockGrant {
        MacUnlockGrant(productID: "com.yourpods.mac.unlock", purchaseDate: Date(timeIntervalSince1970: date),
            observedAt: Date(timeIntervalSince1970: observed), environment: environment, verification: .verified, storeTransactionID: id)
    }

}
