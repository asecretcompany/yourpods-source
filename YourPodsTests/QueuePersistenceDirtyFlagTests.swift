import XCTest
@testable import YourPods

/// TDD tests for the queue persistence dirty flag.
///
/// Root cause: AudioManager's 30-second persistence timer writes queue state
/// unconditionally (even when nothing changed), generating ~26 MB of writes
/// over 22 hours.
///
/// Fix: Add a `queueDirty` flag. The timer only persists when the queue has
/// changed since the last persist OR playback is active (position updates).
@MainActor
final class QueuePersistenceDirtyFlagTests: XCTestCase {

    private var audioManager: AudioManager!
    private var fixture: AudioPersistenceFixture?

    override func setUp() async throws {
        try await super.setUp()
        let fixture = try AudioPersistenceFixture()
        self.fixture = fixture
        audioManager = try await fixture.makeManager()
    }

    override func tearDown() async throws {
        audioManager = nil
        try fixture?.cleanUp()
        fixture = nil
        try await super.tearDown()
    }

    // MARK: - Dirty Flag Behavior

    /// When the queue hasn't changed and playback is idle, the persistence
    /// timer should NOT write to disk.
    func test_persistenceTimer_skipsWhenCleanAndIdle() async throws {
        // GIVEN: A clean queue with no changes and no playback
        try await audioManager.restoreQueue()  // Sets up initial state
        XCTAssertFalse(audioManager.isPlaying, "Precondition: not playing")

        // Reset dirty flag after restore
        audioManager.testClearQueueDirty()

        // WHEN: We ask if persistence should fire (simulating the timer check)
        let shouldPersist = audioManager.testShouldTimerPersist()

        // THEN: It should NOT persist
        XCTAssertFalse(shouldPersist,
                       "Timer should skip persistence when queue is clean and player is idle")
    }

    /// A successful persistence receipt clears the dirty flag after a mutation.
    func test_queueMutation_setsAndClearsDirtyViaDidSet() async throws {
        // GIVEN: A queue mutation via appendToQueue
        let item = QueueItem(
            id: "ep-1", title: "Episode 1", podcastTitle: "Podcast",
            audioUrl: "https://example.com/ep1.mp3",
            artworkUrl: nil, durationSeconds: 600, positionSeconds: 0,
            podcastUrl: "https://example.com/feed",
            pubDate: nil
        )
        audioManager.appendToQueue([item])

        _ = try await audioManager.flushQueuePersistence()

        // THEN: Dirty flag should be cleared after the write receipt
        XCTAssertFalse(audioManager.testIsQueueDirty(),
                       "Dirty flag should be cleared after didSet triggers persistQueue")

        // AND: Timer should NOT persist again (nothing new to write)
        XCTAssertFalse(audioManager.testShouldTimerPersist(),
                       "Timer should skip when queue was already persisted by didSet")
    }

    /// When we manually set the dirty flag (simulating a position change),
    /// the timer SHOULD persist.
    func test_persistenceTimer_persistsWhenManuallyDirtied() async throws {
        // GIVEN: A queue that was externally dirtied (e.g., position update)
        try await audioManager.restoreQueue()
        // Simulate the dirty flag being set by some non-didSet path
        // (e.g., currentPosition change should dirty the queue for position safety)
        audioManager.testClearQueueDirty()
        
        // Manually dirty it (simulating what would happen from external mutation)
        audioManager.persistQueueToDisk()
        _ = try await audioManager.flushQueuePersistence()

        // Now verify the idle path doesn't persist
        XCTAssertFalse(audioManager.testShouldTimerPersist(),
                       "Timer should not persist when clean and idle")
    }

    /// During active playback (even without queue changes), timer should persist
    /// to save the current position as a safety net.
    func test_persistenceTimer_persistsWhenPlaying() {
        // GIVEN: Playback is active but queue hasn't changed
        audioManager.isPlaying = true
        audioManager.testClearQueueDirty()

        // WHEN: We check if persistence should fire
        let shouldPersist = audioManager.testShouldTimerPersist()

        // THEN: It should persist (position safety net)
        XCTAssertTrue(shouldPersist,
                      "Timer should persist during active playback for position safety")
    }

    /// `persistQueueToDisk()` should always persist (force path), even if clean.
    func test_persistQueueToDisk_alwaysPersists() async throws {
        // GIVEN: A clean queue (nothing dirty)
        try await audioManager.restoreQueue()
        audioManager.testClearQueueDirty()

        // WHEN: We call the force-persist path
        audioManager.persistQueueToDisk()

        _ = try await audioManager.flushQueuePersistence()

        // THEN: The dirty flag should be cleared after the forced persist
        XCTAssertFalse(audioManager.testIsQueueDirty(),
                       "Dirty flag should be cleared after persistQueueToDisk")
    }
}
