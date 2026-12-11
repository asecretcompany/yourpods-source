import Foundation
import RevenueCat

/// Mac purchase authority projects verified SDK data into the independent local license store.
/// Construction does not configure RevenueCat or contact Apple.
@MainActor
final class MacUnlockPurchaseService: MacUnlockPurchaseProviding {
    private static let offeringID = "mac_unlock"
    private static let entitlementID = "mac_unlock"
    private let store: EntitlementStore
    private let session: any RevenueCatSessionProviding
    private let revocations: any MacUnlockRevocationReading
    private var cachedPackage: (context: RevenueCatPurchaseContext, package: Package)?
    private var latestSnapshot: (context: RevenueCatPurchaseContext, date: Date)?
    private var listener: Task<Void, Never>?
    private var active = true
    private var lifecycle: UInt64 = 0
    /// Shared across successive sheets; stop invalidates publication without freeing held SDK work.
    private var explicitOperation: UUID?

    init(store: EntitlementStore, session: any RevenueCatSessionProviding,
         revocations: any MacUnlockRevocationReading) {
        self.store = store
        self.session = session
        self.revocations = revocations
    }

    var macUnlocked: Bool { store.macUnlocked }
    var channel: BuildChannel { store.channel }
    var macUnlockRevision: UInt64 { store.macUnlockRevision }

    func macUnlockOffer() async throws -> MacUnlockOffer? {
        active = true
        cachedPackage = nil
        let epoch = lifecycle
        let context = try await session.prepareMacPurchaseSession()
        try requireCurrent(context, epoch: epoch)
        await store.settleBuildChannelIfNeeded()
        try requireCurrent(context, epoch: epoch)
        let offerings = try await session.offerings(in: context)
        try requireCurrent(context, epoch: epoch)
        guard let offering = offerings.all[Self.offeringID], offering.identifier == Self.offeringID,
              let package = offering.lifetime,
              package.presentedOfferingContext.offeringIdentifier == Self.offeringID,
              Self.acceptsPackage(identifier: package.identifier, type: package.packageType,
                                  productID: package.storeProduct.productIdentifier,
                                  productType: package.storeProduct.productType) else { return nil }
        cachedPackage = (context, package)
        return MacUnlockOffer(displayPrice: package.storeProduct.localizedPriceString)
    }

    private func requireCurrent(_ context: RevenueCatPurchaseContext, epoch: UInt64) throws {
        try Task.checkCancellation()
        guard active, lifecycle == epoch, session.isCurrent(context) else { throw SubscriptionError.staleSession }
    }

    func buyMacUnlock() async -> MacUnlockPurchaseOutcome {
        guard explicitOperation == nil else { return .unavailable }
        let operation = UUID()
        explicitOperation = operation
        defer { if explicitOperation == operation { explicitOperation = nil } }
        active = true
        let epoch = lifecycle
        do {
            let context = try await session.prepareMacPurchaseSession()
            try requireCurrent(context, epoch: epoch)
            await store.settleBuildChannelIfNeeded()
            try requireCurrent(context, epoch: epoch)
            if cachedPackage?.context != context {
                _ = try await macUnlockOffer()
            }
            try requireCurrent(context, epoch: epoch)
            guard let cachedPackage, cachedPackage.context == context else { return .unavailable }
            let result = try await session.purchase(package: cachedPackage.package, in: context)
            try requireCurrent(context, epoch: epoch)
            if result.userCancelled { return .cancelled }
            // RevenueCat's listener can grant the license with a newer snapshot during the purchase, and this older one
            // is then refused as stale. A granted license is success, whatever the order.
            guard await applySnapshot(result.customerInfo, in: context, epoch: epoch) || store.macUnlocked else {
                return .failed("unverified")
            }
            return .unlocked
        } catch {
            if error is CancellationError { return .cancelled }
            switch (error as NSError).asErrorCode {
            case .paymentPendingError: return .pending
            case .purchaseCancelledError: return .cancelled
            default: return .failed(error.localizedDescription)
            }
        }
    }

