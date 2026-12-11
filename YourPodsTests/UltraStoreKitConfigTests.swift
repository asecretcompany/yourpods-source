import XCTest
@testable import YourPods

/// The local StoreKit configuration (`YourPods.storekit`) carries both Ultra products, monthly and yearly, in the Pro subscription
/// group, above every Pro product, so a test or a local run can price and buy them. These tests read the file as JSON: they never start
/// a StoreKit session.
///
/// The App Store holds both Ultra products at one level. The local file cannot: with two subscriptions at one level, Xcode's StoreKit
/// testing loses the Pro trial, the Sync entitlement and purchases (`StoreKitAppStoreClientTests`, 2026-12-06). So locally yearly sits
/// one level below monthly, which buys the way the App Store's same-level move to a longer period does: it starts at the next renewal.
final class UltraStoreKitConfigTests: XCTestCase {

    private let groupID = "21500001"

    /// The two Ultra products, by their App Store ids. The ids are literals on purpose: they pin
    /// both the configuration file and `UltraPurchasePolicy.productID(for:)` to the App Store.
    private let ultraProducts: [(plan: UltraPlan, productID: String, period: String, price: String, referenceName: String, level: Int)] = [
        (.monthly, "com.asecretcompany.yourpods.ultra.monthly", "P1M", "1.00", "YourPods Ultra Monthly", 1),
        (.yearly, "com.asecretcompany.yourpods.ultra.yearly", "P1Y", "8.50", "YourPods Ultra Yearly", 2),
    ]

    private func subscriptions(inGroup id: String) throws -> [[String: Any]] {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "YourPods", withExtension: "storekit"),
                                "YourPods.storekit is not in the test bundle")
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let groups = try XCTUnwrap(root["subscriptionGroups"] as? [[String: Any]])
        let group = try XCTUnwrap(groups.first { $0["id"] as? String == id }, "no subscription group \(id)")
        return try XCTUnwrap(group["subscriptions"] as? [[String: Any]])
    }

    func test_ultraProduct_inConfig() throws {
        let all = try subscriptions(inGroup: groupID)
        for row in ultraProducts {
            XCTAssertEqual(UltraPurchasePolicy.productID(for: row.plan), row.productID, "\(row.plan): the code's product id")
            let matches = all.filter { $0["productID"] as? String == row.productID }
            XCTAssertEqual(matches.count, 1, "exactly one \(row.productID) in group \(groupID)")
            guard let product = matches.first else { continue }

            XCTAssertEqual(product["groupNumber"] as? Int, row.level, row.productID)
            XCTAssertEqual(product["recurringSubscriptionPeriod"] as? String, row.period, row.productID)
            XCTAssertEqual(product["displayPrice"] as? String, row.price, row.productID)
            XCTAssertEqual(product["familyShareable"] as? Bool, false, row.productID)
            XCTAssertEqual(product["type"] as? String, "RecurringSubscription", row.productID)
            XCTAssertEqual(product["subscriptionGroupID"] as? String, groupID, row.productID)
            XCTAssertEqual(product["referenceName"] as? String, row.referenceName, row.productID)
            let localizations = try XCTUnwrap(product["localizations"] as? [[String: Any]], row.productID)
            let english = try XCTUnwrap(localizations.first { $0["locale"] as? String == "en_US" }, row.productID)
            XCTAssertEqual(english["displayName"] as? String, "YourPods Ultra", row.productID)
            XCTAssertEqual(english["description"] as? String, "Pro plus AI summaries and chapters", row.productID)
            // No introductory offer, so no trial: the key is absent or null.
            XCTAssertTrue(product["introductoryOffer"] == nil || product["introductoryOffer"] is NSNull,
                          "\(row.productID) has no introductory offer")
        }

        // Ultra is the top of the group: every other subscription ranks below both Ultra products.
        let ultraIDs = Set(ultraProducts.map(\.productID))
        let lowestUltraLevel = ultraProducts.map(\.level).max() ?? 0
        for other in all where !ultraIDs.contains(other["productID"] as? String ?? "") {
            let groupNumber = other["groupNumber"] as? Int
            XCTAssertTrue((groupNumber ?? 0) > lowestUltraLevel,
                          "\(other["productID"] as? String ?? "?") groupNumber \(groupNumber.map(String.init) ?? "nil")")
        }
    }

    /// Every subscription in the group has a level of its own: two at one level break Xcode's StoreKit testing for the whole file.
    func test_noTwoSubscriptions_shareALevel() throws {
        let levels = try subscriptions(inGroup: groupID).map { ($0["productID"] as? String ?? "?", $0["groupNumber"] as? Int) }
        let shared = Dictionary(grouping: levels, by: { $0.1 }).filter { $0.value.count > 1 }
        XCTAssertTrue(shared.isEmpty, "subscriptions sharing a level: \(shared.mapValues { $0.map(\.0) })")
    }
}
