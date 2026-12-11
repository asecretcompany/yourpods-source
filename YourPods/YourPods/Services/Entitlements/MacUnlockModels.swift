import Foundation

/// Mac-specific purchase metadata. RevenueCat customer data is never a direct Apple Sync proof.
struct MacUnlockOffer: Sendable, Equatable {
    let displayPrice: String
}

enum MacUnlockVerification: String, Codable, Sendable {
    case verified
    case verifiedOnDevice
}

struct MacUnlockGrant: Codable, Sendable, Equatable {
    let productID: String
    let purchaseDate: Date
    let observedAt: Date
    let environment: StoreEnvironment
    let verification: MacUnlockVerification
    var storeTransactionID: String? = nil

    static func canonicalTransactionID(_ raw: String) -> String? {
        guard !raw.isEmpty, raw.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let value = UInt64(raw) else { return nil }
        return String(value)
    }
}

/// Suppression identities only: no purchase history or account information is retained.
struct MacUnlockTransactionKey: Codable, Hashable, Sendable {
    let environment: StoreEnvironment
    let transactionID: String

    init?(transactionID: String, environment: StoreEnvironment) {
        guard environment != .xcode, let id = MacUnlockGrant.canonicalTransactionID(transactionID) else { return nil }
        self.environment = environment
        self.transactionID = id
    }
}

/// Definitive verified Apple evidence suppresses stale grants; absence does not revoke.
struct MacUnlockRevocation: Codable, Sendable, Equatable {
    let transactionID: String
    let revocationDate: Date
    let environment: StoreEnvironment

    init(transactionID: String, revocationDate: Date, environment: StoreEnvironment = .production) {
        self.transactionID = transactionID
        self.revocationDate = revocationDate
        self.environment = environment
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        transactionID = try c.decode(String.self, forKey: .transactionID)
        revocationDate = try c.decode(Date.self, forKey: .revocationDate)
        // Native Mac licenses have not shipped. Preserve the old refund slot conservatively.
        environment = try c.decodeIfPresent(StoreEnvironment.self, forKey: .environment) ?? .production
    }
}

enum MacUnlockPurchaseOutcome: Sendable, Equatable {
    case unlocked
    case pending
    case cancelled
    case unavailable
    case failed(String)
}

enum MacUnlockRestoreOutcome: Sendable, Equatable {
    case restored
    case noPurchase
    case failed(String)
}


@MainActor
protocol MacUnlockStateProviding: AnyObject {
    var macUnlocked: Bool { get }
    var channel: BuildChannel { get }
    var macUnlockRevision: UInt64 { get }
}

extension MacUnlockStateProviding {
    var macUnlockRevision: UInt64 { 0 }
}

@MainActor
protocol MacUnlockPurchaseProviding: MacUnlockStateProviding {
    func macUnlockOffer() async throws -> MacUnlockOffer?
    func buyMacUnlock() async -> MacUnlockPurchaseOutcome
    func restoreMacUnlock() async -> MacUnlockRestoreOutcome
}

protocol MacUnlockRevocationReading: Sendable {
    func latestRevocation(environment: StoreEnvironment, transactionID: String?) async -> MacUnlockRevocation?
    func revocations() -> AsyncStream<MacUnlockRevocation>
}

extension EntitlementStore: MacUnlockStateProviding {}
