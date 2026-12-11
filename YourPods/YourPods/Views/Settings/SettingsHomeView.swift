#if os(iOS)
import SwiftUI

/// The first Settings screen on iPhone and iPad: the account at the top, then one row per category, then About. Each row
/// opens that category's sections, the same ones the Mac's Settings window shows in its tab (grouped
/// like the Mac, not one long scroll).
struct SettingsHomeView: View {
    @Environment(SettingsManager.self) private var settings
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(SubscriptionManager.self) private var subscriptionManager
    @Environment(EntitlementStore.self) private var entitlements
    @Environment(\.transcriptPresentation) private var transcriptPresentation
    // The optional key, never `@Environment(UltraStore.self)`: its flag decides whether the YourPods Ultra row is listed at all.
    @Environment(\.ultraStore) private var ultraStore

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink {
                        SettingsView(pane: .syncAndAccount, embedsNavigationStack: false)
                    } label: {
                        accountSummary
                    }
                }

                Section {
                    ForEach(SettingsPane.visiblePhoneCategories(ultraEnabled: ultraStore?.isEnabled == true)) { pane in
                        categoryLink(pane)
                    }
                }

                Section {
                    categoryLink(.about)
                }
            }
            .formStyle(.grouped)
            .miniPlayerScrollInset()
            .navigationTitle("Settings")
        }
    }

    /// The active profile and its sync status, e.g. "Vault Mode" over "Sync locked". VoiceOver reads both as one row.
    private var accountSummary: some View {
        let profile = settings.activeProfile
        let header = SettingsAccountHeader.resolve(profileType: profile?.profileType,
                                                   isLocal: profile?.isLocal ?? false,
                                                   isPro: subscriptionManager.isPro,
                                                   isUltra: ultraStore?.isEnabled ?? false)
        return Label {
            VStack(alignment: .leading, spacing: 2) {
                AccountHeaderTitle(header)
                    .font(.headline)
                Text(SyncAccessStatusRow.title(for: entitlements.status, paused: podcastManager.isSyncPaused))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: header.icon)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }

    private func categoryLink(_ pane: SettingsPane) -> some View {
        NavigationLink {
            if pane == .transcription {
                if let composition = transcriptPresentation as? MacTranscriptUIComposition {
                    TranscriptionSettingsView(composition: composition)
                        .navigationTitle(pane.title)
                        .miniPlayerScrollInset()
                } else {
                    ProgressView(String(localized: "transcription.preparing", defaultValue: "Preparing transcription…"))
                }
            } else {
                SettingsView(pane: pane, embedsNavigationStack: false)
            }
        } label: {
            Label(pane.title, systemImage: pane.systemImage)
        }
    }
}
#endif
