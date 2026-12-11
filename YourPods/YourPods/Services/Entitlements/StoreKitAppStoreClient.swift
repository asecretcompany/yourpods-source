import Foundation
import StoreKit
import os

/// The live `AppStoreClient`: StoreKit 2 only. It contacts Apple and nothing else.
struct StoreKitAppStoreClient: AppStoreClient {
    private static let logger = Logger(subsystem: "com.yourpods", category: "entitlements")

    func checkAppPurchase() async -> AppPurchaseCheck {
        do {
            return Self.map(try await AppTransaction.shared)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    func restore() async -> AppPurchaseCheck {
        let check: AppPurchaseCheck
        do {
            check = Self.map(try await AppTransaction.refresh())
        } catch {
            check = .failed(error.localizedDescription)
        }
        do {
            try await AppStore.sync()
        } catch {
            // The App Store record above still stands; held purchases are re-read by the caller.
            Self.logger.error("⟦unlock⟧ AppStore.sync failed: \(error.localizedDescription, privacy: .public)")
        }
        return check
    }

    func currentUnlocks() async -> [OwnedUnlock] {
        var owned: [OwnedUnlock] = []
        for await result in Transaction.currentEntitlements {
            switch result {
            case .verified(let transaction):
                guard transaction.productType == .nonConsumable,
                      SyncUnlockPolicy.ownsTransaction(productID: transaction.productID) else { continue }
                owned.append(Self.unlock(transaction, jws: result.jwsRepresentation))
            case .unverified(_, let error):
                Self.logger.error("⟦unlock⟧ unverified transaction ignored: \(error.localizedDescription, privacy: .public)")
            }
        }
        return owned
    }

    func latestUnlock(productID: String) async -> OwnedUnlock? {
        guard SyncUnlockPolicy.ownsTransaction(productID: productID) else { return nil }
        guard let result = await Transaction.latest(for: productID) else { return nil }
        switch result {
        case .verified(let transaction):
            guard transaction.productID == productID, transaction.productType == .nonConsumable else { return nil }
            return Self.unlock(transaction, jws: result.jwsRepresentation)
        case .unverified(_, let error):
            Self.logger.error("⟦unlock⟧ unverified transaction ignored: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func transactionUpdates() -> AsyncStream<OwnedUnlock> {
        AsyncStream { continuation in
            let task = Task {
                for await result in Transaction.updates {
                    guard case .verified(let transaction) = result else {
                        Self.logger.error("⟦unlock⟧ unverified transaction update ignored")
                        continue
                    }
                    // Our client processes only Sync. Mac and Pro are left to RevenueCat, whose
                    // normal completion may independently acknowledge Sync as well. Access/proof
                    // recovery therefore uses verified current/latest records, not unfinished delivery.
                    guard SyncUnlockPolicy.ownsTransaction(productID: transaction.productID) else {
                        Self.logger.debug("⟦unlock⟧ transaction for \(transaction.productID, privacy: .public) left for its owner")
                        continue
                    }
                    continuation.yield(Self.unlock(transaction, jws: result.jwsRepresentation))
                    // Finished after yielding. StoreKit keeps a finished non-consumable in
                    // currentEntitlements, so a crash in between is recovered by the next launch's refresh.
                    await transaction.finish()
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func purchase(productID: String) async -> UnlockPurchaseOutcome {
        guard SyncUnlockPolicy.ownsTransaction(productID: productID) else { return .unavailable }
        do {
            guard let product = try await Product.products(for: [productID]).first,
                  product.id == productID, product.type == .nonConsumable else {
                Self.logger.error("⟦unlock⟧ product \(productID, privacy: .public) not available")
                return .unavailable
            }
            switch try await product.purchase() {
            case .success(let result):
                switch result {
                case .verified(let transaction):
                    return await Self.completeVerifiedPurchase(
                        Self.unlock(transaction, jws: result.jwsRepresentation), requestedProductID: productID,
                        finish: { await transaction.finish() })
                case .unverified(_, let error):
                    Self.logger.error("⟦unlock⟧ unverified transaction ignored: \(error.localizedDescription, privacy: .public)")
                    return .failed("unverified")
                }
            case .pending:
                return .pending
            case .userCancelled:
                return .cancelled
            @unknown default:
                return .failed("unknown purchase result")
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Verification alone does not prove ownership: check the requested and returned SKU before
    /// acknowledging delivery. Foreign verified transactions never return their proof or get finished.
    static func completeVerifiedPurchase(_ unlock: OwnedUnlock, requestedProductID: String,
                                         finish: @Sendable () async -> Void) async -> UnlockPurchaseOutcome {
        guard SyncUnlockPolicy.ownsTransaction(productID: requestedProductID),
              unlock.productID == requestedProductID else { return .failed("unexpected transaction") }
        await finish()
        return .purchased(unlock)
    }

    func displayPrice(productID: String) async -> String? {
        do {
            return try await Product.products(for: [productID]).first?.displayPrice
        } catch {
            Self.logger.error("⟦unlock⟧ price for \(productID, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func introOffer(productID: String) async -> ProductIntroOffer? {
        do {
            guard let product = try await Product.products(for: [productID]).first,
                  let subscription = product.subscription,
                  let offer = subscription.introductoryOffer else {
                Self.logger.debug("⟦unlock⟧ \(productID, privacy: .public) has no introductory offer to read")
                return nil
            }
            let eligible = await subscription.isEligibleForIntroOffer
            return ProductIntroOffer(unit: ProductIntroOffer.Unit(offer.period.unit), value: offer.period.value,
                                     isFreeTrial: offer.paymentMode == .freeTrial, isEligible: eligible)
        } catch {
            Self.logger.error("⟦unlock⟧ intro offer for \(productID, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func storefrontCountryCode() async -> String? {
        await Storefront.current?.countryCode
    }

    private static func map(_ result: VerificationResult<AppTransaction>) -> AppPurchaseCheck {
        switch result {
        case .verified(let transaction):
            return .verified(environment: StoreEnvironment(transaction.environment),
                             originalPurchaseDate: transaction.originalPurchaseDate,
                             jws: result.jwsRepresentation)
        case .unverified:
            return .unverified
        }
    }

    private static func unlock(_ transaction: Transaction, jws: String) -> OwnedUnlock {
        OwnedUnlock(productID: transaction.productID, environment: StoreEnvironment(transaction.environment),
                    transactionID: transaction.id, originalTransactionID: transaction.originalID,
                    isRevoked: transaction.revocationDate != nil, jws: jws)
    }
}

extension StoreEnvironment {
    /// Maps StoreKit's environment. An environment Apple adds later is treated as the sandbox, so it
    /// never counts in an App Store build.
    init(_ environment: AppStore.Environment) {
        switch environment {
        case .production: self = .production
        case .xcode: self = .xcode
        default: self = .sandbox
        }
    }
}

extension ProductIntroOffer.Unit {
    /// Maps StoreKit's period unit. A unit Apple adds later reads as days, the smallest.
    init(_ unit: Product.SubscriptionPeriod.Unit) {
        switch unit {
        case .day: self = .day
        case .week: self = .week
        case .month: self = .month
        case .year: self = .year
        @unknown default: self = .day
        }
    }
}
