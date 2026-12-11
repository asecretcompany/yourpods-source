import Foundation

/// Where a StoreKit record was signed: StoreKit's `AppStore.Environment`, reduced to what the gate needs.
enum StoreEnvironment: String, Codable, Sendable {
    case production
    case sandbox
    case xcode
}

/// The answer to "did this Apple account buy the paid app?" (source L1).
enum AppPurchaseCheck: Sendable, Equatable {
    /// Apple's verified record of the original purchase. `jws` is the signed `AppTransaction`, for the
    /// server proof.
    case verified(environment: StoreEnvironment, originalPurchaseDate: Date, jws: String)
    /// StoreKit returned a record that failed verification. Never read as "did not buy".
    case unverified
    /// The check could not run: offline, no App Store account, or a StoreKit error. Never read as "did not buy".
    case failed(String)
}

/// One non-consumable as StoreKit reports it.
struct OwnedUnlock: Sendable, Equatable {
    let productID: String
    let environment: StoreEnvironment
    let transactionID: UInt64
    let originalTransactionID: UInt64
    /// True when StoreKit reports a `revocationDate`: a refund, or Family Sharing removed.
    let isRevoked: Bool
    /// The signed transaction, for the server proof.
    let jws: String
}

/// What a purchase attempt ended in.
enum UnlockPurchaseOutcome: Sendable, Equatable {
    case purchased(OwnedUnlock)
    /// Ask to Buy or a bank check: StoreKit delivers the result later through `transactionUpdates()`.
    case pending
    case cancelled
    /// StoreKit returned no product: missing in App Store Connect, or not yet available to this storefront. (An offline lookup throws and arrives as `.failed`.)
    case unavailable
    case failed(String)
}

/// A subscription's introductory offer as StoreKit reports it, and whether this Apple account may take it.
/// A price fact, never an entitlement.
struct ProductIntroOffer: Sendable, Equatable {
    enum Unit: String, Sendable { case day, week, month, year }
    let unit: Unit
    let value: Int
    /// A free trial. Pay-as-you-go and pay-up-front offers are never shown as "free".
    let isFreeTrial: Bool
    /// `Product.SubscriptionInfo.isEligibleForIntroOffer` for the product's group.
    let isEligible: Bool
}

/// Every Apple call the Sync Unlock makes, and the App Store storefront read for Ultra. Live: `StoreKitAppStoreClient`.
/// Tests: `FakeAppStoreClient`. It contacts Apple and nothing else.
protocol AppStoreClient: Sendable {
    /// `AppTransaction.shared`. May contact Apple: call after an explicit Sync/Mac purchase tap,
    /// or for eligible held purchases/first-launch evidence. Never refreshes or restores the receipt.
    func checkAppPurchase() async -> AppPurchaseCheck
    /// `AppTransaction.refresh()` then `AppStore.sync()`. Both can show an App Store sign-in: call only on a tap.
    func restore() async -> AppPurchaseCheck
    /// The verified, unrevoked Sync Unlock StoreKit holds on the device (`Transaction.currentEntitlements`).
    /// No other product is returned.
    func currentUnlocks() async -> [OwnedUnlock]
    /// The latest verified Sync transaction for an owned request, revoked or not (`Transaction.latest(for:)`).
    func latestUnlock(productID: String) async -> OwnedUnlock?
    /// Verified Sync updates (`Transaction.updates`). Our client finishes each after yielding it,
    /// and never yields or finishes Mac/Pro. Normal RevenueCat completion may independently
    /// acknowledge Sync; verified current/latest records and the saved license support recovery.
    func transactionUpdates() -> AsyncStream<OwnedUnlock>
    /// Buys Sync Unlock only; an unowned request is unavailable without an Apple lookup.
    func purchase(productID: String) async -> UnlockPurchaseOutcome
    /// The localized price StoreKit reports, or nil when the product cannot be loaded.
    func displayPrice(productID: String) async -> String?
    /// The introductory offer of an auto-renewable subscription and this Apple account's eligibility for it, or nil
    /// when the product has none or cannot be loaded. Contacts Apple only. Pro's trial line.
    func introOffer(productID: String) async -> ProductIntroOffer?
    /// The App Store storefront's three-letter country code (`Storefront.current?.countryCode`, `"USA"` for the United States), or
    /// nil when StoreKit reports no storefront. Reads StoreKit only; never an entitlement.
    func storefrontCountryCode() async -> String?
}

extension OwnedUnlock: CustomStringConvertible, CustomDebugStringConvertible {
    /// Never includes the signed transaction: it is a proof our server accepts, and descriptions end up in logs.
    var description: String {
        "OwnedUnlock(\(productID), \(environment.rawValue), id \(transactionID), original \(originalTransactionID)\(isRevoked ? ", revoked" : ""))"
    }
    var debugDescription: String { description }
}

extension AppPurchaseCheck: CustomStringConvertible, CustomDebugStringConvertible {
    /// Never includes the signed `AppTransaction`.
    var description: String {
        switch self {
        case .verified(let environment, let date, _): "verified(\(environment.rawValue), \(date.ISO8601Format()))"
        case .unverified: "unverified"
        case .failed(let reason): "failed(\(reason))"
        }
    }
    var debugDescription: String { description }
}
