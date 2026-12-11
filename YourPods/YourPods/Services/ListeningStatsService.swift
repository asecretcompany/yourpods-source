import Foundation
import os

/// Per-podcast listening stats breakdown
struct PodcastStats: Codable, Identifiable {
    var id: String { podcastUrl }
    let podcastUrl: String
    let podcastTitle: String
    let logoUrl: String?
    var totalTimeSeconds: Int
    var episodeCount: Int
}

/// Aggregate listening statistics computed from episode actions.
struct ListeningStats: Codable {
    let totalListeningSeconds: Int
    let episodesCompleted: Int
    let currentStreak: Int
    let longestStreak: Int
    let podcastBreakdowns: [String: PodcastStats]
    let dailyListening: [String: Int]  // ISO date → seconds
    let topPodcasts: [PodcastStats]
    let lastUpdated: Date
    
    var totalListeningDuration: TimeInterval { TimeInterval(totalListeningSeconds) }
    
    static let empty = ListeningStats(
        totalListeningSeconds: 0, episodesCompleted: 0,
        currentStreak: 0, longestStreak: 0,
        podcastBreakdowns: [:], dailyListening: [:],
        topPodcasts: [], lastUpdated: Date()
    )
}

/// Service that computes and caches listening statistics.
struct ListeningStatsService {
    private static let logger = Logger(subsystem: "com.yourpods", category: "ListeningStats")
    private static let cacheKey = "listening_stats_cache"
    
    // MARK: - Cache

    static func loadFromCache() -> ListeningStats? {
        guard let data = UserDefaults.standard.data(forKey: cacheKey) else { return nil }
        return try? JSONDecoder().decode(ListeningStats.self, from: data)
    }

    static func saveToCache(_ stats: ListeningStats) {
        if let data = try? JSONEncoder().encode(stats) {
            UserDefaults.standard.set(data, forKey: cacheKey)
        }
    }

    static func clearCache() {
        UserDefaults.standard.removeObject(forKey: cacheKey)
    }

    /// Compute the stats from the live action map and save them as the cache, so the cache is only ever a first paint
    /// (Listening Stats) or a fallback (Siri without a live source), never the answer itself (audit 10.2).
    static func computeAndCache(actions: [EpisodeAction],
                                subscriptions: [Podcast],
                                completionRemainingSeconds: Int) -> ListeningStats {
        let stats = computeStats(actions: actions, subscriptions: subscriptions,
                                 completionRemainingSeconds: completionRemainingSeconds)
        saveToCache(stats)
        return stats
    }

    // MARK: - Helpers