    /// RevenueCat restores the shared receipt once. Direct Sync then reconciles its independent
    /// verified current records, including when the Mac restore partially fails.
    func restoreMacUnlock() async -> MacUnlockRestoreOutcome {
        guard explicitOperation == nil else { return .failed("operation in progress") }
        let operation = UUID()
        explicitOperation = operation
        defer { if explicitOperation == operation { explicitOperation = nil } }
        active = true
        let epoch = lifecycle
        let outcome: MacUnlockRestoreOutcome
        do {
            let context = try await session.prepareMacPurchaseSession()
            try requireCurrent(context, epoch: epoch)
            await store.settleBuildChannelIfNeeded()
            try requireCurrent(context, epoch: epoch)
            let info = try await session.restore(in: context)
            try requireCurrent(context, epoch: epoch)
            outcome = await applySnapshot(info, in: context, epoch: epoch) ? .restored : .noPurchase
        } catch {
            await refreshCachedRevocation(epoch: epoch)
            outcome = .failed(error.localizedDescription)
        }
        await store.refreshPurchases()
        return outcome
    }

    /// The windowless Mac can monitor cached Apple revocations without starting RevenueCat.
    func startPassiveRevocationMonitoring() async {
        guard active, store.records.macRevenueCatGrant != nil else { return }
        let epoch = lifecycle
        observeRevocations(epoch: epoch)
        await refreshCachedRevocation(epoch: epoch)
    }

    /// A cached purchase may reconcile at launch; free construction/start never configures an SDK.
    func startIfPurchased() async {
        guard store.records.macRevenueCatGrant != nil else { return }
        active = true
        let epoch = lifecycle
        observeRevocations(epoch: epoch)
        await refreshCachedRevocation(epoch: epoch)
        guard active, lifecycle == epoch, !Task.isCancelled else { return }
        do {
            let context = try await session.prepareMacPurchaseSession()
            try requireCurrent(context, epoch: epoch)
            await store.settleBuildChannelIfNeeded(onlyForSandboxPurchases: true)
            try requireCurrent(context, epoch: epoch)
            let info = try await session.customerInfo(in: context, fetchPolicy: .fetchCurrent)
            _ = await applySnapshot(info, in: context, epoch: epoch)
        } catch {
            // A failed current read leaves the independently saved purchase/refund records intact.
        }
    }

    func stop() {
        active = false
        lifecycle &+= 1
        cachedPackage = nil
        latestSnapshot = nil
        listener?.cancel()
        listener = nil
    }

    /// App composition forwards the existing session's validated callback after its test-host guard.
    /// A Pro-only callback needs no Apple read; an exact Mac entitlement may discover a license.
    func handleCurrentCustomerSnapshot(_ context: RevenueCatPurchaseContext, _ info: CustomerInfo) async {
        _ = await applySnapshot(info, in: context, epoch: lifecycle)
    }

    private func applySnapshot(_ info: CustomerInfo, in context: RevenueCatPurchaseContext, epoch: UInt64) async -> Bool {
        guard (try? requireCurrent(context, epoch: epoch)) != nil else { return false }
        if let latestSnapshot, latestSnapshot.context == context, info.requestDate < latestSnapshot.date { return false }
        let grant = Self.grant(from: info, channel: channel, appStoreSandboxSession: store.appStoreSandboxSession)
        if let grant, let saved = store.records.macRevenueCatGrant, grant.observedAt < saved.observedAt { return false }
        // Reserve order before the Apple await, including an empty snapshot. A newer concurrent
        // callback cannot be displaced by this operation's held passive read.
        latestSnapshot = (context, info.requestDate)
        guard let environment = grant?.environment ?? store.records.macRevenueCatGrant?.environment else { return false }
        let transactionID = grant?.storeTransactionID ?? store.records.macRevenueCatGrant?.storeTransactionID
        let refund = await revocations.latestRevocation(environment: environment, transactionID: transactionID)
        guard (try? requireCurrent(context, epoch: epoch)) != nil else { return false }
        if let refund, refund.environment == environment { store.recordMacRevocation(refund) }
        if let latestSnapshot, latestSnapshot.context == context, info.requestDate < latestSnapshot.date { return false }
        guard let grant else { return false }
        let admitted = store.recordMacGrant(grant)
        if store.records.macRevenueCatGrant != nil { observeRevocations(epoch: epoch) }
        return admitted && store.macUnlocked
    }

