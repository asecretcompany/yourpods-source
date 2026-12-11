import StoreKit
import Synchronization
import XCTest
@testable import YourPods

final class SyncUnlockPolicyTests: XCTestCase {

    // MARK: - Policy constants

    func test_productIDs_areExact() {
        XCTAssertEqual(SyncUnlockPolicy.syncUnlockProductID, "com.yourpods.sync.unlock")
        XCTAssertEqual(SyncUnlockPolicy.macUnlockProductID, "com.yourpods.mac.unlock")
    }

    /// StoreKit delivers every transaction of the app, Pro subscriptions included, and RevenueCat owns those.
    /// Only Sync Unlock may be yielded and finished by the custom client.
    func test_directOwner_isSyncOnly() {
        let cases: [(productID: String, owned: Bool)] = [
            (SyncUnlockPolicy.syncUnlockProductID, true),
            (SyncUnlockPolicy.macUnlockProductID, false),
            ("com.yourpods.pro.yearly", false),
            ("com.yourpods.pro.early", false),
            ("", false), // EDGE: an empty id is nobody's
        ]
        for c in cases {
            XCTAssertEqual(SyncUnlockPolicy.ownsTransaction(productID: c.productID), c.owned, "productID=\(c.productID)")
        }
    }

    /// The live client cannot be driven on the iOS 26 simulator (`StoreKitAppStoreClientTests` skips there) and the
    /// live client's Sync-only filters cannot be driven with a Pro transaction from the local StoreKit file, so this
    /// pins the order in the source: ownership is decided before a transaction is yielded or finished, and
    /// `currentUnlocks()` never hands the store a foreign JWS.
    func test_liveClient_decidesOwnershipBeforeYieldingOrFinishing() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Services/Entitlements/StoreKitAppStoreClient.swift")
        let source = try String(contentsOf: url, encoding: .utf8)

        func body(from start: String, to end: String) throws -> Substring {
            let from = try XCTUnwrap(source.range(of: start), "missing: \(start)")
            let to = try XCTUnwrap(source.range(of: end, range: from.upperBound..<source.endIndex), "missing: \(end)")
            return source[from.lowerBound..<to.lowerBound]
        }

        let updates = try body(from: "func transactionUpdates()", to: "func purchase(productID:")
        let owns = try XCTUnwrap(updates.range(of: "SyncUnlockPolicy.ownsTransaction("), "transactionUpdates() must filter by owner")
        let yield = try XCTUnwrap(updates.range(of: "continuation.yield("))
        let finish = try XCTUnwrap(updates.range(of: "transaction.finish()"))
        XCTAssertLessThan(owns.lowerBound, yield.lowerBound, "a foreign transaction must never be yielded")
        XCTAssertLessThan(owns.lowerBound, finish.lowerBound, "a foreign transaction must never be finished")
        XCTAssertEqual(updates.components(separatedBy: "transaction.finish()").count - 1, 1)

