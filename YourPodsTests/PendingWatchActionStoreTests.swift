import XCTest
@testable import YourPods

/// The phone's list of Watch actions for episodes it has not seen yet: bounded by count and age,
/// one entry per episode and kind, newest observation wins.
final class PendingWatchActionStoreTests: XCTestCase {

    private var defaults: UserDefaults!
    private let suite = "PendingWatchActionStoreTests"
    private let now = Date(timeIntervalSince1970: 1_791_194_400)

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
        super.tearDown()
    }

    private func action(_ guid: String, _ kind: PendingWatchAction.Kind = .markAsPlayed,
                        minutesAgo: Double = 0, position: Int? = nil,
                        feedUrl: String = "https://example.com/feed") -> PendingWatchAction {
        PendingWatchAction(kind: kind, guid: guid, feedUrl: feedUrl, position: position,
                           eventTime: now.addingTimeInterval(-minutesAgo * 60))
    }

    func test_record_keepsEntries_acrossInstances() {
        PendingWatchActionStore(defaults: defaults).record(action("a"), now: now)
        XCTAssertEqual(PendingWatchActionStore(defaults: defaults).entries(now: now), [action("a")])
    }

    func test_record_newestObservationWins_perEpisodeAndKind() {
        let store = PendingWatchActionStore(defaults: defaults)
        store.record(action("a", .updateProgress, minutesAgo: 5, position: 100), now: now)
        store.record(action("a", .updateProgress, minutesAgo: 1, position: 300), now: now)
        store.record(action("a", .updateProgress, minutesAgo: 9, position: 50), now: now)  // arrived late
        store.record(action("a", .markAsPlayed, minutesAgo: 2), now: now)
        XCTAssertEqual(store.entries(now: now), [
            action("a", .updateProgress, minutesAgo: 1, position: 300),
            action("a", .markAsPlayed, minutesAgo: 2),
        ])
    }

    /// EDGE: one minute either side of the 30-day retention.
    func test_entries_dropThoseOlderThanThirtyDays() {
        let store = PendingWatchActionStore(defaults: defaults)
        store.record(action("old", minutesAgo: 30 * 24 * 60 + 1), now: now)
        store.record(action("fresh", minutesAgo: 30 * 24 * 60 - 1), now: now)
        XCTAssertEqual(store.entries(now: now).map(\.guid), ["fresh"])
    }

    /// EDGE: past the cap the oldest entries go. Recorded oldest first, so only the sort in
    /// `record` keeps the newest.
    func test_record_capsTheList_keepingTheNewest() {
        let store = PendingWatchActionStore(defaults: defaults, maxEntries: 3)
        for minute in (0..<5).reversed() {
            store.record(action("e\(minute)", minutesAgo: Double(minute)), now: now)
        }
        XCTAssertEqual(store.entries(now: now).map(\.guid), ["e0", "e1", "e2"])
    }

    func test_remove_dropsOnlyTheAppliedEntries() {
        let store = PendingWatchActionStore(defaults: defaults)
        let otherFeed = action("a", minutesAgo: 2, feedUrl: "https://other.example.com/feed")
        let progress = action("a", .updateProgress, minutesAgo: 3, position: 60)
        store.record(action("a"), now: now)
        store.record(action("b", minutesAgo: 1), now: now)
        store.record(otherFeed, now: now)
        store.record(progress, now: now)
        store.remove([action("a")], now: now)
        XCTAssertEqual(store.entries(now: now), [action("b", minutesAgo: 1), otherFeed, progress],
                       "the same guid on another feed, or of another kind, is another entry")
    }
}
