import Foundation
import StoreKit
import os

/// Passive Apple refund evidence only. RevenueCat owns Mac purchase delivery and completion.
///
/// Finding a refund walks every transaction the Apple account has made in this app, every renewal of a Pro
/// subscription included, and `MacUnlockPurchaseService` asks on every customer snapshot (launch, each delegate
/// refresh, identity transitions, restore). The Mac Unlock revocations found in one environment are therefore kept
/// for the life of the process, and dropped only when `Transaction.updates` reports a Mac Unlock revocation, which
/// is how a refund made while the app runs reaches this reader.
final class StoreKitMacUnlockRevocationReader: MacUnlockRevocationReading, Sendable {
    /// Every verified Mac Unlock revocation in the environment, or nil when the walk did not finish.
    typealias HistoryScan = @Sendable (StoreEnvironment) async -> [MacUnlockRevocation]?
    /// The stream of verified Mac Unlock revocations that arrive while the app runs.
    typealias UpdatesSource = @Sendable () -> AsyncStream<MacUnlockRevocation>

    private let scan: HistoryScan
    private let updates: UpdatesSource
    /// One walk per environment: concurrent callers join it, later callers reuse its answer.
    private let scans = OSAllocatedUnfairLock<[StoreEnvironment: Task<[MacUnlockRevocation]?, Never>]>(initialState: [:])

    /// - Parameters are seams: the defaults read StoreKit; tests count the walks.
    init(scan: @escaping HistoryScan = StoreKitMacUnlockRevocationReader.scanStoreKitHistory,
         updates: @escaping UpdatesSource = StoreKitMacUnlockRevocationReader.storeKitUpdates) {
        self.scan = scan
        self.updates = updates
    }

    func latestRevocation(environment: StoreEnvironment, transactionID: String? = nil) async -> MacUnlockRevocation? {
        guard environment != .xcode else { return nil }
        let id = transactionID.flatMap(MacUnlockGrant.canonicalTransactionID)
        guard transactionID == nil || id != nil else { return nil }
        guard let refunds = await revocations(in: environment), !Task.isCancelled else { return nil }
        var latest: MacUnlockRevocation?
        for refund in refunds where id == nil || refund.transactionID == id {
            if latest.map({ refund.revocationDate > $0.revocationDate }) ?? true { latest = refund }
        }
        return latest
    }

    /// The environment's Mac Unlock revocations. The walk is the environment filter's, so a production refund hidden
    /// behind a newer sandbox transaction is still found (`Transaction.latest(for:)` would miss it).
    private func revocations(in environment: StoreEnvironment) async -> [MacUnlockRevocation]? {
        let walk = scans.withLock { walks -> Task<[MacUnlockRevocation]?, Never> in
            if let existing = walks[environment] { return existing }
            let scan = self.scan
            let created = Task { await scan(environment) }
            walks[environment] = created
            return created
        }
        let result = await walk.value
        // A walk that did not finish is not an answer: forget it, so the next question walks again.
        if result == nil {
            scans.withLock { walks in if walks[environment] == walk { walks[environment] = nil } }
        }
        return result
    }

    /// A Mac Unlock revocation arrived: the environment's cached history no longer holds everything.
    private func forgetHistory(in environment: StoreEnvironment) {
        scans.withLock { $0[environment] = nil }
    }

    func revocations() -> AsyncStream<MacUnlockRevocation> {
        let source = updates()
        return AsyncStream { continuation in
            let task = Task { [weak self] in
                for await refund in source {
                    guard !Task.isCancelled else { break }
                    // Before it is delivered, so whoever reacts to it and asks again does not read the stale history.
                    self?.forgetHistory(in: refund.environment)
                    continuation.yield(refund)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func scanStoreKitHistory(_ environment: StoreEnvironment) async -> [MacUnlockRevocation]? {
        var found: [MacUnlockRevocation] = []
        // latest(for:) can hide a production refund behind a newer sandbox transaction.
        for await result in Transaction.all {
            guard !Task.isCancelled else { return nil }
            guard case .verified(let transaction) = result,
                  let refund = Self.revocation(transaction), refund.environment == environment else { continue }
            found.append(refund)
        }
        return found
    }

    private static func storeKitUpdates() -> AsyncStream<MacUnlockRevocation> {
        AsyncStream { continuation in
            let task = Task {
                for await result in Transaction.updates {
                    guard !Task.isCancelled else { break }
                    guard case .verified(let transaction) = result,
                          let refund = Self.revocation(transaction) else { continue }
                    continuation.yield(refund)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func revocation(_ transaction: Transaction) -> MacUnlockRevocation? {
        revocation(productID: transaction.productID, productType: transaction.productType,
                   ownership: transaction.ownershipType, environment: transaction.environment,
                   transactionID: transaction.id, revocationDate: transaction.revocationDate)
    }

    /// Value mapping shared by the real verified-transaction boundary and injected field tests.
    static func revocation(productID: String, productType: Product.ProductType,
                           ownership: Transaction.OwnershipType, environment: AppStore.Environment,
                           transactionID: UInt64, revocationDate: Date?) -> MacUnlockRevocation? {
        guard productID == MacUnlockPolicy.macUnlockProductID, productType == .nonConsumable,
              ownership == .purchased, let revocationDate else { return nil }
        let verifiedEnvironment: StoreEnvironment
        switch environment {
        case .production: verifiedEnvironment = .production
        case .sandbox: verifiedEnvironment = .sandbox
        default: return nil
        }
        return MacUnlockRevocation(transactionID: String(transactionID), revocationDate: revocationDate,
                                   environment: verifiedEnvironment)
    }
}