        let current = try body(from: "func currentUnlocks()", to: "func latestUnlock(productID:")
        XCTAssertNotNil(current.range(of: "SyncUnlockPolicy.ownsTransaction("), "currentUnlocks() must return only our Sync product")
    }

    func test_liveClient_admitsOwnedRequestsBeforeQuerying_andChecksReturnedSKU() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent(
            "YourPods/YourPods/Services/Entitlements/StoreKitAppStoreClient.swift"), encoding: .utf8)
        for (signature, end, query) in [
            ("func latestUnlock(productID:", "func transactionUpdates()", "Transaction.latest(for:"),
            ("func purchase(productID:", "func displayPrice(productID:", "Product.products(for:")
        ] {
            let start = try XCTUnwrap(source.range(of: signature))
            let stop = try XCTUnwrap(source.range(of: end, range: start.upperBound..<source.endIndex))
            let body = source[start.lowerBound..<stop.lowerBound]
            let admission = try XCTUnwrap(body.range(of: "guard SyncUnlockPolicy.ownsTransaction(productID: productID)"),
                                          "\(signature) must reject a foreign request before lookup")
            let lookup = try XCTUnwrap(body.range(of: query))
            XCTAssertLessThan(admission.lowerBound, lookup.lowerBound)
            if signature.hasPrefix("func latest") {
                let matchingSKU = try XCTUnwrap(body.range(of: "transaction.productID == productID"))
                let mapped = try XCTUnwrap(body.range(of: "Self.unlock("))
                XCTAssertLessThan(matchingSKU.lowerBound, mapped.lowerBound, "latest must not return a foreign signed proof")
            } else {
                XCTAssertTrue(body.contains("Self.completeVerifiedPurchase("), "live purchase must use the tested completion boundary")
                XCTAssertEqual(body.components(separatedBy: "await transaction.finish()").count - 1, 1,
                               "the sole purchase finish is passed to the tested completion boundary")
                XCTAssertTrue(body.contains("finish: { await transaction.finish() }"))
            }
        }
    }

    func test_verifiedPurchase_finishesOnlyTheRequestedOwnedSyncSKU() async {
        let cases: [(requested: String, returned: String, succeeds: Bool)] = [
            ("com.yourpods.sync.unlock", "com.yourpods.sync.unlock", true),
            ("com.yourpods.sync.unlock", "com.yourpods.mac.unlock", false),
            ("com.yourpods.sync.unlock", "com.yourpods.pro.yearly", false),
            ("com.yourpods.sync.unlock", "unknown", false),
            ("com.yourpods.mac.unlock", "com.yourpods.mac.unlock", false),
            ("com.yourpods.mac.unlock", "com.yourpods.sync.unlock", false),
            ("com.yourpods.pro.yearly", "com.yourpods.sync.unlock", false),
            ("unknown", "com.yourpods.sync.unlock", false),
        ]
        for c in cases {
            let finishes = Mutex(0)
            let unlock = OwnedUnlock(productID: c.returned, environment: .production,
                                     transactionID: 1, originalTransactionID: 1, isRevoked: false, jws: "signed-proof")
            let result = await StoreKitAppStoreClient.completeVerifiedPurchase(
                unlock, requestedProductID: c.requested, finish: { finishes.withLock { $0 += 1 } })
            if c.succeeds {
                XCTAssertEqual(result, .purchased(unlock))
            } else if case .failed = result {
                // A verified but unexpected SKU is a failed result, never access or a foreign JWS.
            } else {
                XCTFail("unexpected result \(result) for request=\(c.requested) returned=\(c.returned)")
            }
            XCTAssertEqual(finishes.withLock { $0 }, c.succeeds ? 1 : 0,
                           "request=\(c.requested) returned=\(c.returned)")
        }
    }

    /// The public source carries a placeholder cutoff (the Unix epoch); the official build sets the real one. Either way
    /// it is never `distantFuture`, which would make every new download a pre-free buyer for good.
    func test_goFreeCutoff_isThePublicPlaceholder_neverDistantFuture() {
        XCTAssertEqual(SyncUnlockPolicy.goFreeCutoff, Date(timeIntervalSince1970: 0))
        XCTAssertNotEqual(SyncUnlockPolicy.goFreeCutoff, .distantFuture)
    }

    // MARK: - Build channel

    private struct Receipt: AppStoreReceiptLocating {
        let appStoreReceiptURL: URL?
    }

    private struct Signature: MacDistributionSignatureReading {
        let distributionSignature: MacDistributionSignature
    }

    func test_channel_table() {
        let sandbox = Receipt(appStoreReceiptURL: URL(fileURLWithPath: "/x/StoreKit/sandboxReceipt"))
        let production = Receipt(appStoreReceiptURL: URL(fileURLWithPath: "/x/StoreKit/receipt"))
        let none = Receipt(appStoreReceiptURL: nil)
        let testFlightSigned = Signature(distributionSignature: .testFlight)
        let appStoreSigned = Signature(distributionSignature: .appStore)
        let otherSigned = Signature(distributionSignature: .other)
        let cases: [(debug: Bool, platform: SyncPlatform, receipt: Receipt, signature: Signature, expected: BuildChannel)] = [
            (true, .iOS, production, otherSigned, .development),
            (true, .mac, production, testFlightSigned, .development),
            (false, .iOS, sandbox, otherSigned, .testFlight),
            (false, .iOS, production, otherSigned, .appStore),
            (false, .iOS, none, otherSigned, .unknown),
            (false, .iOSAppOnMac, sandbox, otherSigned, .testFlight),
            // The native Mac app's receipt is named `receipt` in TestFlight and the App Store alike, so its
            // channel comes from the certificate Apple signed it with. Measured 2026-10-14: a TestFlight
            // build carries the TestFlight Beta Distribution field and App Store apps the Mac App Store one.
            (false, .mac, production, testFlightSigned, .testFlight),
            (false, .mac, production, appStoreSigned, .appStore),
            // EDGE: a Developer ID, ad-hoc or gate build says nothing; a verified AppTransaction settles it later.
            (false, .mac, sandbox, otherSigned, .unknown),
            (false, .mac, production, otherSigned, .unknown),
            // EDGE: the signature decides only for the native Mac app; iOS keeps its receipt rule.
            (false, .iOS, production, testFlightSigned, .appStore),
        ]
        for c in cases {
            XCTAssertEqual(
                BuildChannelProbe.channel(isDebugBuild: c.debug, platform: c.platform, receipt: c.receipt,
                                          signature: c.signature),
                c.expected, "debug=\(c.debug) platform=\(c.platform) signature=\(c.signature.distributionSignature) receipt=\(String(describing: c.receipt.appStoreReceiptURL))")
        }
    }

    /// The requirement strings are the whole of the live reader; a typo in an OID makes every Mac build `.unknown`.
    func test_macSignatureRequirements_nameApplesDistributionCertificateFields() {
        XCTAssertEqual(MacDistributionSignature.testFlightRequirement,
                       "anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.25.1] exists")
        XCTAssertEqual(MacDistributionSignature.appStoreRequirement,
                       "anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.9] exists")
    }

    func test_bundleMain_conformsWithoutAWarning_andNamesAReceiptOrNone() {
        // Compiles only if `Bundle` conforms. The build log of this task is checked for a deprecation warning (Step 4).
        let locator: AppStoreReceiptLocating = Bundle.main
        _ = locator.appStoreReceiptURL
    }

    // MARK: - StoreKit environment mapping

    /// `.production` decides whether a purchase counts in an App Store build; a wrong arm would lock every buyer.
    func test_storeEnvironment_mapsStoreKit_andFallsBackToSandbox() {
        XCTAssertEqual(StoreEnvironment(AppStore.Environment.production), .production)
        XCTAssertEqual(StoreEnvironment(AppStore.Environment.sandbox), .sandbox)
        XCTAssertEqual(StoreEnvironment(AppStore.Environment.xcode), .xcode)
        XCTAssertEqual(StoreEnvironment(AppStore.Environment(rawValue: "Future")), .sandbox)
    }

    // MARK: - Logs never carry a signed proof

    func test_descriptions_neverContainTheJWS() {
        let unlock = OwnedUnlock(productID: SyncUnlockPolicy.syncUnlockProductID, environment: .production,
                                 transactionID: 1, originalTransactionID: 1, isRevoked: false, jws: "SECRET-JWS")
        let check = AppPurchaseCheck.verified(environment: .production, originalPurchaseDate: Date(timeIntervalSince1970: 0), jws: "SECRET-JWS")
        for text in [String(describing: unlock), String(reflecting: unlock),
                     String(describing: UnlockPurchaseOutcome.purchased(unlock)), String(reflecting: UnlockPurchaseOutcome.purchased(unlock)),
                     String(describing: check), String(reflecting: check), "\(unlock)", "\(check)"] {
            XCTAssertFalse(text.contains("SECRET-JWS"), text)
        }
    }
}
