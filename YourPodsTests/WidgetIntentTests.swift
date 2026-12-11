import XCTest
@testable import YourPods

/// TDD tests for the Home Screen widget playback controls.
///
/// The interactive controls are `AudioPlaybackIntent`s; the system runs their
/// `perform()` in the *app's* process, where they must drive the live audio
/// engine **directly and awaitably** via `WidgetPlaybackBridge` — NOT via a
/// fire-and-forget `NotificationCenter` post. A notification returns before any
/// audio starts, so when the app was suspended iOS foregrounds it to begin
/// playback, which users saw as "tapping the widget opens the app." These tests
/// pin the intents to the bridge so that regression can't return.
final class WidgetIntentTests: XCTestCase {

    /// Records the commands the bridge handler receives during a test.
    @MainActor
    private final class CommandRecorder {
        var commands: [WidgetPlaybackCommand] = []
        var asyncWorkFinished = false
    }

    override func tearDown() async throws {
        await MainActor.run { WidgetPlaybackBridge.shared.handler = nil }
        try await super.tearDown()
    }

    // MARK: - Bridge dispatch

    @MainActor
    func test_bridge_dispatchesCommandToHandler() async {
        let rec = CommandRecorder()
        WidgetPlaybackBridge.shared.handler = { rec.commands.append($0) }

        await WidgetPlaybackBridge.shared.perform(.skipForward)

        XCTAssertEqual(rec.commands, [.skipForward])
    }

    // MARK: - Test 1: Toggle intent drives the bridge (not a notification)

    @MainActor
    func test_togglePlayIntent_drivesBridgeWithTogglePlay() async throws {
        ComplicationDataStore.shared.write(.empty)
        let rec = CommandRecorder()
        WidgetPlaybackBridge.shared.handler = { rec.commands.append($0) }

        _ = try await WidgetTogglePlayIntent().perform()

        XCTAssertEqual(rec.commands, [.togglePlay],
                       "Toggle must drive audio in-process via the bridge, not a fire-and-forget notification")
    }

    @MainActor
    func test_togglePlayIntent_stampsTheWriteTime_soAResumedClockStartsAtThePress() async throws {
        WidgetPlaybackBridge.shared.handler = { _ in }            // isolate from the app host's player
        var data = ComplicationData.empty
        data.nowPlayingTitle = "Stamp"
        data.positionSeconds = 100
        data.durationSeconds = 3600
        data.isPlaying = false
        data.lastUpdated = Date(timeIntervalSinceNow: -3600)      // paused an hour ago
        ComplicationDataStore.shared.write(data)
        let pressed = Date()

        _ = try await WidgetTogglePlayIntent().perform()

        XCTAssertGreaterThanOrEqual(ComplicationDataStore.shared.read().lastUpdated, pressed,
                                    "a resumed widget clock must start at the press, not an hour back at the pause")
    }

    /// A skip moves the stored position but not its write time: the stored position is as of that write, so the
    /// clock must keep running from it. Stamping the skip's own time would drop the seconds played since the write.
    @MainActor
    func test_skipIntents_keepTheStoredWriteTime_soThePlayingClockProjectsTheElapsedTime() async throws {
        WidgetPlaybackBridge.shared.handler = { _ in }            // isolate from the app host's player
        let store = ComplicationDataStore.shared
        let skips = store.readSkipIntervals()
        let rows: [(name: String, forward: Bool, playing: Bool, expectedPosition: Int)] = [
            ("forward while playing", true, true, 100 + skips.forward),
            ("backward while playing", false, true, 100 - skips.backward),
            ("forward while paused", true, false, 100 + skips.forward),
            ("backward while paused", false, false, 100 - skips.backward),
        ]
        for row in rows {
            var data = ComplicationData.empty
            data.nowPlayingTitle = "Skip \(row.name)"
            data.positionSeconds = 100
            data.durationSeconds = 3600
            data.isPlaying = row.playing
            let written = Date(timeIntervalSinceNow: -25)          // the app's last write, 25 s ago
            data.lastUpdated = written
            store.write(data)

            if row.forward { _ = try await WidgetSkipForwardIntent().perform() }
            else { _ = try await WidgetSkipBackwardIntent().perform() }

            let after = store.read()
            XCTAssertEqual(after.positionSeconds, row.expectedPosition, row.name)
            let now = Date()
            let interval = PlaybackTimelinePlan.progressInterval(for: after, at: now)
            if row.playing {
                // 0:00 was (stored + skip) before the write, so the bar shows stored + skip + 25 s now.
                let shown = try XCTUnwrap(interval, row.name).lowerBound.distance(to: now)
                XCTAssertEqual(shown, Double(row.expectedPosition) + now.timeIntervalSince(written), accuracy: 1,
                               "\(row.name): the clock must count the seconds played since the app's write")
            } else {
                XCTAssertNil(interval, "\(row.name): a paused state never drifts")
            }
        }
    }

    // MARK: - Test 1b: Toggle intent AWAITS the bridge before completing

