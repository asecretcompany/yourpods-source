import XCTest
@testable import YourPods

// MARK: - Remote Command Action Tests

@MainActor
final class RemoteCommandActionTests: XCTestCase {

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.removeObject(forKey: "nextTrackAction")
        UserDefaults.standard.removeObject(forKey: "previousTrackAction")
        UserDefaults.standard.removeObject(forKey: "savedQueue")
        UserDefaults.standard.removeObject(forKey: "savedCurrentItem")
        UserDefaults.standard.removeObject(forKey: "savedCurrentPosition")
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "nextTrackAction")
        UserDefaults.standard.removeObject(forKey: "previousTrackAction")
        UserDefaults.standard.removeObject(forKey: "savedQueue")
        UserDefaults.standard.removeObject(forKey: "savedCurrentItem")
        UserDefaults.standard.removeObject(forKey: "savedCurrentPosition")
        try await super.tearDown()
    }

    // MARK: - Enum Raw Values

    func test_remoteCommandAction_rawValues() {
        XCTAssertEqual(RemoteCommandAction.skipBack.rawValue, "skipBack")
        XCTAssertEqual(RemoteCommandAction.skipForward.rawValue, "skipForward")
        XCTAssertEqual(RemoteCommandAction.previousEpisode.rawValue, "previousEpisode")
        XCTAssertEqual(RemoteCommandAction.nextEpisode.rawValue, "nextEpisode")
    }

    func test_remoteCommandAction_roundTrip() {
        for action in RemoteCommandAction.allCases {
            let decoded = RemoteCommandAction(rawValue: action.rawValue)
            XCTAssertEqual(decoded, action, "Round-trip failed for \(action)")
        }
    }

    func test_remoteCommandAction_displayNames() {
        XCTAssertEqual(RemoteCommandAction.skipBack.displayName, "Skip Back")
        XCTAssertEqual(RemoteCommandAction.skipForward.displayName, "Skip Forward")
        XCTAssertEqual(RemoteCommandAction.previousEpisode.displayName, "Restart Episode")
        XCTAssertEqual(RemoteCommandAction.nextEpisode.displayName, "Next Episode")
    }

    // MARK: - SettingsManager Defaults

    /// A Mac keyboard's ⏭ key sends next-track, and a Mac listener pressing it expects their skip forward, not the next
    /// episode. AirPods' double-tap sends the same command on an iPhone, where it stays Next Episode.
    func test_nextTrackDefault_isSkipForwardOnTheMac_andNextEpisodeElsewhere() {
        XCTAssertEqual(RemoteCommandAction.defaultNextTrack(onMac: true), .skipForward)
        XCTAssertEqual(RemoteCommandAction.defaultNextTrack(onMac: false), .nextEpisode)
    }

    func test_nextTrackAction_defaultsToNextEpisode() {
        let settings = SettingsManager()
        XCTAssertEqual(settings.nextTrackAction, .nextEpisode,
                       "Next track should default to nextEpisode")
    }

    func test_previousTrackAction_defaultsToSkipBack() {
        let settings = SettingsManager()
        XCTAssertEqual(settings.previousTrackAction, .skipBack,
                       "Previous track should default to skipBack (Apple Podcasts convention)")
    }

    // MARK: - SettingsManager Persistence

    func test_nextTrackAction_persists() {
        let settings1 = SettingsManager()
        settings1.nextTrackAction = .skipForward

        let settings2 = SettingsManager()
        XCTAssertEqual(settings2.nextTrackAction, .skipForward,
                       "nextTrackAction must persist across SettingsManager instances")
    }

    func test_previousTrackAction_persists() {
        let settings1 = SettingsManager()
        settings1.previousTrackAction = .previousEpisode

        let settings2 = SettingsManager()
        XCTAssertEqual(settings2.previousTrackAction, .previousEpisode,
                       "previousTrackAction must persist across SettingsManager instances")
    }

    // MARK: - Remote seeks go through the listening bookkeeping (gap2-3-audio)

    /// gap2-3-audio. The lock-screen skip and scrub handlers, `executeRemoteAction`'s skip arms and
    /// `skipToPrevious` called `AudioManager.seek` directly, bypassing `PlayerManager`'s listening-
    /// segment bookkeeping, so every jump counted as listened content (`contentSec`). Each now asks
    /// `onRemoteSeek` first (the owner installs it and calls back into `seek`/`seekRelative`).
    func test_everyRemoteSeekEntryPoint_asksTheOwnerFirst() async {
        UserDefaults.standard.set(10, forKey: "skipBackwardSeconds")
        UserDefaults.standard.set(45, forKey: "skipForwardSeconds")
        defer {
            UserDefaults.standard.removeObject(forKey: "skipBackwardSeconds")
            UserDefaults.standard.removeObject(forKey: "skipForwardSeconds")
        }
        let rows: [(String, (AudioManager) -> Void, [AudioManager.RemoteSeek])] = [
            ("lock-screen skip forward 30", { $0.handleRemoteSkipForward(30) }, [.relative(30)]),
            ("lock-screen skip back 15", { $0.handleRemoteSkipBackward(15) }, [.relative(-15)]),
            ("lock-screen scrubber", { $0.handleRemoteChangePlaybackPosition(123) }, [.to(123)]),
            ("executeRemoteAction(.skipBack)", { $0.executeRemoteAction(.skipBack) }, [.relative(-10)]),
            ("executeRemoteAction(.skipForward)", { $0.executeRemoteAction(.skipForward) }, [.relative(45)]),
            ("executeRemoteAction(.previousEpisode)", { $0.executeRemoteAction(.previousEpisode) }, [.to(0)]),
            ("skipToPrevious", { $0.skipToPrevious() }, [.to(0)]),
        ]
        for (label, call, expected) in rows {
            let audio = AudioManager()
            audio.currentItem = QueueItem(id: "ep", title: "Ep", podcastTitle: "Pod", audioUrl: "https://example.com/ep.mp3",
                                          artworkUrl: nil, durationSeconds: 3600, positionSeconds: 600,
                                          podcastUrl: "https://example.com/feed", pubDate: nil)
            audio.currentPosition = 600
            audio.currentDuration = 3600
            var requests: [AudioManager.RemoteSeek] = []
            // The owner calls back into the engine, as PlayerManager does: the engine's seek must not
            // come back through the hook, or one skip would be reported twice (or forever).
            audio.onRemoteSeek = { [unowned audio] request in
                requests.append(request)
                switch request {
                case .to(let seconds): audio.seek(to: seconds)
                case .relative(let delta): audio.seekRelative(seconds: delta)
                }
            }

            call(audio)

            XCTAssertEqual(requests, expected, label)
            audio.stop()
        }
    }

    /// With no owner installed the seek happens directly, exactly as before (here on a restored,
    /// unloaded item, where the effect is the position the next Play starts from).
    func test_remoteSeeks_fallBackToTheEngine_whenNoOwnerIsInstalled() {
        let audio = AudioManager()
        audio.currentItem = QueueItem(id: "ep", title: "Ep", podcastTitle: "Pod", audioUrl: "https://example.com/ep.mp3",
                                      artworkUrl: nil, durationSeconds: 3600, positionSeconds: 600,
                                      podcastUrl: "https://example.com/feed", pubDate: nil)
        audio.currentPosition = 600
        audio.currentDuration = 3600
        defer { audio.stop() }

        audio.handleRemoteChangePlaybackPosition(1000)
        XCTAssertEqual(audio.currentPosition, 1000, accuracy: 0.001)
        audio.handleRemoteSkipForward(30)
        XCTAssertEqual(audio.currentPosition, 1030, accuracy: 0.001)
        audio.handleRemoteSkipBackward(15)
        XCTAssertEqual(audio.currentPosition, 1015, accuracy: 0.001)
        audio.skipToPrevious()
        XCTAssertEqual(audio.currentPosition, 0, accuracy: 0.001)
    }

    /// "Previous" inside a playlist moment goes to the playlist, never to a seek of the underlying
    /// episode, so the hook is not asked.
    func test_skipToPrevious_inAPlaylistMoment_requestsNoSeek() {
        let audio = AudioManager()
        defer { audio.stop() }
        var moment = QueueItem(id: "playback-segment:1", title: "Moment", podcastTitle: "Pod", audioUrl: "https://example.com/ep.mp3",
                               artworkUrl: nil, durationSeconds: 3600, positionSeconds: 0,
                               podcastUrl: "https://example.com/feed", pubDate: nil, startSec: 10, endSec: 40)
        moment.positionSeconds = 10
        audio.currentItem = moment
        var requests: [AudioManager.RemoteSeek] = []
        var events: [SegmentPlaybackEvent] = []
        audio.onRemoteSeek = { requests.append($0) }
        audio.onSegmentEvent = { events.append($0) }

        audio.skipToPrevious()

        XCTAssertEqual(requests, [])
        XCTAssertEqual(events, [.requestPrevious])
    }

    // MARK: - Remote play and pause go through the listening bookkeeping (extra-5)

    /// extra-5. The same bypass for the transport: the lock-screen / AirPods play, pause and toggle
    /// handlers called the engine directly, so `PlayerManager.pause()` never ran for them. That left the
    /// listening segment open across the pause (its wall-clock `durationSec`, which the server sums into
    /// listen time, then included the time spent paused) and recorded no pause (position push, stats
    /// flush, now-playing). Each handler now asks `onRemoteTransport` first; the toggle is decided on the
    /// engine's `isPlaying` and delivered as a play or a pause.
    func test_remotePlayPauseAndToggle_askTheOwnerFirst_andDoNotTouchTheEngineThemselves() {
        let audio = AudioManager()
        defer { audio.stop() }
        var requests: [AudioManager.RemoteTransport] = []
        audio.onRemoteTransport = { requests.append($0) }

        audio.handleRemotePlay()
        audio.handleRemotePause()
        audio.isPlaying = true
        audio.handleRemoteTogglePlayPause()
        audio.isPlaying = false
        audio.handleRemoteTogglePlayPause()

        XCTAssertEqual(requests, [.play, .pause, .pause, .play])
        XCTAssertFalse(audio.wantsPlaybackForTest, "the hook is the owner's: the handler must not also start the engine")
    }

    /// The owner calls back into `play()` / `pause()`; neither re-enters the hook.
    func test_theOwnersCallbackIntoTheEngine_doesNotReenterTheTransportHook() async throws {
        let audio = AudioManager()
        try await audio.awaitQueueRestoration()
        defer { audio.stop() }
        let media = try PlayableAudioFixture()
        defer { media.cleanUp() }
        audio.testableInsertPlayerItem(media.url)   // play() with nothing to play is a no-op
        var requests: [AudioManager.RemoteTransport] = []
        audio.onRemoteTransport = { [unowned audio] request in
            requests.append(request)
            switch request {
            case .play: audio.play()
            case .pause: audio.pause()
            }
        }

        audio.handleRemotePlay()
        XCTAssertTrue(audio.wantsPlaybackForTest)
        audio.handleRemotePause()
        XCTAssertFalse(audio.wantsPlaybackForTest)

        XCTAssertEqual(requests, [.play, .pause])
    }

    /// With no owner installed the engine acts directly, as before.
    func test_remotePlayAndPause_fallBackToTheEngine_whenNoOwnerIsInstalled() async throws {
        let audio = AudioManager()
        try await audio.awaitQueueRestoration()
        defer { audio.stop() }
        let media = try PlayableAudioFixture()
        defer { media.cleanUp() }
        audio.testableInsertPlayerItem(media.url)   // play() with nothing to play is a no-op
        audio.handleRemotePlay()
        XCTAssertTrue(audio.wantsPlaybackForTest)
        audio.handleRemotePause()
        XCTAssertFalse(audio.wantsPlaybackForTest)
    }

    /// The handlers must keep routing through the helpers: a handler that calls `seek`/`seekRelative`
    /// itself is the bypass this exists to close, and the `MPRemoteCommand` blocks cannot be invoked
    /// from a test.
    func test_remoteCommandHandlers_routeThroughTheSeekHelpers_neverTheEngineDirectly() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Audio/AudioManager.swift"), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "private func setupRemoteCommands() {"))
        let end = try XCTUnwrap(source.range(of: "func updateRemoteCommandIntervals(", range: start.upperBound..<source.endIndex))
        let body = String(source[start.upperBound..<end.lowerBound])
        XCTAssertFalse(body.contains("seekRelative("), "a remote handler seeks the engine directly")
        XCTAssertFalse(body.contains("self?.seek("), "a remote handler seeks the engine directly")
        for direct in ["self?.play()", "self?.pause()", "self?.togglePlayPause()"] {
            XCTAssertFalse(body.contains(direct), "a remote handler drives the engine directly with \(direct)")
        }
        for helper in ["handleRemoteSkipForward(", "handleRemoteSkipBackward(", "handleRemoteChangePlaybackPosition(",
                       "handleRemotePlay(", "handleRemotePause(", "handleRemoteTogglePlayPause("] {
            XCTAssertTrue(body.contains(helper), "the lock-screen handler no longer calls \(helper)")
        }
    }

    // MARK: - The app's other pause surfaces go through the pause bookkeeping

    /// The sleep timer, the Live Activity toggle, the Home Screen widget and the Watch pause from closures wired in
    /// `YourPodsApp` and `WatchService`, which no test can invoke. Each must pause through `PlayerManager` (its `pause()`, or
    /// `pauseIfMeantToPlay` where nothing may be playing), which closes the listening segment and pushes the final position.
    /// Straight to the engine, the position reached the server only at the next tick or flush, lost if the app suspended.
    func test_appWiring_neverPausesTheEngineDirectly() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let files = [
            (path: "YourPods/YourPods/YourPodsApp.swift", anchor: "sleepTimer.onTimerExpired"),
            (path: "YourPods/YourPods/Services/WatchService.swift", anchor: "case \"pause\":"),
        ]
        let direct = ["audio?.pause()", "audio.pause()", "audio?.togglePlayPause()", "audio.togglePlayPause()",
                      "audioManager?.pause()", "audioManager.pause()", "audioManager?.togglePlayPause()"]
        var violations: [String] = []
        for file in files {
            let source = try String(contentsOf: root.appendingPathComponent(file.path), encoding: .utf8)
            XCTAssertTrue(source.contains(file.anchor), "\(file.path) no longer contains \(file.anchor): the scan reads the wrong file")
            for (index, line) in source.components(separatedBy: "\n").enumerated() {
                guard !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") else { continue }
                for call in direct where line.contains(call) {
                    violations.append("\((file.path as NSString).lastPathComponent):\(index + 1): \(call)")
                }
            }
        }
        XCTAssertEqual(violations, [], "a pause surface drives the engine directly and skips the pause bookkeeping")
    }

    // MARK: - AudioManager Action Properties

    func test_audioManager_defaultActions() {
        let manager = AudioManager()
        XCTAssertEqual(manager.nextTrackAction, .nextEpisode,
                       "AudioManager nextTrackAction should default to nextEpisode")
        XCTAssertEqual(manager.previousTrackAction, .skipBack,
                       "AudioManager previousTrackAction should default to skipBack")
    }

    func test_audioManager_actionsCanBeUpdated() {
        let manager = AudioManager()
        manager.nextTrackAction = .skipForward
        manager.previousTrackAction = .previousEpisode

        XCTAssertEqual(manager.nextTrackAction, .skipForward)
        XCTAssertEqual(manager.previousTrackAction, .previousEpisode)
    }
}
