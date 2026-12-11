import XCTest
@testable import YourPods

/// Undo for bulk and selected episode actions.
///
/// "Mark All as Played" told the user, truthfully, that it could not be undone
/// — one mis-tap wrote every episode of a show to played with no way back. The
/// undo record captures each episode's *prior* state before the action lands,
/// so undo restores what was actually there rather than guessing an inverse.
///
/// It is durable, not just a toast: the toast is the fast path, but the entry
/// outlives it so the user who notices tomorrow can still get their show back.
final class BulkActionUndoTests: XCTestCase {

    private var defaults: UserDefaults!
    private let suite = "BulkActionUndoTests"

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

    private func makeStore(maxEntries: Int = 10) -> BulkActionUndoStore {
        BulkActionUndoStore(defaults: defaults, maxEntries: maxEntries)
    }

    private func entry(
        id: String = "e1",
        kind: BulkActionUndo.Kind = .markPlayed,
        podcastUrl: String = "https://example.com/feed",
        performedAt: Date = Date(),
        states: [BulkActionUndo.PriorState] = [
            .init(guid: "ep-1", wasPlayed: false, wasHidden: false, listenedSeconds: 0)
        ]
    ) -> BulkActionUndo {
        BulkActionUndo(id: id, kind: kind, podcastUrl: podcastUrl,
                       podcastTitle: "Test Pod", performedAt: performedAt, priorStates: states)
    }

    // MARK: - Recording and reading back

    func test_recordedEntry_survivesANewStoreOverTheSameDefaults() {
        makeStore().record(entry(states: [
            .init(guid: "ep-1", wasPlayed: false, wasHidden: true, listenedSeconds: 42)
        ]))

        let reloaded = makeStore().entries()

        XCTAssertEqual(reloaded.count, 1, "the record must be durable, not in-memory — a toast is not an undo")
        XCTAssertEqual(reloaded.first?.priorStates.first?.wasHidden, true)
        XCTAssertEqual(reloaded.first?.priorStates.first?.listenedSeconds, 42)
    }

    func test_entriesAreNewestFirst() {
        let store = makeStore()
        // Recent, not an epoch constant: `entries()` prunes anything past the
        // retention window, so a 1970 fixture is dropped before ordering is
        // ever tested. (It was, and this test caught it.)
        let old = Date().addingTimeInterval(-3_600)
        store.record(entry(id: "older", performedAt: old))
        store.record(entry(id: "newer", performedAt: old.addingTimeInterval(60)))

        XCTAssertEqual(store.entries().map(\.id), ["newer", "older"])
    }

    func test_mostRecent_isScopedToOnePodcast() {
        let store = makeStore()
        let base = Date().addingTimeInterval(-3_600)
        store.record(entry(id: "other", podcastUrl: "https://other.example/feed", performedAt: base.addingTimeInterval(60)))
        store.record(entry(id: "mine", podcastUrl: "https://mine.example/feed", performedAt: base))

        XCTAssertEqual(store.mostRecent(forPodcastUrl: "https://mine.example/feed")?.id, "mine",
                       "a newer action on a different show must not be offered as this show's undo")
        XCTAssertNil(store.mostRecent(forPodcastUrl: "https://nothing.example/feed"))
    }

    // MARK: - Consuming

    /// Undo is one-shot: applying it must take the entry out, or the button
    /// stays live and a second tap re-applies a now-stale restore.
    func test_removeConsumesTheEntry_durably() {
        let store = makeStore()
        store.record(entry(id: "e1"))

        store.remove(id: "e1")

        XCTAssertEqual(store.entries(), [])
        XCTAssertEqual(makeStore().entries(), [], "the removal must be persisted, not only in memory")
    }

    // MARK: - Bounds

    /// The log is a convenience, not an archive — it must not grow without
    /// bound in UserDefaults.
    func test_keepsOnlyTheMostRecentEntries() {
        let store = makeStore(maxEntries: 3)
        let base = Date().addingTimeInterval(-3_600)
        for i in 0..<5 {
            store.record(entry(id: "e\(i)", performedAt: base.addingTimeInterval(Double(i))))
        }

        XCTAssertEqual(store.entries().map(\.id), ["e4", "e3", "e2"])
    }

    /// EDGE: an entry older than the retention window is dropped on read. A
    /// month-old restore would put back state the user has since changed by
    /// hand.
    func test_prunesEntriesOlderThanTheRetentionWindow() {
        let store = makeStore()
        store.record(entry(id: "ancient", performedAt: Date().addingTimeInterval(-31 * 86_400)))
        store.record(entry(id: "recent", performedAt: Date()))

        XCTAssertEqual(store.entries().map(\.id), ["recent"])
    }

    // MARK: - Describing the action

    /// The toast and the settings row both name the action, so the label has
    /// to come from the entry rather than each call site inventing one.
    func test_everyKindHasADistinctUndoLabel() {
        let labels = BulkActionUndo.Kind.allCases.map { kind in
            entry(kind: kind, states: [
                .init(guid: "a", wasPlayed: false, wasHidden: false, listenedSeconds: 0),
                .init(guid: "b", wasPlayed: false, wasHidden: false, listenedSeconds: 0),
            ]).undoDescription
        }

        XCTAssertEqual(Set(labels).count, BulkActionUndo.Kind.allCases.count,
                       "two kinds sharing a label make the undo row ambiguous")
        for label in labels {
            XCTAssertTrue(label.contains("2"), "the label must say how many episodes it covers — got '\(label)'")
        }
    }

    // MARK: - Decoding once per change

    func test_mostRecent_decodesTheLogOnce_untilItChanges() throws {
        makeStore().record(entry(id: "e1"))                  // written earlier, as by a previous launch
        let counting = try XCTUnwrap(CountingUndoDefaults(suiteName: suite))
        let store = BulkActionUndoStore(defaults: counting)
        XCTAssertEqual(store.mostRecent(forPodcastUrl: "https://example.com/feed")?.id, "e1")
        XCTAssertEqual(store.mostRecent(forPodcastUrl: "https://example.com/feed")?.id, "e1")
        XCTAssertEqual(counting.undoLogReads, 1, "one decode until the log changes")
        store.record(entry(id: "e2", performedAt: Date().addingTimeInterval(1)))
        XCTAssertEqual(store.mostRecent(forPodcastUrl: "https://example.com/feed")?.id, "e2")
        XCTAssertEqual(counting.undoLogReads, 1, "a write refreshes the cache without reading back")
    }
}

// Concurrency-safety: test-only; read and written on the test's thread.
private final class CountingUndoDefaults: UserDefaults, @unchecked Sendable {
    private(set) var undoLogReads = 0
    override func data(forKey defaultName: String) -> Data? {
        if defaultName == "bulkActionUndoLog" { undoLogReads += 1 }
        return super.data(forKey: defaultName)
    }
}
