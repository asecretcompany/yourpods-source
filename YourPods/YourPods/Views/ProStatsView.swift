import SwiftUI
import Charts

// ─── YourPods Sync ───────────────────────────────────────────────────────
// ProStatsView — tiered listening stats from GET /api/yourpods/stats
//
// Sync tier: basic stat cards (listen time, episodes, podcasts, streak)
// Pro tier:  full dashboard (+ period selector, skip breakdown, daily trend chart, top podcasts)
// ─────────────────────────────────────────────────────────────────────────

/// Shows aggregated listening stats from the YourPods server.
/// Available to all YourPods Sync and Pro users.
struct ProStatsView: View {
    /// Whether the view shows an "Upgrade to Pro" upsell section.
    /// Pro is not public yet — this must remain `false` until launch.
    static let showsUpgradePrompt = false

    /// Whether the view shows an episode activity list below the stat cards.
    static let showsActivityList = true

    /// The navigation title for this view.
    static let navigationTitleText: LocalizedStringResource = "Episode Activity"

    /// Sort order for the episode activity list.
    enum ActivitySortOrder: String, CaseIterable {
        case recent = "Recent"
        case byPodcast = "By Podcast"

        /// The picker's localized label; the raw value stays as the stable identity.
        var title: LocalizedStringResource {
            switch self {
            case .recent: LocalizedStringResource("activity.sort.recent", defaultValue: "Recent",
                                    comment: "Sort option on the Episode Activity screen: newest activity first, as one list.")
            case .byPodcast: LocalizedStringResource("activity.sort.byPodcast", defaultValue: "By Podcast",
                                       comment: "Sort option on the Episode Activity screen: activity grouped under one header per podcast.")
            }
        }
    }

    /// Sort episode actions by the given order.
    /// Extracted as a static method for testability.
    static func sortActions(_ actions: [EpisodeAction], by order: ActivitySortOrder) -> [EpisodeAction] {
        switch order {
        case .recent:
            return actions.sorted { $0.timestamp > $1.timestamp }
        case .byPodcast:
            return actions.sorted { ($0.podcast, $0.timestamp) < ($1.podcast, $1.timestamp) }
        }
    }


    @Environment(PodcastManager.self) private var podcastManager
    @Environment(SettingsManager.self) private var settings

    @State private var response: ProStatsResponse?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var selectedPeriod: StatsPeriod = .allTime
    @State private var activitySortOrder: ActivitySortOrder = .recent

