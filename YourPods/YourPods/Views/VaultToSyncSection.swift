import SwiftUI

/// The Vault profile's "Connect to Sync": opens the one sync-setup flow, which moves this library to any sync
/// type: Nextcloud, gpodder.net, another gPodder server, YourPods Sync or Pro.
struct VaultToSyncSection: View {
    let profile: ServerProfile
    /// Whether a YourPods profile is already saved on this device. One per device: the flow then refuses a second account
    /// (Firebase holds one session at a time), as Add Account does.
    let hasYourPodsProfile: Bool
    /// Whether the sheet is open. `ProfileSelectionView` owns it: a connection that makes another profile active would
    /// otherwise remove this section, and the sheet with it, while the flow is still running. It also reloads its
    /// profiles whenever this goes false, however the sheet closed, so a library that was converted and then failed to
    /// upload never shows as Vault.
    @Binding var isPresented: Bool
    /// Called with the confirmation when the library is now syncing.
    let onResult: (String) -> Void

    // This section is part of `ProfileSelectionView`'s list and inherits these from it; the sheet re-injects them,
    // because a Mac sheet inherits no environment.
    @Environment(SettingsManager.self) private var settings
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(PlayerManager.self) private var playerManager
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(SubscriptionManager.self) private var subscriptionManager
    @Environment(EntitlementStore.self) private var entitlements

    var body: some View {
        Section {
            Button {
                isPresented = true
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Connect to Sync", systemImage: "arrow.triangle.2.circlepath.circle")
                            .font(.body.weight(.medium))
                        Text("Keep your library and sync your progress across devices")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
        } header: {
            Text("Upgrade to Sync")
        }
        .sheet(isPresented: $isPresented) {
            SyncSetupView(entry: .connectVault(profileID: profile.id, podcastCount: podcastManager.subscriptions.count,
                                               hasYourPodsProfile: hasYourPodsProfile),
                          onConnected: { placement in
                // The "✓ " prefix keeps `ProfileSelectionView`'s green success styling, which keys on that character.
                onResult("✓ " + SyncSetupCopy.connected(placement: placement))
            }) { finish in
                isPresented = false
            }
            .environment(settings)
            .environment(podcastManager)
            .environment(playerManager)
            .environment(downloadManager)
            .environment(subscriptionManager)
            .environment(entitlements)
        }
    }
}
