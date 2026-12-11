import Foundation

/// Mac grants are independent of Sync, Pro, paid-app history and testing feature overrides.
enum MacUnlockPolicy {
    static let macUnlockProductID = "com.yourpods.mac.unlock"

    /// Whether `grant` gives Mac Extras in this binary. A sandbox grant counts in TestFlight and Xcode builds, and in an App Store
    /// build only while `appStoreSandboxSession`.
    static func hasAccess(grant: MacUnlockGrant?, revocation: MacUnlockRevocation?, channel: BuildChannel,
                          appStoreSandboxSession: Bool = false, revokedTransactions: [MacUnlockTransactionKey: Date] = [:]) -> Bool {
        guard let grant, grant.productID == macUnlockProductID,
              grant.verification == .verified || grant.verification == .verifiedOnDevice else { return false }
        let grantID = grant.storeTransactionID.flatMap(MacUnlockGrant.canonicalTransactionID)
        if let grantID, let key = MacUnlockTransactionKey(transactionID: grantID, environment: grant.environment),
           revokedTransactions[key] != nil { return false }
        if grantID == nil && revokedTransactions.contains(where: {
            $0.key.environment == grant.environment && grant.purchaseDate <= $0.value
        }) { return false }
        if let revocation, revocation.environment == grant.environment {
            if let grantID, let refundID = MacUnlockGrant.canonicalTransactionID(revocation.transactionID) {
                if grantID == refundID { return false }
            } else if grant.purchaseDate <= revocation.revocationDate { return false }
        }
        switch grant.environment {
        case .production: return true
        case .sandbox: return channel == .testFlight || channel == .development || (channel == .appStore && appStoreSandboxSession)
        case .xcode: return false
        }
    }
}
