import SwiftUI
import os

/// The shared sheet's operation admission and domain outcomes; no SDK or license policy lives here.
@MainActor @Observable
final class MacUnlockSheetState {
    enum Phase: Equatable {
        case checking, ready(MacUnlockOffer), purchasing, pending, cancelled, restoring
        case restored, restoreNoPurchase, unavailable, failed, unlocked
    }

    private static let logger = Logger(subsystem: "com.yourpods", category: "mac-unlock")
    private let purchases: any MacUnlockPurchaseProviding
    private var offer: MacUnlockOffer?
    private var operationInFlight = false
    private var lastOwned: Bool
    private(set) var phase: Phase = .checking
    private(set) var completionRequested = false

    init(purchases: any MacUnlockPurchaseProviding) {
        self.purchases = purchases
        self.lastOwned = purchases.macUnlocked
    }

    var isOwned: Bool { purchases.macUnlocked }
    var canBuy: Bool {
        guard !operationInFlight, !isOwned else { return false }
        if case .ready = phase { return true }
        return false
    }
    var canRestore: Bool { !operationInFlight && phase != .pending }
    var canRetry: Bool {
        guard !operationInFlight, !isOwned else { return false }
        switch phase {
        case .cancelled, .restoreNoPurchase, .unavailable, .failed: return true
        default: return false
        }
    }

    /// Explicit entry loads a real store offer, or shows an already owned license without a fetch.
    func load() async {
        guard !operationInFlight, phase != .pending else {
            Self.logger.debug("⟦mac-unlock⟧ duplicate offer lookup skipped")
            return
        }
        completionRequested = false
        if isOwned { phase = .unlocked; lastOwned = true; return }
        lastOwned = isOwned
        operationInFlight = true
        phase = .checking
        offer = nil
        defer {
            operationInFlight = false
            reconcileOwnership()
        }
        do {
            offer = try await purchases.macUnlockOffer()
            phase = offer.map(Phase.ready) ?? .unavailable
        } catch { phase = .failed }
    }

    /// One purchase is admitted only from a real ready offer; pending disables duplicate actions.
    func buy() async {
        guard canBuy else {
            Self.logger.debug("⟦mac-unlock⟧ purchase action skipped while unavailable or busy")
            return
        }
        lastOwned = isOwned
        operationInFlight = true
        completionRequested = false
        phase = .purchasing
        defer {
            operationInFlight = false
            reconcileOwnership()
        }
        switch await purchases.buyMacUnlock() {
        case .unlocked:
            phase = isOwned ? .unlocked : .failed
            completionRequested = isOwned
        case .pending: phase = .pending
        case .cancelled: phase = .cancelled
        case .unavailable: phase = .unavailable
        case .failed: phase = .failed
        }
    }

    /// These are Mac results only; the independent Sync status stays in its existing settings row.
    func restore() async {
        guard canRestore else {
            Self.logger.debug("⟦mac-unlock⟧ duplicate restore skipped")
            return
        }
        lastOwned = isOwned
        operationInFlight = true
        completionRequested = false
        phase = .restoring
        defer {
            operationInFlight = false
            reconcileOwnership()
        }
        switch await purchases.restoreMacUnlock() {
        case .restored:
            phase = isOwned ? .restored : .failed
            completionRequested = isOwned
        case .noPurchase: phase = .restoreNoPurchase
        case .failed: phase = .failed
        }
    }

    /// A later approved purchase closes the sheet; a refund removes stale licensed presentation.
    func reconcileOwnership() {
        guard !operationInFlight else { return }
        let owned = isOwned
        if owned && !lastOwned {
            if phase != .restored { phase = .unlocked }
            completionRequested = true
        } else if !owned {
            completionRequested = false
            if phase == .unlocked || phase == .restored { phase = offer.map(Phase.ready) ?? .unavailable }
        }
        lastOwned = owned
    }
}

