import SwiftUI

/// The sync status line and the paused state. The first row of Settings → account.
struct SyncAccessStatusRow: View {
    @Environment(EntitlementStore.self) private var entitlements
    @Environment(PodcastManager.self) private var podcastManager
    @State private var showUnlock = false
    /// Why the purchase proof did not unlock the account, shown under the button until the next try.
    @State private var proofMessage: String?
    /// The proof is on its way: the button is disabled and a progress line shows until the answer comes back.
    @State private var sending = false

    /// The row's title. Pure, so the wording is unit-tested.
    static func title(for status: SyncAccessStatus, paused: Bool) -> LocalizedStringResource {
        if paused { return "Sync is paused" }
        switch status {
        case .includedWithPurchase: return "Sync included with your purchase"
        case .unlocked: return "Sync unlocked"
        case .includedWithPro: return "Sync included with Pro"
        case .includedWithAccount: return "Sync included with your YourPods account"
        case .locked: return "Sync locked"
        }
    }

    /// What the "Unlock Sync" button does.
    enum UnlockAction: Equatable {
        /// Offer the unlock: buy it, restore it, or find it included.
        case showSheet
        /// The device already holds the unlock and the server still has the account locked.
        case sendHeldProof
    }

    /// A device that already holds the unlock has nothing to buy, so the button sends the proof it holds instead of
    /// opening a sheet that would only flash and dismiss. Pure, so the rule is unit-tested.
    static func unlockAction(syncUnlocked: Bool, accountLocked: Bool) -> UnlockAction {
        syncUnlocked && accountLocked ? .sendHeldProof : .showSheet
    }

    /// Whether the row offers Unlock Sync: when sync is paused, and when it is locked with nothing paused (a Vault
    /// listener), so "Sync locked" is never a dead end. Pure, so the rule is unit-tested.
    static func showsUnlockButton(status: SyncAccessStatus, paused: Bool) -> Bool {
        paused || status == .locked
    }

    var body: some View {
        let paused = podcastManager.isSyncPaused
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text(Self.title(for: entitlements.status, paused: paused))
            } icon: {
                Image(systemName: paused || entitlements.status == .locked ? "lock" : "checkmark.circle")
                    .accessibilityHidden(true)
            }
            if paused {
                Text("Your profile and library are kept. Unlock sync to resume.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if Self.showsUnlockButton(status: entitlements.status, paused: paused) {
                Button("Unlock Sync") {
                    proofMessage = nil
                    switch Self.unlockAction(syncUnlocked: entitlements.syncUnlocked,
                                             accountLocked: entitlements.isAccountLocked(entitlements.activeAccount())) {
                    case .showSheet: showUnlock = true
                    case .sendHeldProof: Task { await sendProof() }
                    }
                }
                .disabled(sending)
                if sending {
                    ProgressView("Checking your purchase…")
                        .font(.footnote)
                }
                if let proofMessage {
                    Text(proofMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
        }
        .accessibilityElement(children: .contain)
        // The message appears under a button the user has just finished with, so VoiceOver is told. Setting it
        // to nil on the next tap and to the message again announces it again.
        .onChange(of: proofMessage) { _, message in
            if let message { AccessibilityNotification.Announcement(message).post() }
        }
        .syncUnlockSheet(isPresented: $showUnlock, entitlements: entitlements) {
            // The sheet reports unlocked after a purchase (or a restore, or a pre-free buyer found). The proof must go
            // out, so the account unlocks on our server too.
            Task { await sendProof() }
        }
    }

    /// Sends the proof the device holds and shows why the account is still paused, if it is.
    private func sendProof() async {
        sending = true
        defer { sending = false }
        proofMessage = await entitlements.sendProofFromPausedRow()
    }
}
