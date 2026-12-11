import SwiftUI

/// Whether an action on a profile needs the Sync Unlock first (layer 1).
@MainActor
enum SyncUnlockGate {
    /// gPodder, Nextcloud and gpodder.net profiles need sync unlocked on the device. Vault never does.
    /// YourPods profiles are decided by the server.
    static func needsUnlock(for profile: ServerProfile, entitlements: EntitlementStore) -> Bool {
        guard !profile.isLocal, profile.profileType != .yourpodsPro else { return false }
        return !entitlements.syncUnlocked
    }

    /// The profile to make active after the active one is deleted: the first remaining profile
    /// that needs no unlock, or nil when every remaining profile needs one (the caller then runs as Vault
    /// with no active profile instead of pointing at a profile that no longer exists).
    static func nextActiveProfile(from remaining: [ServerProfile], entitlements: EntitlementStore) -> ServerProfile? {
        remaining.first { !needsUnlock(for: $0, entitlements: entitlements) }
    }
}

/// The one unlock sheet. What the unlock is, the StoreKit price, Buy and Restore Purchases.
/// In an App Store build Buy appears only after a verified App Store check says "not a pre-free buyer".
/// A failed check offers Try Again and Restore Purchases, never Buy.
struct SyncUnlockSheet: View {
    /// What the sheet shows.
    enum Phase: Equatable {
        case checking, offer, checkFailed, working, waitingForApproval, unavailable, failed, unlocked
    }

    @Environment(EntitlementStore.self) private var entitlements
    @Environment(\.dismiss) private var dismiss
    @State private var phase: Phase = .checking
    @State private var price: String?
    /// Set once the sheet has handed control back, so a purchase that finishes while the sheet is open
    /// (bought here, or approved later by a family organiser) calls `onUnlocked` exactly once.
    @State private var finished = false
    /// The last restore ran and found no purchase for this Apple account. Cleared by the next check or purchase.
    @State private var restoreFoundNothing = false
    private let onUnlocked: () -> Void

    /// - Parameter onUnlocked: called once sync is unlocked (bought, restored or found included), after
    ///   the sheet dismisses itself.
    init(onUnlocked: @escaping () -> Void) {
        self.onUnlocked = onUnlocked
    }

    /// The phase after the App Store check. Pure, so the Buy rule is unit-tested.
    static func phase(after outcome: PurchaseCheckOutcome, channel: BuildChannel, price: String?) -> Phase {
        switch outcome {
        case .preFreeBuyer: return .unlocked
        case .unknown: return .checkFailed
        case .notABuyer, .notApplicable: return price == nil ? .unavailable : .offer
        }
    }

    /// What VoiceOver is told when the sheet changes under the button just pressed. Pure, so it is unit-tested.
    static func announcement(for phase: Phase) -> String? {
        switch phase {
        case .checkFailed:
            String(localized: "We couldn't check your App Store purchase. Try again, or restore your purchases.",
                   comment: "The Sync Unlock sheet: the App Store check failed. Also read by VoiceOver.")
        case .waitingForApproval:
            String(localized: "Waiting for approval. Sync unlocks as soon as the purchase is approved.",
                   comment: "The Sync Unlock sheet: Ask to Buy or a bank check is pending. Also read by VoiceOver.")
        case .unavailable:
            String(localized: "The Sync Unlock isn't available right now. Try again later.",
                   comment: "The Sync Unlock sheet: the App Store returned no product. Also read by VoiceOver.")
        case .failed:
            String(localized: "The purchase didn't go through.",
                   comment: "The Sync Unlock sheet: the purchase failed. Also read by VoiceOver.")
        case .unlocked:
            String(localized: "Sync unlocked",
                   comment: "Sync is now unlocked on this device. Status line in Settings, and read by VoiceOver when the Sync Unlock sheet finishes.")
        case .checking, .offer, .working:
            nil
        }
    }

    /// The one message VoiceOver is given when a restore found nothing: the phase's own message (if it has one),
    /// then the note. Two announcements in a row would let the second cut the first off. Pure, so it is unit-tested.
    static func restoreAnnouncement(phase: Phase) -> String {
        let note = String(localized: SyncUnlockCopy.nothingToRestore)
        guard let message = announcement(for: phase) else { return note }
        return "\(message) \(note)"
    }

    /// An announcement that is not cut off by a screen change. The sheet dismisses itself right after success, and
    /// the dismissal would otherwise interrupt the message. Pure, so it is unit-tested.
    static func highPriorityAnnouncement(_ text: String) -> AttributedString {
        var message = AttributedString(text)
        message.accessibilitySpeechAnnouncementPriority = .high
        return message
    }

