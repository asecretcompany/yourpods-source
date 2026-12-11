import XCTest
@testable import YourPods

/// Listening Stats paints the cached numbers first, then always recomputes, so a visit never shows the first
/// cached result forever (audit 10.2, view half of 11.7).
@MainActor
final class HistoryViewStatsLoadTests: XCTestCase {

    private func stats(completed: Int) -> ListeningStats {
        ListeningStats(totalListeningSeconds: 0, episodesCompleted: completed, currentStreak: 0, longestStreak: 0,
                       podcastBreakdowns: [:], dailyListening: [:], topPodcasts: [], lastUpdated: Date())
    }

    func test_aCachedVisit_showsTheCacheThenTheFreshNumbers() async {
        var shown: [Int] = []
        await HistoryView.loadStats(cached: { self.stats(completed: 1) },
                                    compute: { self.stats(completed: 3) },
                                    show: { shown.append($0.episodesCompleted) })
        XCTAssertEqual(shown, [1, 3])
    }
}
