import SwiftUI
import SwiftData

/// Home screen: pinned banners followed by the user's chosen sections.
///
/// This view deliberately reads almost nothing. Observation registers a
/// dependency on every `@Observable` property read during a `body` evaluation,
/// and `body` plus every `@ViewBuilder` method it calls is ONE tracked scope —
/// so any high-churn read left here re-evaluates every section on the screen.
/// Each section owns its own reads.
///
/// The one flag it reads besides the layout is `ultraStore?.isEnabled`, which says whether the
/// account has Ultra and so whether the allowance section may be drawn. It changes on a sign-in or
/// a subscription change, never on a playback or feed tick, so it widens nothing.
struct HomeView: View {
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(PlayerManager.self) private var playerManager
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(SettingsManager.self) private var settingsManager
    @Environment(\.ultraStore) private var ultraStore
    @State private var selectedTopShow: PodcastSearchResult?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    // ── Pinned: never customizable ──
                    // A user who hid a sync-error banner would be a support case
                    // with no way to diagnose it.
                    OfflineBanner {
                        Task {
                            let strategy = settingsManager.syncConflictStrategy
                            let conflicts = await podcastManager.refreshAndSync(
                                playerManager: playerManager,
                                downloadManager: downloadManager,
                                settingsManager: settingsManager,
                                strategy: strategy
                            )
                            playerManager.deliverConflicts(conflicts, strategy: strategy)
                        }
                    }

                    if let syncError = podcastManager.lastSyncError {
                        SyncErrorBanner(message: syncError) {
                            podcastManager.lastSyncError = nil
                        }
                    }

                    // ── Pinned: the Get started checklist ──
                    // Takes no parameters and does its own reads, in its own
                    // tracked scope; it draws nothing once hidden.
                    GetStartedCard()

                    // ── Pinned: What's New and News ──
                    // Bare too, in its own tracked scope; it draws nothing when there is nothing to show.
                    WhatsNewCard()

                    // ── Sections, in the user's order ──
                    ForEach(HomeSectionResolver.sections(from: settingsManager.homeSectionsLayout,
                                                         context: NavLayout.RenderContext(ultra: ultraStore?.isEnabled ?? false))) { item in
                        HomeSectionView(item: item, groupNames: groupNames)
                    }

                    if settingsManager.showTopShowsOnHome {
                        TopShowsSection(surface: .home) { selectedTopShow = $0 }
                    }
                }
                .padding(.top)
                // Breathing room under the last section. The mini player's own
                // space is reserved by .miniPlayerScrollInset() on the
                // ScrollView below — this pad used to carry both jobs with a
                // literal 100, which was the only reason Home looked correct
                // while every other screen stranded its last row.
                .padding(.bottom, 16)
            }
            .miniPlayerScrollInset()
            .podcastPreview(selection: $selectedTopShow)
            .navigationTitle("YourPods")
            .inlineNavigationBarTitle()
            .toolbar {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 6) {
                        Text("YourPods")
                            .font(.headline)
                        Image("YourPodsLogo")
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 24, height: 24)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
            .navigationDestination(for: Podcast.self) { podcast in
                PodcastDetailView(podcast: podcast)
            }
        }
    }

    /// Group id → name for the active profile.
    ///
    /// Read here rather than inside each section because groups live in
    /// `UserDefaults`, not in an `@Observable` — so this read registers no
    /// dependency and cannot widen the parent's invalidation set. It is the one
    /// piece of per-section data the parent may safely supply.
    ///
    /// Built with `uniquingKeysWith:` rather than the trapping unique-keys
    /// initializer, for symmetry with its twin
    /// `HomeLayoutSettingsView.groupNames(from:)`, which the editor already
    /// guards this way — and because this one is on the
    /// default landing screen. First occurrence wins, matching the reconciler's
    /// own duplicate rule. Not a crash fix: a duplicate group id is not
    /// representable server-side (`podcast_groups` is
    /// `PRIMARY KEY (user_id, profile_name, id)`, `GetGroups` reads one
    /// partition, and `SyncGroups` is DELETE-then-INSERT with no `ON CONFLICT`,
    /// so a duplicate push raises a PK violation and rolls back).
    private var groupNames: [String: String] {
        guard let profileId = settingsManager.activeProfileId else { return [:] }
        return Dictionary(PodcastGroup.loadGroups(forProfileId: profileId).map { ($0.id, $0.name) },
                          uniquingKeysWith: { first, _ in first })
    }
}

// MARK: - Sync Error Banner

/// Shown when any sync backend (Pro or gPodder) returns an error.
private struct SyncErrorBanner: View {
    @Environment(\.colorSchemeContrast) private var contrast
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.white)
                    .font(.body.weight(.semibold))

                VStack(alignment: .leading, spacing: 2) {
                    Text("Sync Error")
                        .font(.subheadline.bold())
                        .foregroundStyle(.white)
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(ContrastPreference.textOpacity(0.9, contrast: contrast)))
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Sync error: \(message)")

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.bold())
                    .foregroundStyle(.white.opacity(ContrastPreference.textOpacity(0.8, contrast: contrast)))
                    .padding(6)
                    .background(.white.opacity(0.15))
                    .clipShape(Circle())
            }
            .accessibilityLabel("Dismiss sync error")
            .macTooltip("Dismiss sync error")
        }
        .padding()
        .background(Color.red.gradient)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
        .motionTransition(.move(edge: .top).combined(with: .opacity))
        .animation(.easeInOut(duration: 0.25), value: message)
    }
}