    /// A restore that ran and found no purchase. A failed check is not "nothing found": the sheet says it failed.
    static func restoreFoundNothing(outcome: PurchaseCheckOutcome, unlocked: Bool) -> Bool {
        guard !unlocked else { return false }
        switch outcome {
        case .notABuyer, .notApplicable: return true
        case .unknown, .preFreeBuyer: return false
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 44))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text("Sync your podcasts across your devices")
                        .font(.title2.bold())
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    Text(SyncUnlockCopy.body)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                    actions
                }
                .padding()
                .frame(maxWidth: 480)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    AdaptiveToolbarButton("Not Now", systemImage: "xmark", semantic: .cancel) { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 360)
        #endif
        .task { await start() }
        .onChange(of: entitlements.syncUnlocked) { _, unlocked in
            if unlocked { finish() }
        }
        // The buttons just pressed are replaced by the new phase's content, so VoiceOver would hear nothing.
        // `.unlocked` is spoken by `finish()`, and a restore that found nothing speaks one combined message itself.
        .onChange(of: phase) { _, newPhase in
            guard newPhase != .unlocked, !restoreFoundNothing else { return }
            if let message = Self.announcement(for: newPhase) { AccessibilityNotification.Announcement(message).post() }
        }
    }

    @ViewBuilder private var actions: some View {
        switch phase {
        case .checking:
            ProgressView("Checking your purchase…")
        case .working:
            ProgressView { Text(SyncUnlockCopy.working) }
        case .unlocked:
            ProgressView("Sync unlocked")
        case .offer:
            if let price {
                Button { Task { await buy() } } label: {
                    Text("Buy for \(price)").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityHint("One-time purchase that unlocks sync")
            }
            restoreButton
        case .checkFailed:
            Text("We couldn't check your App Store purchase. Try again, or restore your purchases.")
                .multilineTextAlignment(.center)
            tryAgainButton
            restoreButton
        case .waitingForApproval:
            Text("Waiting for approval. Sync unlocks as soon as the purchase is approved.")
                .multilineTextAlignment(.center)
        case .unavailable:
            Text("The Sync Unlock isn't available right now. Try again later.")
                .multilineTextAlignment(.center)
            tryAgainButton
            restoreButton
        case .failed:
            Text("The purchase didn't go through.")
                .multilineTextAlignment(.center)
            tryAgainButton
            restoreButton
        }
        if restoreFoundNothing, phase == .offer || phase == .unavailable {
            Text(SyncUnlockCopy.nothingToRestore)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    private var tryAgainButton: some View {
        Button("Try Again") { Task { await start() } }
    }

    private var restoreButton: some View {
        Button("Restore Purchases") { Task { await restore() } }
    }

    /// Runs the App Store check (in a store build) and loads the price, then picks what to show.
    private func start() async {
        if entitlements.syncUnlocked { return finish() }
        phase = .checking
        restoreFoundNothing = false
        let outcome = await entitlements.checkAppStorePurchaseInStoreBuild()
        if outcome != .unknown, outcome != .preFreeBuyer { price = await entitlements.syncUnlockPrice() }
        phase = Self.phase(after: outcome, channel: entitlements.channel, price: price)
        if phase == .unlocked { finish() }
    }

    private func buy() async {
        phase = .working
        restoreFoundNothing = false
        switch await entitlements.buySyncUnlock() {
        case .purchased:
            if entitlements.syncUnlocked { finish() } else { phase = .failed }
        case .pending: phase = .waitingForApproval
        case .cancelled: phase = .offer
        case .unavailable: phase = .unavailable
        case .failed: phase = .failed
        }
    }

    private func restore() async {
        phase = .working
        restoreFoundNothing = false
        let outcome = await entitlements.restorePurchases()
        if entitlements.syncUnlocked { return finish() }
        if price == nil, outcome != .unknown { price = await entitlements.syncUnlockPrice() }
        // Set before the phase, so the phase observer (which runs on the next update) already sees it.
        restoreFoundNothing = Self.restoreFoundNothing(outcome: outcome, unlocked: entitlements.syncUnlocked)
        phase = Self.phase(after: outcome, channel: entitlements.channel, price: price)
        if restoreFoundNothing {
            AccessibilityNotification.Announcement(Self.restoreAnnouncement(phase: phase)).post()
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        // Every success path ends here, so this is where VoiceOver hears it, before the dismissal's screen change.
        if let message = Self.announcement(for: .unlocked) {
            AccessibilityNotification.Announcement(Self.highPriorityAnnouncement(message)).post()
        }
        dismiss()
        onUnlocked()
    }
}

extension View {
    /// Presents `SyncUnlockSheet`. It re-injects the store, because on the Mac a sheet inherits no environment.
    func syncUnlockSheet(isPresented: Binding<Bool>, entitlements: EntitlementStore,
                         onUnlocked: @escaping () -> Void) -> some View {
        sheet(isPresented: isPresented) {
            SyncUnlockSheet(onUnlocked: onUnlocked).environment(entitlements)
        }
    }
}

/// Copy the unlock sheet adds in Plan 2.
enum SyncUnlockCopy {
    static let working = LocalizedStringResource("syncUnlock.sheet.working", defaultValue: "Talking to the App Store…",
        comment: "Progress label on the Sync Unlock sheet while a purchase or restore is with the App Store.")
    static let nothingToRestore = LocalizedStringResource("syncUnlock.sheet.nothingToRestore",
        defaultValue: "No purchase to restore was found.",
        comment: "On the Sync Unlock sheet after Restore Purchases found no Sync Unlock and no earlier purchase of the app for this Apple account.")
    /// Where sync goes and what it costs. The web player is Pro, so the sentence names Pro beside it.
    static let body = LocalizedStringResource("syncUnlock.sheet.body",
        defaultValue: "The Sync Unlock syncs your subscriptions and listen positions with YourPods on your other devices, with a Nextcloud or other gPodder server, and with the YourPods web player if you have YourPods Pro. One-time purchase, yours for life.",
        comment: "Body text of the sheet that offers the one-time Sync Unlock purchase. 'Subscriptions' are the podcasts the user follows (free, no money). The web player needs YourPods Pro, a separate paid subscription: keep 'if you have YourPods Pro' attached to the web player so the unlock never sounds like it includes the web. 'One-time purchase, yours for life': the user pays once and keeps it; never billed again. 'Sync Unlock' is the name of a one-time purchase; translate it as a descriptive noun, the same way in every string (de Sync-Freischaltung, es desbloqueo de sincronización, fr déblocage de la synchronisation, it sblocco della sincronizzazione, nl syncontgrendeling). YourPods, YourPods Pro, Nextcloud and gPodder are product names and are never translated.")
}
