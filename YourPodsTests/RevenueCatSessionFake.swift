@_spi(Internal) import RevenueCat
import Foundation
@testable import YourPods

/// Held SDK calls are released explicitly; no network, store or clock dependence.
actor RevenueCatCallGate {
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var enteredContinuation: CheckedContinuation<Void, Never>?
    private var entered = false
    private var released = false

    func wait() async {
        entered = true
        enteredContinuation?.resume()
        enteredContinuation = nil
        guard !released else { return }
        await withCheckedContinuation { releaseContinuation = $0 }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { enteredContinuation = $0 }
    }

    func release() {
        released = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

// Concurrency-safety: every mutable field is protected by lock; async gates are actors.
final class RevenueCatSessionFake: RevenueCatIdentityProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var identity: String
    private var snapshot: CustomerInfo
    private var configuredOfferings: Offerings
    private var calls: [String] = []
    private var policies: [CacheFetchPolicy] = []
    private var loginGate: RevenueCatCallGate?
    private var logoutGate: RevenueCatCallGate?
    private var infoGate: RevenueCatCallGate?
    private var offeringGate: RevenueCatCallGate?
    private var purchaseGate: RevenueCatCallGate?
    private var restoreGate: RevenueCatCallGate?
    private var failLogin = false
    private var failLogout = false
    private var failInfo = false
    private var purchaseError: Error?
    private var purchaseCancelled = false
    private var purchaseHook: (@Sendable () async -> Void)?
    private var restoreError: Error?

    init(identity: String = "$RCAnonymousID:fixture", isPro: Bool = false, originalID: String? = nil,
         productID: String = "pro_yearly") {
        self.identity = identity
        self.snapshot = Self.info(isPro: isPro, originalID: originalID ?? identity)
        self.configuredOfferings = Self.offerings(productID: productID)
    }

    var appUserID: String { lock.withLock { identity } }
    var isAnonymous: Bool { appUserID.hasPrefix("$RCAnonymousID:") }
    var callLog: [String] { lock.withLock { calls } }
    var fetchPolicies: [CacheFetchPolicy] { lock.withLock { policies } }
    var currentSnapshot: CustomerInfo { lock.withLock { snapshot } }
    func setIdentity(_ value: String) { lock.withLock { identity = value } }
    func setSnapshot(_ value: CustomerInfo) { lock.withLock { snapshot = value } }
    func holdLogin(_ gate: RevenueCatCallGate, fails: Bool = false) { lock.withLock { loginGate = gate; failLogin = fails } }
    func holdLogout(_ gate: RevenueCatCallGate, fails: Bool = false) { lock.withLock { logoutGate = gate; failLogout = fails } }
    func holdInfo(_ gate: RevenueCatCallGate, fails: Bool = false) { lock.withLock { infoGate = gate; failInfo = fails } }
    func holdOfferings(_ gate: RevenueCatCallGate) { lock.withLock { offeringGate = gate } }
    func holdPurchase(_ gate: RevenueCatCallGate) { lock.withLock { purchaseGate = gate } }
    /// Runs inside each purchase, while the App Store sheet would be up (after any held gate), before the result comes back.
    func onPurchase(_ hook: @escaping @Sendable () async -> Void) { lock.withLock { purchaseHook = hook } }
    func holdRestore(_ gate: RevenueCatCallGate) { lock.withLock { restoreGate = gate } }
    func setOfferings(_ value: Offerings) { lock.withLock { configuredOfferings = value } }
    /// The next purchases end like this: `error` thrown, or `userCancelled` in the result. Both default to a clean purchase.
    func endPurchases(throwing error: Error? = nil, userCancelled: Bool = false) {
        lock.withLock { purchaseError = error; purchaseCancelled = userCancelled }
    }
    func endRestores(throwing error: Error?) { lock.withLock { restoreError = error } }

    func logIn(_ appUserID: String) async throws -> (customerInfo: CustomerInfo, created: Bool) {
        let (gate, fail) = lock.withLock { calls.append("logIn(\(appUserID))"); return (loginGate, failLogin) }
        await gate?.wait()
        if fail { throw Failure.expected }
        lock.withLock { identity = appUserID }
        return (currentSnapshot, false)
    }
    func logOut() async throws -> CustomerInfo {
        let (gate, fail) = lock.withLock { calls.append("logOut"); return (logoutGate, failLogout) }
        await gate?.wait()
        if fail { throw Failure.expected }
        lock.withLock { identity = "$RCAnonymousID:afterLogout" }
        return currentSnapshot
    }
    func customerInfo() async throws -> CustomerInfo { try await customerInfo(fetchPolicy: .cachedOrFetched) }
    func customerInfo(fetchPolicy: CacheFetchPolicy) async throws -> CustomerInfo {
        let (value, gate, fail) = lock.withLock {
            calls.append("customerInfo(\(identity))"); policies.append(fetchPolicy)
            return (snapshot, infoGate, failInfo)
        }
        await gate?.wait()
        if fail { throw Failure.expected }
        return value
    }
    func offerings() async throws -> Offerings {
        let (value, gate) = lock.withLock { calls.append("offerings"); return (configuredOfferings, offeringGate) }
        await gate?.wait()
        return value
    }
    func purchase(package: Package) async throws -> PurchaseResultData {
        let (value, gate, error, cancelled, hook) = lock.withLock {
            calls.append("purchase(\(package.storeProduct.productIdentifier))")
            return (snapshot, purchaseGate, purchaseError, purchaseCancelled, purchaseHook)
        }
        await gate?.wait()
        await hook?()
        if let error { throw error }
        return (nil, value, cancelled)
    }
    func restorePurchases() async throws -> CustomerInfo {
        let (value, gate, error) = lock.withLock { calls.append("restore"); return (snapshot, restoreGate, restoreError) }
        await gate?.wait()
        if let error { throw error }
        return value
    }

    /// - Parameter ultra: the `ultra` entitlement is active too, as after an Ultra purchase (the Ultra product carries `pro` as well,
    ///   so pass `isPro: true` beside it for a real Ultra snapshot).
    static func info(isPro: Bool = false, ultra: Bool = false, originalID: String = "$RCAnonymousID:fixture",
                     syncHistory: Bool = false) -> CustomerInfo {
        let entitlement = EntitlementInfo(identifier: "pro", isActive: true, willRenew: true,
            periodType: .normal, store: .appStore, productIdentifier: "pro_yearly", isSandbox: false,
            ownershipType: .purchased)
        var active: [String: EntitlementInfo] = isPro ? ["pro": entitlement] : [:]
        if ultra {
            active[UltraPurchasePolicy.entitlementID] = EntitlementInfo(identifier: UltraPurchasePolicy.entitlementID, isActive: true,
                willRenew: true, periodType: .normal, store: .appStore, productIdentifier: UltraPurchasePolicy.productID,
                isSandbox: false, ownershipType: .purchased)
        }
        return CustomerInfo(entitlements: EntitlementInfos(entitlements: active),
            allPurchasedProductIds: syncHistory ? ["com.yourpods.sync.unlock"] : [],
            requestDate: Date(timeIntervalSince1970: 1_800_000_000),
            firstSeen: Date(timeIntervalSince1970: 1_700_000_000), originalAppUserId: originalID)
    }

    static func offerings(productID: String) -> Offerings {
        let product = TestStoreProduct(localizedTitle: "Fixture", price: 0.50, currencyCode: "USD",
            localizedPriceString: "$0.50", productIdentifier: productID,
            productType: productID == "pro_yearly" ? .autoRenewableSubscription : .nonConsumable,
            localizedDescription: "Fixture", locale: Locale(identifier: "en_US")).toStoreProduct()
        let package = Package(identifier: "$rc_lifetime", packageType: .lifetime, storeProduct: product,
            presentedOfferingContext: PresentedOfferingContext(offeringIdentifier: "default"), webCheckoutUrl: nil)
        let offering = Offering(identifier: "default", serverDescription: "fixture", availablePackages: [package], webCheckoutUrl: nil)
        return Offerings.preview(offerings: [offering], currentOfferingID: "default")
    }

    /// `offerings(productID:)`'s `default` offering, with the Ultra product ($1.00) in its own `ultra` offering beside it.
    /// With `withYearly`, the `ultra` offering also has the yearly product at an exact $8.50 (29% under twelve months of $1.00).
    static func offeringsWithUltra(productID: String = "pro_yearly", withYearly: Bool = false) -> Offerings {
        let product = TestStoreProduct(localizedTitle: "Ultra", price: 1.00, currencyCode: "USD",
            localizedPriceString: "$1.00", productIdentifier: UltraPurchasePolicy.productID,
            productType: .autoRenewableSubscription, localizedDescription: "Ultra",
            locale: Locale(identifier: "en_US")).toStoreProduct()
        let package = Package(identifier: "$rc_monthly", packageType: .monthly, storeProduct: product,
            presentedOfferingContext: PresentedOfferingContext(offeringIdentifier: UltraPurchasePolicy.offeringID),
            webCheckoutUrl: nil)
        var packages = [package]
        if withYearly {
            // An exact Decimal: a float literal passes through Double and is inexact.
            let yearly = TestStoreProduct(localizedTitle: "Ultra yearly", price: Decimal(850) / 100, currencyCode: "USD",
                localizedPriceString: "$8.50", productIdentifier: UltraPurchasePolicy.yearlyProductID,
                productType: .autoRenewableSubscription, localizedDescription: "Ultra yearly",
                locale: Locale(identifier: "en_US")).toStoreProduct()
            packages.append(Package(identifier: "$rc_annual", packageType: .annual, storeProduct: yearly,
                presentedOfferingContext: PresentedOfferingContext(offeringIdentifier: UltraPurchasePolicy.offeringID),
                webCheckoutUrl: nil))
        }
        let ultra = Offering(identifier: UltraPurchasePolicy.offeringID, serverDescription: "fixture",
                             availablePackages: packages, webCheckoutUrl: nil)
        let defaults = Array(offerings(productID: productID).all.values)
        return Offerings.preview(offerings: defaults + [ultra], currentOfferingID: "default")
    }
    enum Failure: Error { case expected }
}