    var body: some View {
        List {
            if isLoading && response == nil {
                Section {
                    HStack {
                        Spacer()
                        ProgressView("Loading stats…")
                        Spacer()
                    }
                    .padding()
                    .accessibilityLabel("Loading listening stats")
                }
            } else if let error = errorMessage, response == nil {
                Section {
                    ContentUnavailableView(
                        "Couldn't Load Stats",
                        systemImage: "exclamationmark.triangle",
                        description: Text(error)
                    )
                }
            } else if let resp = response {
                // ── Period Selector (Pro only) ─────────────────────────────
                if resp.tier == "pro" {
                    Section {
                        Picker("Period", selection: $selectedPeriod) {
                            ForEach(StatsPeriod.allCases) { period in
                                Text(period.label).tag(period)
                            }
                        }
                        .pickerStyle(.segmented)
                        .accessibilityHint("Filter stats by time period")
                    }
                }

                // ── Basic Stat Cards (all tiers) ──────────────────────────
                Section {
                    LazyVGrid(columns: [
                        GridItem(.flexible(), spacing: 12),
                        GridItem(.flexible(), spacing: 12)
                    ], spacing: 12) {
                        StatCard(
                            icon: "headphones",
                            iconColor: .blue,
                            title: LocalizedStringResource("stats.card.listenTime", defaultValue: "Listen Time",
                                                           comment: "Title of a listening-stats card showing how long the user listened in the selected period. Noun phrase."),
                            value: formatHours(resp.stats.totalListenTimeSec)
                        )
                        StatCard(
                            icon: "waveform",
                            iconColor: .purple,
                            title: "Episodes",
                            value: "\(resp.stats.uniqueEpisodes)"
                        )
                        StatCard(
                            icon: "antenna.radiowaves.left.and.right",
                            iconColor: .orange,
                            title: "Podcasts",
                            value: "\(resp.stats.uniquePodcasts)"
                        )
                        StatCard(
                            icon: "flame.fill",
                            iconColor: .red,
                            title: LocalizedStringResource("stats.card.streak", defaultValue: "Streak",
                                                           comment: "Title of a listening-stats card showing the number of consecutive days the user listened. Use the same word as in 'Current Streak' and 'Longest Streak'."),
                            value: streakText(resp.streak ?? 0)
                        )
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                }

                // ── Skip Breakdown (Pro only) ─────────────────────────────
                if resp.tier == "pro" {
                    Section("Time Saved") {
                        StatRow(label: LocalizedStringResource("stats.skips.total", defaultValue: "Total Skipped",
                                                               comment: "Row label in the Pro skip breakdown: total listening time skipped in the period. The value beside it is a duration."),
                                value: formatMins(resp.stats.totalSkippedSec ?? 0))
                        StatRow(label: LocalizedStringResource("stats.skips.manual", defaultValue: "Manual Skips",
                                                               comment: "Row label in the Pro skip breakdown: skips the user made with the skip buttons. The value beside it is a count and a duration."),
                                value: "\(resp.stats.manualSkipCount ?? 0) (\(formatMins(resp.stats.manualSkipsSec ?? 0)))")
                        StatRow(label: LocalizedStringResource("stats.skips.auto", defaultValue: "Auto-Skips",
                                                               comment: "Row label in the Pro skip breakdown: intros and outros skipped automatically. The value beside it is a count and a duration."),
                                value: "\(resp.stats.autoSkipCount ?? 0) (\(formatMins(resp.stats.autoSkipsSec ?? 0)))")
                        StatRow(label: LocalizedStringResource("stats.skips.chapter", defaultValue: "Chapter Skips",
                                                               comment: "Row label in the Pro skip breakdown: chapters the user skipped. The value beside it is a count and a duration."),
                                value: "\(resp.stats.chapterSkipCount ?? 0) (\(formatMins(resp.stats.chapterSkipsSec ?? 0)))")
                    }
                }

                // ── Daily Trend Chart (Pro only) ──────────────────────────
                if resp.tier == "pro", let trend = resp.dailyTrend, !trend.isEmpty {
                    Section("Daily Listening") {
                        Chart(trend) { entry in
                            BarMark(
                                x: .value("Date", entry.date),
                                y: .value("Minutes", entry.listenTimeSec / 60.0)
                            )
                            .foregroundStyle(.blue.gradient)
                            .cornerRadius(4)
                        }
                        .chartYAxisLabel("Minutes")
                        .chartXAxis {
                            AxisMarks(values: .stride(by: 7)) { value in
                                AxisValueLabel()
                            }
                        }
                        .frame(height: 200)
                        .accessibilityLabel(dailyTrendAccessibilityLabel(trend))
                    }
                }

                // ── Top Podcasts (Pro only) ────────────────────────────────
                if resp.tier == "pro", let topPodcasts = resp.topPodcasts, !topPodcasts.isEmpty {
                    Section("Top Podcasts") {
                        let maxTime = topPodcasts.first?.listenTimeSec ?? 1
                        ForEach(topPodcasts, id: \.podcastUrl) { entry in
                            let title = podcastManager.subscriptions
                                .first(where: { $0.url == entry.podcastUrl })?.title
                                ?? entry.podcastUrl
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(title)
                                        .font(.subheadline.bold())
                                        .lineLimit(1)
                                    Text("\(entry.episodeCount) episodes · \(formatHours(entry.listenTimeSec))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                // Listen time bar
                                GeometryReader { geo in
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(.blue.opacity(0.3))
                                        .frame(width: max(4, geo.size.width * CGFloat(entry.listenTimeSec / maxTime)))
                                }
                                .frame(width: 60, height: 8)
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(title), \(entry.episodeCount) episodes, \(formatHours(entry.listenTimeSec))")
                        }
                    }
                }

            } else {
                Section {
                    ContentUnavailableView(
                        "No Stats Yet",
                        systemImage: "chart.bar",
                        description: Text("Your listening stats will appear here once you've synced with YourPods Sync.")
                    )
                }
            }

            // ── Episode Activity List (all tiers) ─────────────────────
            if Self.showsActivityList {
                let allActions = Array(podcastManager.actionMap.values)
                let sortedActions = Self.sortActions(allActions, by: activitySortOrder)

                Section {
                    Picker("Sort", selection: $activitySortOrder) {
                        ForEach(ActivitySortOrder.allCases, id: \.self) { order in
                            Text(order.title).tag(order)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityHint("Sort episode activity")
                }

                if sortedActions.isEmpty {
                    Section {
                        ContentUnavailableView(
                            "No Episode Activity",
                            systemImage: "waveform",
                            description: Text("Your played episodes will appear here after syncing.")
                        )
                    }
                } else {
                    Section("Activity") {
                        ForEach(sortedActions) { action in
                            EpisodeActionRow(action: action, podcastManager: podcastManager)
                        }
                    }
                }
            }
        }
        .miniPlayerScrollInset()
        .navigationTitle(Self.navigationTitleText)
        .task { await loadStats() }
        .refreshable { await loadStats() }
        .onChange(of: selectedPeriod) { _, _ in
            Task { await loadStats() }
        }
    }

    // MARK: - Data Loading

    private func loadStats() async {
        guard let proClient = podcastManager.currentSyncClient as? YourPodsProClient else {
            errorMessage = StatsErrorCopy.requiresAccount
            return
        }

        isLoading = true
        errorMessage = nil

        do {
            response = try await proClient.getStats(since: selectedPeriod.sinceDate)
        } catch {
            if response == nil {
                errorMessage = error.localizedDescription
            }
        }

        isLoading = false
    }

    // MARK: - Formatting

    private func formatHours(_ secs: Double) -> String {
        DurationFormatting.compact(secs)
    }

    private func formatMins(_ secs: Double) -> String {
        // A stats figure is an unchecked wire double, and `Int(_:)` traps on one out of range: an unusable figure reads 0.
        let whole = EpisodeActionSyncService.wholeSeconds(fromWire: secs) ?? 0
        let minutes = whole / 60
        let seconds = whole % 60
        return String(localized: "format.duration.minutesSeconds", defaultValue: "\(minutes)m \(seconds)s",
                      comment: "Compact duration under an hour with seconds, e.g. '4m 30s'. Argument 1 is minutes, argument 2 seconds; both positional so word order can change. Use the same abbreviations as the other compact durations.")
    }

    private func streakText(_ days: Int) -> String {
        String(localized: "stats.streak.days", defaultValue: "\(days) days",
               comment: "Value of a listening-stats card: the number of consecutive days the user listened, e.g. '7 days'. Plural rules live here.")
    }

    // MARK: - Accessibility

    private func dailyTrendAccessibilityLabel(_ trend: [DailyTrendEntry]) -> String {
        let totalMins = EpisodeActionSyncService.wholeSeconds(fromWire: trend.reduce(0) { $0 + $1.listenTimeSec } / 60) ?? 0
        let days = trend.count
        return String(localized: "a11y.stats.dailyTrendChart",
                      defaultValue: "Daily listening chart, \(days) days, \(totalMins) total minutes",
                      comment: "VoiceOver label for the daily listening chart. First argument is a day count, second a total in minutes.")
    }
}

// MARK: - Stats Period

/// Time period selector for Pro-tier stats filtering.
enum StatsPeriod: String, CaseIterable, Identifiable {
    case week = "week"
    case month = "month"
    case year = "year"
    case allTime = "allTime"

    var id: String { rawValue }

    var label: LocalizedStringResource {
        switch self {
        case .week: LocalizedStringResource("stats.period.week", defaultValue: "This Week",
                                            comment: "Segment in the listening-stats period picker: statistics for the current week. Short segmented-control label.")
        case .month: LocalizedStringResource("stats.period.month", defaultValue: "This Month",
                                             comment: "Segment in the listening-stats period picker: statistics for the current month. Short segmented-control label.")
        case .year: LocalizedStringResource("stats.period.year", defaultValue: "This Year",
                                            comment: "Segment in the listening-stats period picker: statistics for the current year. Short segmented-control label.")
        case .allTime: LocalizedStringResource("stats.period.allTime", defaultValue: "All Time",
                                               comment: "Segment in the listening-stats period picker: statistics since the account began, with no date limit. Short segmented-control label.")
        }
    }

    /// Returns the `since` date for this period, or nil for all-time.
    var sinceDate: Date? {
        let cal = Calendar.current
        switch self {
        case .week:    return cal.date(byAdding: .day, value: -7, to: .now)
        case .month:   return cal.date(byAdding: .month, value: -1, to: .now)
        case .year:    return cal.date(byAdding: .year, value: -1, to: .now)
        case .allTime: return nil
        }
    }
}

// MARK: - Stat Card

/// A single stat card in the 2×2 grid (listen time, episodes, podcasts, streak).
private struct StatCard: View {
    let icon: String
    let iconColor: Color
    let title: LocalizedStringResource
    let value: String

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(iconColor)
            Text(value)
                .font(.title3.bold().monospacedDigit())
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .yourPodsGlass(role: .card, cornerRadius: 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "a11y.stats.card",
                                   defaultValue: "\(String(localized: title)), \(value)",
                                   comment: "VoiceOver label for a statistics card. Argument 1 is what is being measured, 2 the measurement — e.g. 'Episodes, 42'."))
    }
}

// MARK: - Stat Row

/// A label-value row for skip breakdown sections.
private struct StatRow: View {
    let label: LocalizedStringResource
    let value: String

    var body: some View {
        HStack {
            Text(label)
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
                .font(.subheadline.monospacedDigit())
        }
        // Combine label + value into one VoiceOver element: "Total Listen Time, 2h 30m"
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "a11y.stats.row",
                                   defaultValue: "\(String(localized: label)), \(value)",
                                   comment: "VoiceOver label for a statistics row. Argument 1 is what is being measured, 2 the measurement — e.g. 'Total Listen Time, 2h 30m'."))
    }
}
