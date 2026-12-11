import XCTest
import AVFoundation
@testable import YourPods

// MARK: - Audio Route Change (pause-on-unplug) Tests

@MainActor
final class AudioManagerRouteChangeTests: XCTestCase {

    private func makeItem(id: String) -> QueueItem {
        QueueItem(
            id: id,
            title: "Episode",
            podcastTitle: "Podcast",
            audioUrl: "https://example.com/\(id).mp3",
            artworkUrl: nil,
            durationSeconds: 3600,
            positionSeconds: 0,
            podcastUrl: "https://example.com/feed",
            pubDate: nil
        )
    }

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

    // MARK: - Pure decision (table-driven)

    func test_routeChangeShouldPause_onlyForOldDeviceUnavailable() {
        let cases: [(AVAudioSession.RouteChangeReason, Bool)] = [
            (.oldDeviceUnavailable, true),
            (.newDeviceAvailable, false),
            (.categoryChange, false),
            (.override, false),
            (.routeConfigurationChange, false),
            (.wakeFromSleep, false),
            (.noSuitableRouteForCategory, false),
            (.unknown, false),
        ]
        for (reason, expected) in cases {
            XCTAssertEqual(
                AudioManager.routeChangeShouldPause(reason: reason), expected,
                "reason \(reason.rawValue) should\(expected ? "" : " not") pause"
            )
        }
    }

    // MARK: - Output route refresh

    func test_refreshOutputRouteIsAirPlay_followsTheInjectedReader() {
        let audio = AudioManager()
        var airPlay = true
        audio.currentRouteIsAirPlay = { airPlay }
        audio.refreshOutputRouteIsAirPlay()
        XCTAssertTrue(audio.outputRouteIsAirPlayForTest)
        airPlay = false
        audio.refreshOutputRouteIsAirPlay()
        XCTAssertFalse(audio.outputRouteIsAirPlayForTest)
    }

    // MARK: - Testable handler

    func test_handleRouteChange_pausesWhenPlaying_andOldDeviceUnavailable() {
        let manager = AudioManager()
        manager.currentItem = makeItem(id: "ep-1")
        // Production only reaches isPlaying == true through play(), which sets
        // playback intent first — the rate observer mirrors the engine, it does
        // not express intent. Seed both, or this is an unreachable state.
        manager.setWantsPlaybackForTest(true)
        manager.isPlaying = true

        let didPause = manager.testableHandleRouteChange(reason: .oldDeviceUnavailable)

        XCTAssertTrue(didPause, "Should pause when playing and the old device became unavailable")
        XCTAssertFalse(manager.isPlaying, "Playback should be paused after the route disappeared")
    }

    func test_handleRouteChange_noOpWhenAlreadyPaused() {
        let manager = AudioManager()
        manager.currentItem = makeItem(id: "ep-1")
        manager.isPlaying = false

        let didPause = manager.testableHandleRouteChange(reason: .oldDeviceUnavailable)

        XCTAssertFalse(didPause, "Nothing to pause when already paused")
        XCTAssertFalse(manager.isPlaying)
    }

    func test_handleRouteChange_neverPausesOnOtherReasons_andNeverResumes() {
        let manager = AudioManager()
        manager.currentItem = makeItem(id: "ep-1")
        // Production only reaches isPlaying == true through play(), which sets
        // playback intent first — the rate observer mirrors the engine, it does
        // not express intent. Seed both, or this is an unreachable state.
        manager.setWantsPlaybackForTest(true)
        manager.isPlaying = true

        // A legitimate output switch (headphones -> AirPlay) fires newDeviceAvailable, never oldDeviceUnavailable.
        let didPause = manager.testableHandleRouteChange(reason: .newDeviceAvailable)

        XCTAssertFalse(didPause, "Route switches (new device available) must not pause")
        XCTAssertTrue(manager.isPlaying, "Playback must be untouched — and the handler must never resume")
    }

    /// An unplug pauses the engine without passing through `PlayerManager`, so the engine tells its owner, which pushes
    /// the final position. Only when the unplug actually paused: a route that disappears under a paused player, or a
    /// legitimate output switch, books nothing.
    func test_routeLoss_raisesRouteLost_onlyWhenItPaused_table() {
        let rows: [(name: String, playing: Bool, reason: AVAudioSession.RouteChangeReason,
                    expected: [AudioManager.EngineTransportEvent])] = [
            ("playing; the output disappeared", true, .oldDeviceUnavailable, [.routeLost]),
            ("not playing; the output disappeared", false, .oldDeviceUnavailable, []),
            ("playing; a new output appeared", true, .newDeviceAvailable, []),
        ]
        for row in rows {
            let manager = AudioManager()
            manager.currentItem = makeItem(id: "ep-1")
            if row.playing {
                manager.setWantsPlaybackForTest(true)
                manager.isPlaying = true
            }
            var events: [AudioManager.EngineTransportEvent] = []
            manager.onEngineTransportEvent = { events.append($0) }

            manager.testableHandleRouteChange(reason: row.reason)

            XCTAssertEqual(events, row.expected, row.name)
        }
    }

    // MARK: - A segment driver that means to be playing

    /// A headphone unplug pauses on the engine's intent OR the segment driver's (the run player, during a topic's jump, when the
    /// engine is paused on purpose). With no driver, or one that says no, an ordinary episode behaves exactly as before; other
    /// reasons never pause, whatever the driver says.
    func test_routeChange_consultsTheSegmentDriver_andAnOrdinaryEpisodeIsUnchanged() {
        let rows: [(wants: Bool, driver: Bool?, reason: AVAudioSession.RouteChangeReason, pauses: Bool)] = [
            (false, nil, .oldDeviceUnavailable, false), (true, nil, .oldDeviceUnavailable, true),
            (false, false, .oldDeviceUnavailable, false), (true, false, .oldDeviceUnavailable, true),
            (false, true, .oldDeviceUnavailable, true), (true, true, .oldDeviceUnavailable, true),
            (false, true, .newDeviceAvailable, false), (true, true, .categoryChange, false),
        ]
        for row in rows {
            let why = "wantsPlayback \(row.wants), driver \(String(describing: row.driver)), reason \(row.reason.rawValue)"
            let manager = AudioManager()
            manager.currentItem = makeItem(id: "ep-1")
            manager.setWantsPlaybackForTest(row.wants)
            manager.segmentDriverIntendsPlayback = row.driver.map { answer in { answer } }

            let didPause = manager.testableHandleRouteChange(reason: row.reason)

            XCTAssertEqual(didPause, row.pauses, why)
            XCTAssertEqual(manager.playbackObservedThisLaunch, row.pauses, "pause() ran exactly when it paused: \(why)")
            if row.pauses { XCTAssertFalse(manager.wantsPlaybackForTest, "and nothing intends playback after it: \(why)") }
        }
    }
}