    private func refreshCachedRevocation(epoch: UInt64) async {
        guard active, lifecycle == epoch, !Task.isCancelled,
              let environment = store.records.macRevenueCatGrant?.environment else { return }
        let refund = await revocations.latestRevocation(environment: environment, transactionID: store.records.macRevenueCatGrant?.storeTransactionID)
        guard active, lifecycle == epoch, !Task.isCancelled else { return }
        if let refund, refund.environment == environment { store.recordMacRevocation(refund) }
    }

    private func observeRevocations(epoch: UInt64) {
        guard listener == nil, active, store.records.macRevenueCatGrant != nil else { return }
        let events = revocations.revocations()
        listener = Task { [weak self] in
            for await refund in events {
                guard !Task.isCancelled, let self, self.active, self.lifecycle == epoch else { return }
                self.store.recordMacRevocation(refund)
            }
        }
    }

    /// SDK verification is checked at both response and entitlement boundaries. Purchase history,
    /// original customer identity and Pro entitlement cannot manufacture this independent grant.
    /// A sandbox grant is admitted in TestFlight and Xcode builds, and in an App Store build only while `appStoreSandboxSession`.
    static func grant(from info: CustomerInfo, channel: BuildChannel, appStoreSandboxSession: Bool = false) -> MacUnlockGrant? {
        guard info.entitlements.verification.isVerified,
              let entitlement = info.entitlements[entitlementID], entitlement.isActive,
              entitlement.verification.isVerified,
              entitlement.productIdentifier == MacUnlockPolicy.macUnlockProductID,
              entitlement.store == .appStore || entitlement.store == .macAppStore,
              entitlement.ownershipType == .purchased,
              let purchaseDate = entitlement.latestPurchaseDate else { return nil }
        let matches = info.nonSubscriptions.filter {
            $0.productIdentifier == entitlement.productIdentifier && $0.store == entitlement.store
                && $0.isSandbox == entitlement.isSandbox && $0.purchaseDate == purchaseDate
        }
        var identities = Set<String>()
        for row in matches {
            guard let id = MacUnlockGrant.canonicalTransactionID(row.storeTransactionIdentifier) else { return nil }
            identities.insert(id)
        }
        guard identities.count == 1, let transactionID = identities.first else { return nil }
        let environment: StoreEnvironment = entitlement.isSandbox ? .sandbox : .production
        // An App Store build that runs in the sandbox (`EntitlementStore.appStoreSandboxSession`) admits a sandbox grant.
        let sandboxAdmitted = channel == .development || channel == .testFlight || (channel == .appStore && appStoreSandboxSession)
        if environment == .sandbox && !sandboxAdmitted { return nil }
        let verification: MacUnlockVerification = entitlement.verification == .verifiedOnDevice ? .verifiedOnDevice : .verified
        return MacUnlockGrant(productID: entitlement.productIdentifier, purchaseDate: purchaseDate,
                              observedAt: info.requestDate, environment: environment, verification: verification, storeTransactionID: transactionID)
    }

    static func acceptsPackage(identifier: String, type: PackageType, productID: String,
                               productType: StoreProduct.ProductType) -> Bool {
        identifier == "$rc_lifetime" && type == .lifetime && productID == MacUnlockPolicy.macUnlockProductID
            && productType == .nonConsumable
    }
}