    /// Canonical day-bucket key for dailyListening. Extracted so intents slice the
    /// same buckets the stats screen writes.
    static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        calendar.startOfDay(for: date).formatted(dayKeyStyle)
    }

    /// One Sendable ISO-8601 format for every day key: `dayKey` runs once per listening segment (audit 10.11).
    private static let dayKeyStyle = Date.ISO8601FormatStyle()

    /// Sum of listening minutes over the last `daysBack` days (including today).
    static func minutes(in dailyListening: [String: Int], daysBack: Int,
                        from now: Date = Date(), calendar: Calendar = .current) -> Int {
        var seconds = 0
        for offset in 0..<daysBack {
            guard let day = calendar.date(byAdding: .day, value: -offset, to: now) else { continue }
            seconds += dailyListening[dayKey(for: day, calendar: calendar)] ?? 0
        }
        return seconds / 60
    }
    
    // MARK: - Compute
    
    /// - Parameter completionRemainingSeconds: the user's "how near the end counts as
    ///   finished" setting. Defaulted so the ~dozen existing call sites keep working, and
    ///   defaulted to the **shipped value** rather than `0` — at `0` this screen would go on
    ///   reporting the old, stricter count for anyone who never opens Settings, which is the
    ///   failure this parameter exists to remove.
    static func computeStats(actions: [EpisodeAction],
                             subscriptions: [Podcast],
                             completionRemainingSeconds: Int = EpisodeCompletionRule.defaultCompletionRemainingSeconds) -> ListeningStats {
        guard !actions.isEmpty else { return .empty }
        
        let sorted = actions.sorted { $0.timestamp < $1.timestamp }
        
        var totalSeconds = 0
        var completedCount = 0
        var breakdowns: [String: PodcastStats] = [:]
        var dailySeconds: [String: Int] = [:]
        
        // First wins, as `subscriptions.first { $0.url == podUrl }` did; built once, not scanned per episode group.
        let subscriptionsByURL = Dictionary(subscriptions.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })

        // Group by episode
        var episodeActions: [String: [EpisodeAction]] = [:]
        for action in sorted {
            let key = action.guid ?? action.episode
            episodeActions[key, default: []].append(action)
        }
        
        for (_, epActions) in episodeActions {
            let first = epActions[0]
            let podUrl = first.podcast
            
            let podcast = subscriptionsByURL[podUrl]
            
            // Skip actions from podcasts the user is not subscribed to.
            // gPodder sync stores actions for ALL podcasts (including those
            // unsubscribed or from other devices). Without this guard, they
            // appear as "Unknown Podcast" in the stats view.
            if podcast == nil && !subscriptions.isEmpty {
                continue
            }
            
            let title = podcast?.title ?? "Unknown Podcast"
            let logo = podcast?.logoUrl
            
            if breakdowns[podUrl] == nil {
                breakdowns[podUrl] = PodcastStats(
                    podcastUrl: podUrl, podcastTitle: title,
                    logoUrl: logo, totalTimeSeconds: 0, episodeCount: 0
                )
            }
            
            var epSeconds = 0
            for action in epActions {
                if let started = action.started, let pos = action.position, pos > started {
                    let segment = pos - started
                    epSeconds += segment

                    let date = Date(timeIntervalSince1970: TimeInterval(action.timestamp))
                    let dayKeyStr = Self.dayKey(for: date)
                    dailySeconds[dayKeyStr, default: 0] += segment
                }
            }
            
            // Fallback: max position
            if epSeconds == 0 {
                let maxPos = epActions.compactMap(\.position).max() ?? 0
                epSeconds = maxPos
                if let lastTs = epActions.last?.timestamp {
                    let date = Date(timeIntervalSince1970: TimeInterval(lastTs))
                    let dayKeyStr = Self.dayKey(for: date)
                    dailySeconds[dayKeyStr, default: 0] += maxPos
                }
            }
            
            totalSeconds += epSeconds
            breakdowns[podUrl]?.totalTimeSeconds += epSeconds
            breakdowns[podUrl]?.episodeCount += 1
            
            // Completion check — through `EpisodeCompletionRule`, not a local copy.
            //
            // This was `pos >= Int(Double(total) * 0.95)`: a third hand-written definition of
            // "finished", with no 80% floor and no configurable clause. It decides the
            // "episodes finished" tile on this screen, and nothing compared it against what
            // the app actually marks played — so the two could disagree indefinitely and both
            // numbers would look plausible.
            //
            // They already did. A show with a Skip Outro above 5% of its duration has been
            // marked played at the 80% floor and counted here at 95% since long before the
            // completion work. `completionRemainingSec` widens that: at the default a 10:00
            // episode is marked played at 9:00, and the old rule would not have counted it.
            if let last = epActions.last, let total = last.total, let pos = last.position,
               total > 0,
               pos >= EpisodeCompletionRule.effectiveCompletionThreshold(
                   totalDuration: total,
                   skipOutroSeconds: podcast?.effectiveSettings.skipOutroSeconds ?? 0,
                   completionRemainingSeconds: completionRemainingSeconds
               ) {
                completedCount += 1
            }
        }
        
        // Streaks
        let sortedDays = dailySeconds.keys.sorted()
        let dayDates = sortedDays.compactMap { try? Date($0, strategy: dayKeyStyle) }
        
        var currentStreak = 0
        var longestStreak = 0
        
        if !dayDates.isEmpty {
            var temp = 1
            for i in 0..<(dayDates.count - 1) {
                let diff = Calendar.current.dateComponents([.day], from: dayDates[i], to: dayDates[i+1]).day ?? 0
                if diff == 1 { temp += 1 } else { longestStreak = max(longestStreak, temp); temp = 1 }
            }
            longestStreak = max(longestStreak, temp)
            
            let today = Calendar.current.startOfDay(for: Date())
            if let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: today),
               let last = dayDates.last, last >= yesterday {
                currentStreak = 1
                for i in stride(from: dayDates.count - 1, through: 1, by: -1) {
                    let diff = Calendar.current.dateComponents([.day], from: dayDates[i-1], to: dayDates[i]).day ?? 0
                    if diff == 1 { currentStreak += 1 } else { break }
                }
            }
        }
        
        let topPods = breakdowns.values.sorted { $0.totalTimeSeconds > $1.totalTimeSeconds }
        
        return ListeningStats(
            totalListeningSeconds: totalSeconds,
            episodesCompleted: completedCount,
            currentStreak: currentStreak,
            longestStreak: longestStreak,
            podcastBreakdowns: breakdowns,
            dailyListening: dailySeconds,
            topPodcasts: Array(topPods.prefix(5)),
            lastUpdated: Date()
        )
    }
}
