import SwiftUI

/// Listening history / stats view.
struct HistoryView: View {
    @Environment(PodcastManager.self) private var podcastManager
    @State private var stats: ListeningStats = .empty
    @State private var isComputing = false
    
    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                // Summary Cards
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 16) {
                    StatCard(title: "Total Listening", value: formatDuration(stats.totalListeningDuration), icon: "headphones")
                    StatCard(title: "Episodes", value: "\(stats.episodesCompleted)", icon: "checkmark.circle")
                    StatCard(title: "Current Streak", value: "\(stats.currentStreak) days", icon: "flame")
                    StatCard(title: "Longest Streak", value: "\(stats.longestStreak) days", icon: "trophy")
                }
                .padding(.horizontal)
                
                // Top Podcasts
                if !stats.topPodcasts.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Top Podcasts")
                            .font(.title3.bold())
                            .padding(.horizontal)
                            .accessibilityAddTraits(.isHeader)
                        
                        ForEach(stats.topPodcasts) { podStats in
                            HStack(spacing: 12) {
                                CachedAsyncImage(url: URL(string: podStats.logoUrl ?? "")) { image in
                                    image.resizable().aspectRatio(contentMode: .fill)
                                } placeholder: {
                                    RoundedRectangle(cornerRadius: 6).fill(.quaternary)
                                }
                                .frame(width: 40, height: 40)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(podStats.podcastTitle)
                                        .font(.subheadline.bold())
                                        .lineLimit(1)
                                    Text("\(podStats.episodeCount) ep · \(formatDuration(TimeInterval(podStats.totalTimeSeconds)))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                
                                Spacer()
                            }
                            .padding(.horizontal)
                        }
                    }
                }
            }
            .padding(.vertical)
        }
        .miniPlayerScrollInset()
        .navigationTitle("Listening Stats")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await computeStats() }
                } label: {
                    if isComputing { ProgressView() }
                    else { Image(systemName: "arrow.clockwise") }
                }
                .accessibilityLabel(String(localized: "a11y.stats.refresh",
                                           defaultValue: "Refresh Stats",
                                           comment: "VoiceOver name for the button that recomputes the listening statistics on the Listening Stats screen."))
                .macTooltip(String(localized: "a11y.stats.refresh", defaultValue: "Refresh Stats"))
            }
        }
        .task { await loadOrCompute() }
    }
    
    private func loadOrCompute() async {
        await Self.loadStats(cached: ListeningStatsService.loadFromCache,
                             compute: { await computeStats() },
                             show: { stats = $0 })
    }

    /// The cache (if any) is a first paint; the live numbers always follow, so a visit never shows the first cached
    /// result forever (audit 10.2).
    static func loadStats(cached: () -> ListeningStats?,
                          compute: () async -> ListeningStats,
                          show: (ListeningStats) -> Void) async {
        if let c = cached() { show(c) }
        show(await compute())
    }

    @discardableResult
    private func computeStats() async -> ListeningStats {
        isComputing = true
        defer { isComputing = false }
        let actions = Array(podcastManager.actionMap.values)
        stats = ListeningStatsService.computeAndCache(
            actions: actions,
            subscriptions: podcastManager.subscriptions,
            // The user's own setting, so this screen counts what the app actually marked
            // played. Reached through PodcastManager because this view has no SettingsManager
            // of its own; the fallback is the shipped default, never 0.
            completionRemainingSeconds: podcastManager.settingsManager?.completionRemainingSeconds
                ?? EpisodeCompletionRule.defaultCompletionRemainingSeconds
        )
        return stats
    }
    
    private func formatDuration(_ seconds: TimeInterval) -> String {
        DurationFormatting.compact(seconds)
    }
}

// MARK: - Stat Card

private struct StatCard: View {
    let title: LocalizedStringKey
    let value: String
    let icon: String
    
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundColor(.accentColor)
            
            Text(value)
                .font(.title3.bold())
            
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding()
        .yourPodsGlass(role: .card, cornerRadius: 12)
        .accessibilityElement(children: .combine)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}
