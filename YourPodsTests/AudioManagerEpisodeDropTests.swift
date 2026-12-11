import XCTest
@testable import YourPods

@MainActor
final class AudioManagerEpisodeDropTests: XCTestCase {
    private static let persistenceKeys = ["savedQueue", "savedCurrentItem", "savedCurrentPosition", "savedPlaybackEventTime"]
    private var fixture: AudioPersistenceFixture!
    private var audio: AudioManager!

    override func setUp() async throws {
        try await super.setUp()
        fixture = try AudioPersistenceFixture()
        audio = try await fixture.makeManager()
    }

    override func tearDown() async throws {
        audio.onQueueChanged = nil
        audio.onQueueMembershipChanged = nil
        _ = try await audio.flushQueuePersistence()
        audio = nil
        try fixture.cleanUp()
        fixture = nil
        try await super.tearDown()
    }

    private func item(_ id: String, feed: String = "https://example.com/feed") -> QueueItem {
        QueueItem(id: id, title: "Episode \(id)", podcastTitle: "Podcast",
                  audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil,
                  durationSeconds: 600, podcastUrl: feed, pubDate: nil)
    }

    private func seedQueue() -> QueueItem {
        var current = item("current")
        current.positionSeconds = 41
        current.localFileUrl = URL(fileURLWithPath: "/saved/current.mp3")
        current.authHeaders = ["Authorization": "Basic retained"]
        current.chaptersJSON = "[]"
        current.transcriptUrl = "https://example.com/current.vtt"
        current.skipIntroSeconds = 12
        current.playbackSpeed = 1.5
        audio.currentItem = current
        audio.testableSetPlaybackState(position: 147, duration: 600)
        audio.playbackRate = 1.5
        audio.isBuffering = true
        audio.errorMessage = "Retained state"
        audio.replaceQueue([item("a"), item("b"), item("c")])
        audio.testClearQueueDirty()
        return current
    }

    // Catches multiple assignments/notifications or any attempt to load or switch playback.
    func test_mixedDrop_notifiesOnceAndPreservesCurrentPlaybackInPlayingAndPausedStates() {
        let current = seedQueue()
        let originalPlayer = audio.testablePlayerIdentity
        let originalEventTime = audio.playbackEventTime
        let originalNowPlayingToken = audio.testableNowPlayingLoadToken
        for playing in [false, true] {
            audio.onQueueChanged = nil
            audio.onQueueMembershipChanged = nil
            audio.replaceQueue([item("a"), item("b"), item("c")])
            audio.isPlaying = playing
            var queueChanges = 0
            var membershipChanges = 0
            audio.onQueueChanged = { queueChanges += 1 }
            audio.onQueueMembershipChanged = { membershipChanges += 1 }

            XCTAssertTrue(audio.insertDroppedQueueItems([item("c"), item("x")], before: "b"))
            XCTAssertEqual(audio.queue, [item("a"), item("c"), item("x"), item("b")])
            XCTAssertEqual(queueChanges, 1)
            XCTAssertEqual(membershipChanges, 1)
            XCTAssertEqual(audio.currentItem, current)
            XCTAssertEqual(audio.currentPosition, 147)
            XCTAssertEqual(audio.currentDuration, 600)
            XCTAssertEqual(audio.isPlaying, playing)
            XCTAssertEqual(audio.playbackRate, 1.5)
            XCTAssertTrue(audio.isBuffering)
            XCTAssertEqual(audio.errorMessage, "Retained state")
            XCTAssertEqual(audio.playbackEventTime, originalEventTime)
            XCTAssertEqual(audio.testableNowPlayingLoadToken, originalNowPlayingToken)
            XCTAssertEqual(audio.testablePlayerIdentity, originalPlayer)
            XCTAssertNil(audio.testablePlayerItemUrl)
            XCTAssertEqual(audio.testablePlayerRate, 0)
            XCTAssertFalse(audio.testableIsLoadingNewEpisode)
        }
        audio.isPlaying = false
    }

    // Catches persisting or notifying rejected/stale/no-op events, even without an order change.
    func test_rejectedEvents_leaveQueueCallbacksDirtyFlagAndPersistenceUnchanged() {
        let current = seedQueue()
        let cases: [(String, [QueueItem], String?)] = [
            ("stale destination", [item("x")], "gone"),
            ("no-op", [item("c")], nil),
            ("current source", [item("x"), item("current")], "b"),
            ("GUID feed collision", [item("x"), item("c", feed: "https://other.example/feed")], "b")
        ]
        var queueChanges = 0
        var membershipChanges = 0
        audio.onQueueChanged = { queueChanges += 1 }
        audio.onQueueMembershipChanged = { membershipChanges += 1 }
        let originalQueue = audio.queue
        let originalDirty = audio.testIsQueueDirty()
        let persisted = fixture.defaults.dictionaryRepresentation().filter { Self.persistenceKeys.contains($0.key) }
        for (name, incoming, destination) in cases {
            XCTAssertFalse(audio.insertDroppedQueueItems(incoming, before: destination), name)
            XCTAssertEqual(audio.queue, originalQueue, name)
            XCTAssertEqual(audio.currentItem, current, name)
            XCTAssertEqual(audio.testIsQueueDirty(), originalDirty, name)
            XCTAssertEqual(queueChanges, 0, name)
            XCTAssertEqual(membershipChanges, 0, name)
            let after = fixture.defaults.dictionaryRepresentation().filter { Self.persistenceKeys.contains($0.key) }
            XCTAssertTrue(NSDictionary(dictionary: persisted).isEqual(to: after), name)
            XCTAssertNil(audio.testablePlayerItemUrl, name)
        }
    }

    // Catches bypassing the queue observer's persistence path or saving an intermediate order.
    func test_dropPersistenceRoundTrip_restoresFinalOrderAndCurrentPositionWithoutAudio() async throws {
        _ = seedQueue()
        var twin = item("c")
        twin.positionSeconds = 222
        twin.chaptersUrl = "https://example.com/c-chapters.json"
        audio.replaceQueue([item("a"), item("b"), twin])
        XCTAssertTrue(audio.insertDroppedQueueItems([item("c"), item("x")], before: "b"))
        _ = try await audio.flushQueuePersistence()
        let persisted = try XCTUnwrap(fixture.defaults.data(forKey: "savedQueue"))
        let decoded = try JSONDecoder().decode([QueueItem].self, from: persisted)
        XCTAssertEqual(decoded, [item("a"), twin, item("x"), item("b")])
        let restored = try await fixture.makeManager()
        try await restored.restoreQueue()
        XCTAssertEqual(restored.queue, [item("a"), twin, item("x"), item("b")])
        XCTAssertEqual(restored.currentItem?.id, "current")
        XCTAssertEqual(restored.currentPosition, 147)
        XCTAssertFalse(restored.isPlaying)
        XCTAssertNil(restored.testablePlayerItemUrl)
        XCTAssertNil(audio.testablePlayerItemUrl)
    }
}
