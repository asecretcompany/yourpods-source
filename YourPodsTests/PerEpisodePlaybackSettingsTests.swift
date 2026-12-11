/// Per-Episode/Podcast Playback Settings & Bug Regression Tests
import XCTest
@testable import YourPods

// MARK: - From PerEpisodePlaybackSettingsTests.swift

// MARK: - Per-Episode Skip/Speed Settings Tests

@MainActor
final class PerEpisodePlaybackSettingsTests: XCTestCase {

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.removeObject(forKey: "savedQueue")
        UserDefaults.standard.removeObject(forKey: "savedCurrentItem")
        UserDefaults.standard.removeObject(forKey: "savedCurrentPosition")
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "savedQueue")
        UserDefaults.standard.removeObject(forKey: "savedCurrentItem")
        UserDefaults.standard.removeObject(forKey: "savedCurrentPosition")
        try await super.tearDown()
    }

    private func makeItem(
        id: String,
        title: String = "Episode",
        skipIntro: Int = 0,
        skipOutro: Int = 0,
        playbackSpeed: Float = 1.0
    ) -> QueueItem {
        QueueItem(
            id: id,
            title: title,
            podcastTitle: "Podcast",
            audioUrl: "https://example.com/\(id).mp3",
            artworkUrl: nil,
            durationSeconds: 3600,
            positionSeconds: 0,
            podcastUrl: "https://example.com/feed",
            pubDate: nil,
            skipIntroSeconds: skipIntro,
            skipOutroSeconds: skipOutro,
            playbackSpeed: playbackSpeed
        )
    }

    // MARK: - QueueItem carries settings

    func test_queueItem_carriesSkipIntroSeconds() {
        let item = makeItem(id: "ep1", skipIntro: 30)
        XCTAssertEqual(item.skipIntroSeconds, 30)
    }

    func test_queueItem_carriesSkipOutroSeconds() {
        let item = makeItem(id: "ep1", skipOutro: 20)
        XCTAssertEqual(item.skipOutroSeconds, 20)
    }

    func test_queueItem_carriesPlaybackSpeed() {
        let item = makeItem(id: "ep1", playbackSpeed: 1.5)
        XCTAssertEqual(item.playbackSpeed, 1.5)
    }

    func test_queueItem_defaultsToZeroSkipAndNormalSpeed() {
        let item = QueueItem(
            id: "ep1", title: "Episode", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 0,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        XCTAssertEqual(item.skipIntroSeconds, 0, "Default skipIntro should be 0")
        XCTAssertEqual(item.skipOutroSeconds, 0, "Default skipOutro should be 0")
        XCTAssertEqual(item.playbackSpeed, 1.0, "Default playbackSpeed should be 1.0")
    }

    // MARK: - Encode/Decode round-trip (backward compat)

    func test_queueItem_skipSettings_surviveEncodeDecode() {
        let original = makeItem(id: "ep1", skipIntro: 45, skipOutro: 15, playbackSpeed: 2.0)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try! encoder.encode(original)
        let decoded = try! decoder.decode(QueueItem.self, from: data)

        XCTAssertEqual(decoded.skipIntroSeconds, 45)
        XCTAssertEqual(decoded.skipOutroSeconds, 15)
        XCTAssertEqual(decoded.playbackSpeed, 2.0)
    }

    func test_queueItem_decodesWithMissingSkipFields_defaultsToZero() {
        // Simulates a QueueItem persisted BEFORE skip fields were added
        let json = """
        {
            "id": "old-ep",
            "title": "Old Episode",
            "podcastTitle": "Pod",
            "audioUrl": "https://example.com/old.mp3",
            "durationSeconds": 3600,
            "positionSeconds": 100,
            "podcastUrl": "https://example.com/feed"
        }
        """.data(using: .utf8)!

        let decoded = try! JSONDecoder().decode(QueueItem.self, from: json)
        XCTAssertEqual(decoded.skipIntroSeconds, 0, "Missing skipIntro should default to 0")
        XCTAssertEqual(decoded.skipOutroSeconds, 0, "Missing skipOutro should default to 0")
        XCTAssertEqual(decoded.playbackSpeed, 1.0, "Missing playbackSpeed should default to 1.0")
    }

    // MARK: - Auto-advance carries per-episode settings

    func test_autoAdvance_nextItemCarriesItsOwnSkipSettings() async throws {
        // GIVEN: Current item with skipIntro=0, next item with skipIntro=30
        let manager = AudioManager()
        try await manager.awaitQueueRestoration()
        let currentItem = makeItem(id: "ep-a", skipIntro: 0, skipOutro: 0)
        let nextItem = makeItem(id: "ep-b", skipIntro: 30, skipOutro: 20, playbackSpeed: 1.5)

        manager.currentItem = currentItem
        manager.appendToQueue([nextItem])
        manager.testableSetPlaybackState(position: 3595, duration: 3600)

        // WHEN: Auto-advance fires
        let result = manager.testableHandlePlaybackCompleted()

        // THEN: The new current item carries its own skip settings
        XCTAssertEqual(result.next?.id, "ep-b")
        XCTAssertEqual(result.next?.skipIntroSeconds, 30,
                       "Next item should carry its own skipIntro, not the previous item's")
        XCTAssertEqual(result.next?.skipOutroSeconds, 20,
                       "Next item should carry its own skipOutro")
        XCTAssertEqual(result.next?.playbackSpeed, 1.5,
                       "Next item should carry its own playbackSpeed")
        XCTAssertEqual(manager.currentItem?.skipIntroSeconds, 30)
    }

    func test_differentPodcasts_carryDifferentSkipValues() async throws {
        // GIVEN: A queue with items from two different podcasts
        let manager = AudioManager()
        try await manager.awaitQueueRestoration()
        let podA_ep = makeItem(id: "podA-ep1", title: "Podcast A Ep", skipIntro: 45, skipOutro: 10)
        let podB_ep = makeItem(id: "podB-ep1", title: "Podcast B Ep", skipIntro: 0, skipOutro: 0)

        manager.appendToQueue([podA_ep, podB_ep])

        // THEN: Each item in the queue retains its own settings
        XCTAssertEqual(manager.queue[0].skipIntroSeconds, 45)
        XCTAssertEqual(manager.queue[0].skipOutroSeconds, 10)
        XCTAssertEqual(manager.queue[1].skipIntroSeconds, 0)
        XCTAssertEqual(manager.queue[1].skipOutroSeconds, 0)
    }

    // MARK: - Skip outro detection uses currentItem field

    func test_skipOutro_detectsFromCurrentItemSetting() {
        // Verify the currentItem's skipOutroSeconds is accessible for detection
        let manager = AudioManager()
        let item = makeItem(id: "ep1", skipOutro: 15)
        manager.currentItem = item
        manager.testableSetPlaybackState(position: 3585, duration: 3600)

        // The skip outro detection should use currentItem.skipOutroSeconds
        let outroSeconds = manager.currentItem?.skipOutroSeconds ?? 0
        let shouldSkip = outroSeconds > 0 &&
            manager.currentDuration > 0 &&
            manager.currentPosition >= manager.currentDuration - Double(outroSeconds)

        XCTAssertTrue(shouldSkip,
                      "Should detect outro when position is within skipOutroSeconds of the end")
    }

    func test_skipOutro_doesNotTrigger_whenSettingIsZero() {
        let manager = AudioManager()
        let item = makeItem(id: "ep1", skipOutro: 0)
        manager.currentItem = item
        manager.testableSetPlaybackState(position: 3595, duration: 3600)

        let outroSeconds = manager.currentItem?.skipOutroSeconds ?? 0
        let shouldSkip = outroSeconds > 0 &&
            manager.currentDuration > 0 &&
            manager.currentPosition >= manager.currentDuration - Double(outroSeconds)

        XCTAssertFalse(shouldSkip,
                       "Should NOT detect outro when skipOutroSeconds is 0")
    }

    // MARK: - Bug fix: Skip outro must use instance var, not stale QueueItem value

    /// Reproduces the core bug: QueueItem.skipOutroSeconds is 0 (global setting,
    /// no per-podcast override), but the settingsResolver correctly resolved the
    /// global setting and stored it in AudioManager.skipOutroSeconds.
    /// The time observer's detection must use the instance var, not the QueueItem.
    func test_skipOutro_usesInstanceVarOverStaleQueueItem() {
        let manager = AudioManager()

        // QueueItem has skipOutroSeconds = 0 (no per-podcast override)
        let item = makeItem(id: "ep1", skipOutro: 0)
        manager.currentItem = item

        // Simulate what settingsResolver does in playEpisode:
        // it resolves the GLOBAL skip outro setting and sets the instance var
        manager.skipOutroSeconds = 30

        // Position is within 30s of the end
        manager.testableSetPlaybackState(position: 3575, duration: 3600)

        // Use the testable method that mirrors the exact production detection logic.
        // BEFORE FIX: testableShouldSkipOutro reads currentItem?.skipOutroSeconds (= 0)
        //   and the ?? fallback never fires because 0 is not nil → returns false
        // AFTER FIX: testableShouldSkipOutro reads self.skipOutroSeconds (= 30) → returns true
        XCTAssertTrue(manager.testableShouldSkipOutro(),
                       "Skip outro MUST trigger when instance var is set by resolver, even if QueueItem.skipOutroSeconds is 0")
    }

    /// Verifies that after settingsResolver updates the instance var,
    /// the detection logic correctly identifies the outro region.
    func test_skipOutro_instanceVarUpdatedByResolver_triggersDetection() {
        let manager = AudioManager()

        // Wire a resolver that returns skipOutro = 45 (global setting)
        manager.settingsResolver = { _ in
            return (skipIntro: 0, skipOutro: 45, speed: 1.0, skipForward: 30, skipBackward: 15)
        }

        // QueueItem has skipOutroSeconds = 0 (stale enqueue-time value)
        let item = makeItem(id: "ep1", skipOutro: 0)
        manager.currentItem = item

        // Simulate what playEpisode does: call resolver and apply
        if let resolver = manager.settingsResolver {
            let resolved = resolver(item)
            manager.skipOutroSeconds = resolved.skipOutro
        }

        // Position: 3560s of 3600s → 40s from end → within 45s outro
        manager.testableSetPlaybackState(position: 3560, duration: 3600)

        // Detection must use the resolver-updated instance var (45), not QueueItem (0)
        XCTAssertTrue(manager.testableShouldSkipOutro(),
                       "After resolver sets skipOutroSeconds to 45, detection at 3560/3600 must trigger")
    }

    // MARK: - Queue persistence with skip settings

    func test_queuePersistence_preservesSkipSettings() async throws {
        // GIVEN: Queue items with skip settings
        let fixture = try AudioPersistenceFixture()
        defer { try? fixture.cleanUp() }
        let manager1 = try await fixture.makeManager()
        let item = makeItem(id: "ep1", skipIntro: 30, skipOutro: 15, playbackSpeed: 1.75)
        manager1.appendToQueue([item])

        // WHEN: A new AudioManager restores the queue
        _ = try await manager1.flushQueuePersistence()
        let manager2 = try await fixture.makeManager()
        try await manager2.restoreQueue()

        // THEN: Skip settings survive the round-trip
        XCTAssertEqual(manager2.queue.count, 1)
        XCTAssertEqual(manager2.queue[0].skipIntroSeconds, 30)
        XCTAssertEqual(manager2.queue[0].skipOutroSeconds, 15)
        XCTAssertEqual(manager2.queue[0].playbackSpeed, 1.75)
    }
}
