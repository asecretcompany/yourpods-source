import Foundation
import Synchronization
@testable import YourPods

/// A scripted `AppStoreClient`. Tests set every answer, and the fake counts the calls.
final class FakeAppStoreClient: AppStoreClient {
    struct State {
        var appPurchase: AppPurchaseCheck = .failed("not scripted")
        var restoreResult: AppPurchaseCheck = .failed("not scripted")
        var current: [OwnedUnlock] = []
        var currentGate: RevenueCatCallGate?
        var onCurrent: (@Sendable () -> Void)?
        var latest: [String: OwnedUnlock] = [:]
        var purchaseOutcome: UnlockPurchaseOutcome = .unavailable
        var price: String?
        /// Per-product prices. `displayPrice` falls back to `price` for a product not listed here.
        var prices: [String: String] = [:]
        /// Every product `displayPrice` was asked for, in order.
        var priceRequests: [String] = []
        var introOffers: [String: ProductIntroOffer] = [:]
        var introOfferRequests: [String] = []
        var checkGate: RevenueCatCallGate?
        var onCheck: (@Sendable () -> Void)?
        var checkCount = 0
        var restoreCount = 0
        var purchaseCount = 0
        var latestRequests: [String] = []
        /// The storefront country code `storefrontCountryCode()` answers; nil means StoreKit reports no storefront.
        var storefrontCode: String?
        var storefrontRequests = 0
        var onStorefront: (@Sendable () -> Void)?
    }

    let state = Mutex(State())
    private let updates: AsyncStream<OwnedUnlock>
    private let updatesContinuation: AsyncStream<OwnedUnlock>.Continuation

    init() {
        (updates, updatesContinuation) = AsyncStream.makeStream(of: OwnedUnlock.self)
    }

    /// Delivers one transaction update, as `Transaction.updates` would.
    func emit(_ unlock: OwnedUnlock) { updatesContinuation.yield(unlock) }

    func checkAppPurchase() async -> AppPurchaseCheck {
        let (result, gate, callback) = state.withLock { $0.checkCount += 1; return ($0.appPurchase, $0.checkGate, $0.onCheck) }
        callback?()
        await gate?.wait()
        return result
    }
    func restore() async -> AppPurchaseCheck {
        state.withLock { $0.restoreCount += 1; return $0.restoreResult }
    }
    func currentUnlocks() async -> [OwnedUnlock] {
        let (result, gate, callback) = state.withLock { ($0.current, $0.currentGate, $0.onCurrent) }
        callback?()
        await gate?.wait()
        return result
    }
    func latestUnlock(productID: String) async -> OwnedUnlock? { state.withLock { $0.latestRequests.append(productID); return $0.latest[productID] } }
    func transactionUpdates() -> AsyncStream<OwnedUnlock> { updates }
    func purchase(productID: String) async -> UnlockPurchaseOutcome {
        state.withLock { $0.purchaseCount += 1; return $0.purchaseOutcome }
    }
    func displayPrice(productID: String) async -> String? {
        state.withLock { $0.priceRequests.append(productID); return $0.prices[productID] ?? $0.price }
    }
    func introOffer(productID: String) async -> ProductIntroOffer? {
        state.withLock { $0.introOfferRequests.append(productID); return $0.introOffers[productID] }
    }
    func storefrontCountryCode() async -> String? {
        let (code, callback) = state.withLock { $0.storefrontRequests += 1; return ($0.storefrontCode, $0.onStorefront) }
        callback?()
        return code
    }
}

extension OwnedUnlock {
    /// A Sync Unlock record for tests.
    static func syncUnlock(
        environment: StoreEnvironment = .production, id: UInt64 = 100, originalID: UInt64 = 100, revoked: Bool = false
    ) -> OwnedUnlock {
        OwnedUnlock(productID: SyncUnlockPolicy.syncUnlockProductID, environment: environment, transactionID: id,
                    originalTransactionID: originalID, isRevoked: revoked, jws: "jws-\(id)")
    }
}

extension MacUnlockGrant {
    static func macUnlock(environment: StoreEnvironment = .production,
                          purchaseDate: Date = Date(timeIntervalSince1970: 100),
                          observedAt: Date = Date(timeIntervalSince1970: 200),
                          verification: MacUnlockVerification = .verified) -> MacUnlockGrant {
        MacUnlockGrant(productID: "com.yourpods.mac.unlock", purchaseDate: purchaseDate, observedAt: observedAt,
                       environment: environment, verification: verification)
    }
}
