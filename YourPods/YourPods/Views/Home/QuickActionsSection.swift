import SwiftUI

/// The Quick Actions button row, in its own tracked scope.
///
/// `podcastManager.isRefreshing` / `.isSyncing` flip on every sync, and reading
/// them in `HomeView.body` would re-evaluate every other section along with
/// this one.
struct QuickActionsSection: View {
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(PlayerManager.self) private var playerManager
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(SettingsManager.self) private var settingsManager
    @Environment(NavigationState.self) private var navigationState
    @Environment(SleepTimerManager.self) private var sleepTimerManager
    @Environment(\.podcastImporter) private var podcastImporter

    @State private var showSleepTimer = false
    @State private var showImport = false
    /// A search the import sheet asked for while it was still on screen. `nil` is no request; `.some(nil)` is a request with no
    /// name, which opens an empty Search. The sheet's `onDismiss` acts on it: `searchForPodcast` presents Search as a root
    /// sheet when its tab is hidden, and that can't happen while this sheet is still dismissing.
    @State private var pendingSearch: String??
    /// Set when the import sheet's Add closes it, and read by the sheet's `onDismiss` (like `pendingSearch`): the progress
    /// banner lives in Library, so Add goes there, as onboarding's does.
    @State private var showLibraryAfterReview = false
    @State private var showStats = false

    private static let columns = [GridItem(.adaptive(minimum: 150), spacing: 16)]

    var body: some View {
        let actions = QuickActionType.visibleActions(from: settingsManager.quickActionsLayout)
        let isRefreshing = podcastManager.isRefreshing || podcastManager.isSyncing

        if !actions.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("Quick Actions")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal)