    @MainActor
    func test_togglePlayIntent_awaitsBridgeBeforeReturning() async throws {
        let rec = CommandRecorder()
        WidgetPlaybackBridge.shared.handler = { _ in
            await Task.yield()          // stand-in for async audio start (resumePlayback)
            rec.asyncWorkFinished = true
        }

        _ = try await WidgetTogglePlayIntent().perform()

        XCTAssertTrue(rec.asyncWorkFinished,
                      "perform() must await the audio action so playback is established before the intent returns — otherwise iOS foregrounds the app")
    }

    // MARK: - Test 2: Skip forward drives the bridge

    @MainActor
    func test_skipForwardIntent_drivesBridgeWithSkipForward() async throws {
        let rec = CommandRecorder()
        WidgetPlaybackBridge.shared.handler = { rec.commands.append($0) }

        _ = try await WidgetSkipForwardIntent().perform()

        XCTAssertEqual(rec.commands, [.skipForward])
    }

    // MARK: - Test 3: Skip backward drives the bridge

    @MainActor
    func test_skipBackwardIntent_drivesBridgeWithSkipBackward() async throws {
        let rec = CommandRecorder()
        WidgetPlaybackBridge.shared.handler = { rec.commands.append($0) }

        _ = try await WidgetSkipBackwardIntent().perform()

        XCTAssertEqual(rec.commands, [.skipBackward])
    }
    
    // MARK: - Test 4: Widget artwork path round-trips through ComplicationDataStore
    
    func test_artworkPath_roundTrips() {
        let testDefaults = UserDefaults(suiteName: "WidgetIntentTests_artwork")!
        testDefaults.removePersistentDomain(forName: "WidgetIntentTests_artwork")
        let store = ComplicationDataStore(defaults: testDefaults)
        
        let data = ComplicationData(
            nowPlayingTitle: "Test Episode",
            nowPlayingPodcast: "Test Podcast",
            isPlaying: true,
            upNextTitle: nil,
            upNextPodcast: nil,
            queueCount: 0,
            lastUpdated: Date(),
            artworkPath: "/shared/container/widget_art.jpg",
            positionSeconds: 100,
            durationSeconds: 3600,
            upNextItems: []
        )
        
        store.write(data)
        let read = store.read()
        
        XCTAssertEqual(read.artworkPath, "/shared/container/widget_art.jpg",
                       "Artwork path must survive write→read round-trip")
    }
    
    // MARK: - Test 5: pushWidgetUpdate should pass artwork path (not nil)
    //
    // This test verifies the bug fix: pushWidgetUpdate() was always passing
    // artworkPath: nil. After the fix, it should write artwork path from the
    // shared container when available.
    
    func test_widgetData_artworkPathNotNilWhenAvailable() {
        // Write widget data with an artwork path
        LiveActivityService.shared.updateWidgetData(
            episodeTitle: "Art Test",
            podcastName: "Art Podcast",
            artworkPath: "/shared/container/widget_art.jpg",
            isPlaying: true,
            positionSeconds: 0,
            durationSeconds: 100,
            upNextItems: []
        )
        
        let data = ComplicationDataStore.shared.read()
        XCTAssertEqual(data.artworkPath, "/shared/container/widget_art.jpg",
                       "Artwork path must be stored in widget data when provided")
    }
    
    // MARK: - Test 6: Up Next items preserve artwork paths
    
    func test_widgetData_upNextArtworkPaths() {
        LiveActivityService.shared.updateWidgetData(
            episodeTitle: "Current",
            podcastName: "Podcast",
            artworkPath: nil,
            isPlaying: true,
            positionSeconds: 0,
            durationSeconds: 100,
            upNextItems: [
                (title: "Next1", podcastTitle: "Pod1", artworkPath: "/shared/art1.jpg", artworkUrl: nil, episodeId: nil),
                (title: "Next2", podcastTitle: "Pod2", artworkPath: nil, artworkUrl: nil, episodeId: nil),
            ]
        )
        
        let data = ComplicationDataStore.shared.read()
        XCTAssertEqual(data.upNextItems.count, 2)
        XCTAssertEqual(data.upNextItems[0].artworkPath, "/shared/art1.jpg")
        XCTAssertNil(data.upNextItems[1].artworkPath)
    }
    
    // MARK: - Test 7: Toggle intent optimistically updates data store
    
    func test_togglePlayIntent_flipsIsPlayingInStore() async throws {
        // Start as playing
        var data = ComplicationData.empty
        data.isPlaying = true
        data.nowPlayingTitle = "Test"
        ComplicationDataStore.shared.write(data)
        
        let intent = WidgetTogglePlayIntent()
        _ = try await intent.perform()
        
        // After perform, the store should reflect the toggled state
        let updated = ComplicationDataStore.shared.read()
        XCTAssertFalse(updated.isPlaying,
                       "Toggle intent must flip isPlaying in data store for instant widget feedback")
    }
    
    // MARK: - Test 8: Skip forward optimistically advances position
    