/// The Mac Extras purchase screen (product `com.yourpods.mac.unlock`), given its app-owned provider and the entitlement
/// store explicitly across every presentation boundary.
struct MacUnlockSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var state: MacUnlockSheetState
    @State private var finished = false
    @State private var showSyncUnlock = false
    private let entitlements: EntitlementStore
    private let onUnlocked: () -> Void

    init(purchases: any MacUnlockPurchaseProviding, entitlements: EntitlementStore, onUnlocked: @escaping () -> Void) {
        _state = State(initialValue: MacUnlockSheetState(purchases: purchases))
        self.entitlements = entitlements
        self.onUnlocked = onUnlocked
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    Image(systemName: "macwindow")
                        .font(.system(size: 44))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text(String(localized: "macUnlock.title", defaultValue: "Mac Extras"))
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text(String(localized: "macUnlock.description", defaultValue: "One payment unlocks extra Mac features. Local listening, your library, queue and transcripts stay free. No YourPods account is required."))
                    Text(String(localized: "macUnlock.capabilities", defaultValue: "Includes the menu bar player, Transcript Search, transcript export, Live Captions and Local Agent Access."))
                        .accessibilityElement(children: .combine)
                    Text(String(localized: "macUnlock.separate", defaultValue: "Mac Extras and Sync Unlock are separate. A YourPods account, Pro subscription or past iOS app purchase does not include Mac Extras."))
                        .foregroundStyle(.secondary)
                    syncStatus
                    if let message, state.phase != .unlocked { Text(message) }
                    Text(state.isOwned ? String(localized: "macUnlock.active", defaultValue: "Mac Extras is active.") : String(localized: "macUnlock.inactive", defaultValue: "Mac Extras is not active."))
                        .font(.callout)
                        .accessibilityElement(children: .combine)
                    actions
                    Text(String(localized: "macUnlock.purchasePrivacy", defaultValue: "RevenueCat validates purchases using purchase identity and receipt data, which can include other YourPods purchases. Purchase reporting does not include listening analytics or advertising tracking."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    NavigationLink {
                        DataTransparencyView()
                    } label: { Text("Your Data & Privacy") }
                }
                .multilineTextAlignment(.center)
                .padding(24)
                .frame(maxWidth: 480)
                .frame(maxWidth: .infinity)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityHint(String(localized: "macUnlock.doneHint", defaultValue: "Closes the Mac Extras screen."))
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 480, minHeight: 440, idealHeight: 600)
        #endif
        .syncUnlockSheet(isPresented: $showSyncUnlock, entitlements: entitlements) {
            // A paused YourPods account unlocks on our server too. A Vault listener has no locked account.
            Task { _ = await entitlements.sendProofForLockedActiveAccount() }
        }
        .task { await state.load(); state.reconcileOwnership() }
        .onChange(of: state.isOwned) { _, _ in state.reconcileOwnership() }
        .onChange(of: state.phase) { _, _ in
            if let message { AccessibilityNotification.Announcement(message).post() }
        }
        .onChange(of: state.completionRequested) { _, requested in
            if requested { finish() }
        }
    }

    /// Mac Extras never includes sync, so the screen says whether sync is already on and offers the Sync Unlock only
    /// when it is not. It reads the store's status, never ownership of the Sync Unlock product: a grandfathered buyer,
    /// Pro or a YourPods account has sync without that purchase.
    @ViewBuilder private var syncStatus: some View {
        VStack(spacing: 8) {
            Label {
                Text(SyncAccessStatusRow.title(for: entitlements.status, paused: false))
            } icon: {
                Image(systemName: entitlements.status == .locked ? "lock" : "checkmark.circle")
                    .accessibilityHidden(true)
            }
            .accessibilityElement(children: .combine)
            if entitlements.status == .locked {
                Button("Unlock Sync") { showSyncUnlock = true }
            }
        }
    }

    @ViewBuilder private var actions: some View {
        if case let .ready(offer) = state.phase {
            Button { Task { await state.buy() } } label: {
                Text("Buy for \(offer.displayPrice)").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!state.canBuy)
            .accessibilityHint(String(localized: "macUnlock.buyHint", defaultValue: "One-time purchase for extra Mac features."))
        }
        if state.canRetry {
            Button("Try Again") { Task { await state.load(); state.reconcileOwnership() } }
        }
        Button { Task { await state.restore() } } label: {
            Text(String(localized: "macUnlock.restore", defaultValue: "Restore Mac Extras"))
        }
        .disabled(!state.canRestore)
        .accessibilityHint(String(localized: "macUnlock.restoreHint", defaultValue: "Checks for your Mac Extras purchase. The Sync Unlock is restored separately."))
        switch state.phase {
        case .checking, .purchasing, .restoring: ProgressView().accessibilityHidden(true)
        default: EmptyView()
        }
    }

    private var message: String? {
        switch state.phase {
        case .checking: String(localized: "macUnlock.checking", defaultValue: "Checking Mac Extras…")
        case .purchasing: String(localized: "macUnlock.purchasing", defaultValue: "Purchasing Mac Extras…")
        case .restoring: String(localized: "macUnlock.restoring", defaultValue: "Restoring Mac Extras…")
        case .pending: String(localized: "macUnlock.pending", defaultValue: "Waiting for approval. Mac features unlock when your purchase is approved.")
        case .cancelled: String(localized: "macUnlock.cancelled", defaultValue: "The Mac Extras purchase was cancelled.")
        case .restored: String(localized: "macUnlock.restored", defaultValue: "Mac Extras was restored.")
        case .restoreNoPurchase: String(localized: "macUnlock.noPurchase", defaultValue: "No Mac Extras purchase was restored.")
        case .unavailable: String(localized: "macUnlock.unavailable", defaultValue: "Mac Extras is unavailable right now. Try again later.")
        case .failed: String(localized: "macUnlock.failed", defaultValue: "We couldn't complete the Mac Extras request. Try again.")
        case .unlocked: String(localized: "macUnlock.active", defaultValue: "Mac Extras is active.")
        case .ready: nil
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        dismiss()
        onUnlocked()
    }
}

