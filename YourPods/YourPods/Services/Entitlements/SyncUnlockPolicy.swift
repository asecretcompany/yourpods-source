import Foundation

/// Product ids and the go-free cutoff for the Sync Unlock.
enum SyncUnlockPolicy {
    /// The one-time Sync Unlock: non-consumable, Family Sharing on. Never attach it to a RevenueCat
    /// entitlement: the server's webhook drops its events only while it has none.
    static let syncUnlockProductID = "com.yourpods.sync.unlock"

    /// Compatibility alias only: Mac grant authority is independent and RevenueCat-backed.
    static let macUnlockProductID = MacUnlockPolicy.macUnlockProductID

    /// Whether this transaction belongs to our direct Sync purchase client. Mac Unlock and Pro
    /// use RevenueCat; our custom client never yields or finishes either product. Normal SDK
    /// completion can independently acknowledge Sync without changing its Apple grant authority.
    static func ownsTransaction(productID: String) -> Bool {
        productID == syncUnlockProductID
    }

    /// Cutoff C. An App Store purchase of the paid app dated before this makes the
    /// user a pre-free buyer (source L1). Both this and the server count a purchase strictly before it.
    ///
    /// Placeholder: the official App Store build sets the real cutoff, as it does its API keys. This source carries
    /// the Unix epoch, so no purchase counts as pre-free; a build you run from Xcode unlocks sync with a local StoreKit
    /// test purchase instead (see CONTRIBUTING.md). Never `Date.distantFuture`: a verified L1 is saved for good, so a
    /// far-future cutoff would give every new download permanent free sync with no way back.
    static let goFreeCutoff = Date(timeIntervalSince1970: 0)
}