    func test_skipForwardIntent_advancesPositionInStore() async throws {
        var data = ComplicationData.empty
        data.isPlaying = true
        data.positionSeconds = 100
        data.durationSeconds = 3600
        ComplicationDataStore.shared.write(data)
        
        let intent = WidgetSkipForwardIntent()
        _ = try await intent.perform()
        
        let updated = ComplicationDataStore.shared.read()
        XCTAssertEqual(updated.positionSeconds, 130,
                       "Skip forward must advance position by 30s in data store")
    }
    
    // MARK: - Test 9: Skip backward optimistically rewinds position
    
    func test_skipBackwardIntent_rewindsPositionInStore() async throws {
        var data = ComplicationData.empty
        data.isPlaying = true
        data.positionSeconds = 100
        data.durationSeconds = 3600
        ComplicationDataStore.shared.write(data)
        
        let intent = WidgetSkipBackwardIntent()
        _ = try await intent.perform()
        
        let updated = ComplicationDataStore.shared.read()
        XCTAssertEqual(updated.positionSeconds, 85,
                       "Skip backward must rewind position by 15s in data store")
    }

    // MARK: - Test 10: Intents do not open app when run
    
    func test_widgetIntents_doNotOpenAppWhenRun() {
        XCTAssertFalse(WidgetTogglePlayIntent.openAppWhenRun, "WidgetTogglePlayIntent should not open the app")
        XCTAssertFalse(WidgetSkipForwardIntent.openAppWhenRun, "WidgetSkipForwardIntent should not open the app")
        XCTAssertFalse(WidgetSkipBackwardIntent.openAppWhenRun, "WidgetSkipBackwardIntent should not open the app")
    }

    // MARK: - Configured skip intervals

    /// The app skips by the listener's configured intervals, so the widget's optimistic position must
    /// move by the same amount, or it jumps 30 s while the audio jumps 45 and only corrects itself on
    /// the next data push.
    func test_skipIntents_moveTheStoredPositionByTheConfiguredIntervals() async throws {
        let store = ComplicationDataStore.shared
        let saved = store.readSkipIntervals()
        defer { store.writeSkipIntervals(saved) }
        store.writeSkipIntervals(WidgetSkipIntervals(forward: 45, backward: 10))

        var data = ComplicationData.empty
        data.isPlaying = true
        data.positionSeconds = 100
        data.durationSeconds = 3600
        store.write(data)
        _ = try await WidgetSkipForwardIntent().perform()
        XCTAssertEqual(store.read().positionSeconds, 145)

        _ = try await WidgetSkipBackwardIntent().perform()
        XCTAssertEqual(store.read().positionSeconds, 135)
    }

    func test_widgetSkipIntervals_pickTheGlyphForTheirNumber_andNeverFakeOne() {
        let cases: [(forward: Int, backward: Int, forwardSymbol: String, backwardSymbol: String)] = [
            (30, 15, "goforward.30", "gobackward.15"),
            (45, 10, "goforward.45", "gobackward.10"),
            (5, 90, "goforward.5", "gobackward.90"),
            (20, 25, "goforward", "gobackward"),      // no such numbered symbol: the plain arrow
        ]
        for row in cases {
            let intervals = WidgetSkipIntervals(forward: row.forward, backward: row.backward)
            XCTAssertEqual(intervals.symbolName(.forward), row.forwardSymbol)
            XCTAssertEqual(intervals.symbolName(.backward), row.backwardSymbol)
        }
    }

    func test_skipIntervalStore_roundTrips_defaultsWhenUnsetOrAbsurd_andSkipsRedundantWrites() throws {
        let suite = "WidgetSkipIntervals-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ComplicationDataStore(defaults: defaults)

        XCTAssertEqual(store.readSkipIntervals(), .default, "an app that has never written leaves the defaults")
        XCTAssertTrue(store.writeSkipIntervals(.default), "the first write persists, even when it equals the defaults")
        XCTAssertFalse(store.writeSkipIntervals(.default), "an unchanged pair must not hit the app group again")
        XCTAssertTrue(store.writeSkipIntervals(WidgetSkipIntervals(forward: 60, backward: 5)))
        XCTAssertEqual(store.readSkipIntervals(), WidgetSkipIntervals(forward: 60, backward: 5))

        defaults.set(0, forKey: "widget_skip_forward_seconds")
        defaults.set(-4, forKey: "widget_skip_backward_seconds")
        XCTAssertEqual(store.readSkipIntervals(), .default, "a non-positive stored value falls back instead of skipping 0 s")
    }

    /// The widget views are not unit-testable, so scan them: a literal 15 or 30 in a skip glyph or label
    /// is the bug (the interval is the listener's, not the code's).
    func test_widgetViews_drawNoHardCodedSkipGlyphOrLabel() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let pattern = try NSRegularExpression(pattern: #"gobackward\.\d+|goforward\.\d+|Skip (back|forward) \d+ seconds"#)
        for file in ["YourPodsWidgets/PlaybackWidget.swift", "YourPodsWidgets/YourPodsLiveActivity.swift"] {
            let source = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            let offending = source.components(separatedBy: .newlines)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .filter { pattern.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }
            XCTAssertEqual(offending, [], "\(file) hard-codes a skip interval")
        }
    }
}
