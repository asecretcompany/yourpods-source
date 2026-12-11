import Foundation
import os

private let logger = Logger(subsystem: "com.yourpods", category: "sync-setup")

/// The Pro products and the early-adopter card date.
enum ProOfferPolicy {
    /// The standard yearly Pro subscription (App Store Connect). RevenueCat offering `default`.
    static let standardProductID = "com.asecretcompany.yourpods.pro.yearly"
    /// The early-adopter yearly Pro subscription. RevenueCat offering `early_adopter`.
    static let earlyAdopterProductID = "com.asecretcompany.yourpods.pro.early"

    /// Until this date the YourPods card shows someone with no account the early-adopter price. It mirrors the server's
    /// early-adopter cutoff, which stamps eligibility at sign-up, so the price is kept for life. After a sign-in the
    /// server's `earlyAdopterPricingEligible` decides, through RevenueCat's offering, as before.
    ///
    /// Placeholder: the official App Store build sets the real date. This source carries the Unix epoch, so the card
    /// always shows the standard product.
    static let earlyAdopterCardCutoff = Date(timeIntervalSince1970: 0)

    /// The product whose price the card shows to someone with no YourPods account.
    static func cardProductID(now: Date) -> String {
        now < earlyAdopterCardCutoff ? earlyAdopterProductID : standardProductID
    }
}

/// What the YourPods card and the Pro sheet show about Pro before a sign-in. Read from Apple only.
struct ProCardOffer: Equatable, Sendable {
    /// StoreKit's localized price.
    let price: String
    /// The early-adopter product's price, kept for as long as the subscription runs.
    let isEarlyAdopterPrice: Bool
    /// The free trial to show, or nil when there is none or this Apple account is not eligible.
    let trial: ProductIntroOffer?
}

extension ProductIntroOffer {
    /// The trial's length in the system's own words ("7 days", "1 month"), so no plural rule lives in our catalog.
    /// A week is said in days, as the design does ("7 days free").
    var localizedDuration: String {
        var length = DateComponents()
        switch unit {
        case .day: length.day = value
        case .week: length.day = value * 7
        case .month: length.month = value
        case .year: length.year = value
        }
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.allowedUnits = [.day, .month, .year]
        formatter.maximumUnitCount = 1
        return formatter.string(from: length) ?? ""
    }
}

extension EntitlementStore {
    /// Pro's price and trial for someone with no YourPods account: the early-adopter product until
    /// `ProOfferPolicy.earlyAdopterCardCutoff`, the standard one after. StoreKit only: RevenueCat does not run before
    /// a sign-in. Nil when StoreKit has no price.
    func proCardOffer(now: Date = Date()) async -> ProCardOffer? {
        let productID = ProOfferPolicy.cardProductID(now: now)
        guard let price = await appStore.displayPrice(productID: productID) else {
            logger.info("⟦setup⟧ no StoreKit price for \(productID, privacy: .public): the Pro line falls back to its no-price wording")
            return nil
        }
        let trial = await proTrial(productID: productID)
        return ProCardOffer(price: price, isEarlyAdopterPrice: productID == ProOfferPolicy.earlyAdopterProductID,
                            trial: trial)
    }

    /// Ultra's price for the plan screen's card: StoreKit's, for the Ultra product, because RevenueCat does not run before a sign-in.
    /// Nil when StoreKit has no price.
    func ultraCardPrice() async -> String? {
        guard let price = await appStore.displayPrice(productID: UltraPurchasePolicy.productID) else {
            logger.info("⟦setup⟧ no StoreKit price for \(UltraPurchasePolicy.productID, privacy: .public): no Ultra card")
            return nil
        }
        return price
    }

    /// The free trial this Apple account may take on `productID`, or nil. The trial line appears only when the store
    /// reports a free introductory offer and says the user is eligible.
    func proTrial(productID: String) async -> ProductIntroOffer? {
        guard let offer = await appStore.introOffer(productID: productID) else {
            logger.debug("⟦setup⟧ no introductory offer for \(productID, privacy: .public): no trial line")
            return nil
        }
        guard offer.isFreeTrial, offer.isEligible else {
            logger.debug("⟦setup⟧ introductory offer for \(productID, privacy: .public) is not a trial this account can take (free \(offer.isFreeTrial, privacy: .public), eligible \(offer.isEligible, privacy: .public)): no trial line")
            return nil
        }
        return offer
    }
}