                LazyVGrid(columns: Self.columns, spacing: 16) {
                    ForEach(actions) { action in
                        QuickActionButton(
                            title: action.title,
                            icon: action.icon,
                            isLoading: action == .refreshSync && isRefreshing
                        ) {
                            perform(action)
                        }
                    }
                }
                .padding(.horizontal)
            }
            // Each sheet re-injects what its content reads. `NowPlayingBar`
            // presents `SleepTimerSheet` the same way (see its `.sheet` block):
            // a sheet is hosted outside this view's hierarchy, and an
            // `@Observable` object a presented view declares but never receives
            // traps on first read rather than degrading. Passing them
            // explicitly makes the dependency visible at the call site instead
            // of relying on propagation that is easy to lose and impossible to
            // notice until the sheet is opened.
            .sheet(isPresented: $showSleepTimer) {
                // This view has no `\.ultraRun` key, so it reads the run the way `PlaybackMenuCommand.state(of:)` does.
                SleepTimerSheet(offersEndOfEpisode: !UltraResultsLayout.ownsPlayer(
                    status: playerManager.ultraRun?.status ?? .idle,
                    itemIsRunPart: playerManager.audioManager.currentItem?.isUltraRunPart == true))
                    .environment(sleepTimerManager)
                    .environment(settingsManager)
            }
            .sheet(isPresented: $showImport, onDismiss: {
                if showLibraryAfterReview {
                    showLibraryAfterReview = false
                    navigationState.switchToLibrary()
                    return
                }
                guard let name = pendingSearch else { return }
                pendingSearch = nil
                navigationState.searchForPodcast(named: name)
            }) {
                if let podcastImporter {
                    ImportSourceView(importer: podcastImporter, presentation: .sheet,
                                     onSearch: { query in
                                         pendingSearch = .some(query)
                                         showImport = false
                                     },
                                     onAdded: {
                                         showLibraryAfterReview = true
                                         showImport = false
                                     })
                        #if os(macOS)
                        .frame(minWidth: 520, minHeight: 600)
                        #endif
                }
            }
            .sheet(isPresented: $showStats) {
                NavigationStack {
                    EpisodeActivityView()
                    // Presented as a sheet, which sits *over* the mini player rather than
                    // under it — and a sheet inherits the presenter's environment, so the
                    // measured height would otherwise reserve dead space at the bottom.
                    .environment(\.miniPlayerHeight, 0)
                        .environment(settingsManager)
                        .environment(podcastManager)
                        .environment(playerManager)
                        .environment(downloadManager)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                AdaptiveToolbarButton(LocalizedStringResource("common.done", defaultValue: "Done",
                                              comment: "Button that closes a sheet the user is finished with."),
                                                      systemImage: "xmark", semantic: .close) {
                                    showStats = false
                                }
                            }
                        }
                }
            }
        }
    }

    private func perform(_ action: QuickActionType) {
        let effect = QuickActionRunner.effect(
            for: action,
            hasCurrentEpisode: playerManager.currentEpisodeGuid != nil,
            queueCount: playerManager.queue.count
        )
        switch effect {
        case .none:
            break
        case .refreshAndSync:
            let pm = podcastManager, plm = playerManager, dm = downloadManager, sm = settingsManager
            Task { @MainActor in
                let strategy = sm.syncConflictStrategy
                let conflicts = await pm.refreshAndSync(playerManager: plm, downloadManager: dm,
                                                        settingsManager: sm, strategy: strategy)
                plm.deliverConflicts(conflicts, strategy: strategy)
            }
        case .navigate(let destination):
            // Routes through `go(to:)`, so an action whose tab the user hid
            // presents modally rather than dead-ending.
            navigationState.go(to: destination)
        case .togglePlayPause:
            playerManager.togglePlayPause()
        case .playTopOfQueue:
            // Nothing is loaded (`currentItem == nil`), so `play()`/`togglePlayPause()`
            // has nothing to resume — it only re-arms an already-loaded AVQueuePlayer.
            // Starting the top of Up Next goes through the same entry point
            // `UpNextQueueRow`'s tap uses.
            if let next = playerManager.queue.first {
                let player = playerManager
                if next.isClipRow {
                    Task {
                        await player.audioManager.playEpisode(next,
                            initialPosition: TimeInterval(next.positionSeconds), preserveCurrent: true)
                    }
                } else {
                    player.playExplicitQueueItem(next, preserveCurrent: true,
                        requiringCurrentRequest: {
                            player.audioManager.currentItem == nil && player.queue.first?.matchesExactSource(next) == true
                        })
                }
            }
        case .shuffleQueue:
            playerManager.shuffleQueue()
        case .presentSleepTimer:
            showSleepTimer = true
        case .presentImport:
            showImport = true
        case .presentListeningStats:
            showStats = true
        }
    }
}

// MARK: - Quick Action Button

struct QuickActionButton: View {
    /// `LocalizedStringResource`, not `String`: as a `String` the literals at
    /// the call sites bound the non-localizing overload and shipped in English
    /// everywhere — verified under the double-length pseudolanguage, where
    /// every label on the Home screen doubled except these two.
    let title: LocalizedStringResource
    let icon: String
    var isLoading: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: icon)
                }
                Text(title)
            }
            .frame(maxWidth: .infinity)
            .padding()
            .yourPodsGlass(role: .card, cornerRadius: 12)
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .disabled(isLoading)
        .accessibilityLabel(Self.actionCardLabel(title: title, isLoading: isLoading))
    }

    /// The card's title, with "loading" appended while its action runs.
    ///
    /// Written as a ternary between an interpolated literal and a bare
    /// `String`, this bound the non-localizing overload: neither branch
    /// extracted, so VoiceOver said "loading" in every language.
    private static func actionCardLabel(title: LocalizedStringResource, isLoading: Bool) -> String {
        guard isLoading else { return String(localized: title) }
        return String(localized: "a11y.card.loading",
                      defaultValue: "\(String(localized: title)), loading",
                      comment: "VoiceOver label for an action card whose work is still running. The argument is the card's title.")
    }
}
