import XCTest
@testable import YourPods

final class MacUnlockTransactionOwnershipGuardTests: XCTestCase {
    func test_passiveReaderCannotPublishProofGrantPurchaseOrFinish() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Services/Entitlements/StoreKitMacUnlockRevocationReader.swift"), encoding: .utf8)
        for forbidden in ["transaction.finish(", "jwsRepresentation", "OwnedUnlock(", "recordMacGrant(", "AppStore.sync(", ".purchase("] {
            XCTAssertFalse(source.contains(forbidden), "passive reader must not invoke \(forbidden)")
        }
        XCTAssertTrue(source.contains("case .verified"), "actual Apple results must be verification gated")
        XCTAssertTrue(source.contains("Transaction.all"), "environment lookup must search verified same-environment history")
    }
    func test_directAppleOwnerStillRejectsMacAndPro() {
        XCTAssertTrue(SyncUnlockPolicy.ownsTransaction(productID: "com.yourpods.sync.unlock"))
        XCTAssertFalse(SyncUnlockPolicy.ownsTransaction(productID: "com.yourpods.mac.unlock"))
        XCTAssertFalse(SyncUnlockPolicy.ownsTransaction(productID: "pro_yearly"))
    }
}
