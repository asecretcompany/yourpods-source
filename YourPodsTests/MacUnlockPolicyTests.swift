import XCTest
@testable import YourPods

final class MacUnlockPolicyTests: XCTestCase {
    private let purchaseDate = Date(timeIntervalSince1970: 100)

    private func grant(productID: String = "com.yourpods.mac.unlock", environment: StoreEnvironment = .production,
                       verification: MacUnlockVerification = .verified, date: Date? = nil) -> MacUnlockGrant {
        MacUnlockGrant(productID: productID, purchaseDate: date ?? purchaseDate,
                       observedAt: Date(timeIntervalSince1970: 200), environment: environment, verification: verification)
    }

    func test_access_requiresExactMacGrant_andNeverAnotherPurchase() {
        for productID in ["com.yourpods.sync.unlock", "com.yourpods.pro.yearly", "", "unknown"] {
            XCTAssertFalse(MacUnlockPolicy.hasAccess(grant: grant(productID: productID), revocation: nil, channel: .appStore))
        }
        XCTAssertFalse(MacUnlockPolicy.hasAccess(grant: nil, revocation: nil, channel: .development))
    }

    func test_access_environmentChannelAndVerification_table() {
        let cases: [(StoreEnvironment, BuildChannel, Bool)] = [
            (.production, .appStore, true), (.production, .unknown, true),
            (.production, .testFlight, true), (.production, .development, true),
            (.sandbox, .unknown, false), (.sandbox, .appStore, false),
            (.sandbox, .testFlight, true), (.sandbox, .development, true),
            (.xcode, .appStore, false), (.xcode, .unknown, false),
            (.xcode, .testFlight, false), (.xcode, .development, false),
        ]
        for verification in [MacUnlockVerification.verified, .verifiedOnDevice] {
            for (environment, channel, expected) in cases {
                XCTAssertEqual(MacUnlockPolicy.hasAccess(
                    grant: grant(environment: environment, verification: verification), revocation: nil, channel: channel),
                    expected, "environment=\(environment) channel=\(channel) verification=\(verification)")
            }
        }
    }

    /// An App Store build that runs against the sandbox: there, and only there, a sandbox grant counts. A production grant
    /// is unaffected, and an Xcode one never counts.
    func test_access_aSandboxGrant_countsInAnAppStoreBuildOnlyWhileItRunsInTheSandbox() {
        let cases: [(StoreEnvironment, BuildChannel, Bool, Bool)] = [
            (.sandbox, .appStore, true, true), (.sandbox, .appStore, false, false),
            (.sandbox, .unknown, true, false), (.production, .appStore, true, true),
            (.xcode, .appStore, true, false),
        ]
        for (environment, channel, sandboxSession, expected) in cases {
            XCTAssertEqual(MacUnlockPolicy.hasAccess(grant: grant(environment: environment), revocation: nil, channel: channel,
                                                     appStoreSandboxSession: sandboxSession),
                           expected, "environment=\(environment) channel=\(channel) sandboxSession=\(sandboxSession)")
        }
    }

    func test_definitiveRefund_blocksPurchaseAtOrBeforeDate_butAllowsLaterRepurchase() {
        let revoked = MacUnlockRevocation(transactionID: "apple-transaction", revocationDate: purchaseDate)
        for (date, expected) in [(purchaseDate.addingTimeInterval(-1), false), (purchaseDate, false),
                                 (purchaseDate.addingTimeInterval(1), true)] {
            XCTAssertEqual(MacUnlockPolicy.hasAccess(grant: grant(date: date), revocation: revoked, channel: .unknown), expected)
        }
    }
}