extension View {
    /// Explicit provider injection keeps Mac sheet/window construction independent of scene environments.
    ///
    /// The one thing it does read from the environment is the optional `\.ultraStore` key, to carry it into the sheet for the Data & Privacy
    /// screen the sheet links to (its Ultra ratings row reads it). That screen also reads `EntitlementStore` for its Ultra rows, so the
    /// sheet carries the store it is handed as well. A Mac sheet is a window that inherits
    /// nothing, and this reads the key from where the modifier is applied, so each Mac scene seeds the key outside its `.macUnlockSheet`
    /// call (`UltraSheetInjectionTests`).
    func macUnlockSheet(context: MacUnlockPresentationContext, presenter: MacUnlockPresenter,
                        purchases: any MacUnlockPurchaseProviding, entitlements: EntitlementStore) -> some View {
        modifier(MacUnlockSheetPresentation(context: context, presenter: presenter, purchases: purchases, entitlements: entitlements))
    }
}

private struct MacUnlockSheetPresentation: ViewModifier {
    @Environment(\.ultraStore) private var ultraStore
    @Environment(\.savedListLibrary) private var savedListLibrary
    let context: MacUnlockPresentationContext
    let presenter: MacUnlockPresenter
    let purchases: any MacUnlockPurchaseProviding
    let entitlements: EntitlementStore

    func body(content: Content) -> some View {
        content.sheet(isPresented: presenter.binding(for: context)) {
            MacUnlockSheet(purchases: purchases, entitlements: entitlements, onUnlocked: {
                presenter.binding(for: context).wrappedValue = false
            })
            .environment(\.ultraStore, ultraStore)
            // The Data & Privacy screen draws its Ultra rows for an active YourPods account.
            .environment(entitlements)
            .environment(\.savedListLibrary, savedListLibrary)
        }
    }
}
