import XCTest
@testable import YourPods

/// Tests for the "End of Episode" sleep timer mode.
/// When active, the current episode finishes normally but playback stops
/// instead of auto-advancing to the next queued episode.
@MainActor
final class SleepTimerEndOfEpisodeTests: XCTestCase {

    // These tests call `appendToQueue`, whose `didSet` persists the current episode into
    // standard UserDefaults — from where `PlayerManager.init` restores it into any later
    // class's "fresh" AudioManager. Clean up after ourselves.
    override func setUp() async throws {
        try await super.setUp()
        clearAudioPersistenceDefaults()
    }

    override func tearDown() async throws {
        clearAudioPersistenceDefaults()
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func makeItem(id: String = "ep1", title: String = "Episode 1") -> QueueItem {
        QueueItem(
            id: id,
            title: title,
            podcastTitle: "Test Podcast",
            audioUrl: "https://example.com/\(id).mp3",
            artworkUrl: nil,
            durationSeconds: 3600,
            podcastUrl: "https://example.com/feed",
            pubDate: nil
        )
    }
    
    /// The real-path recipe: offline (no URL resolution, a recovery parks), position 0 on every
    /// incoming item (no awaited seek), and a listener who asked for playback (so an allowed
    /// advance is not declined as unrequested autoplay).
    private func makeAudioAtEndOfEp1(queue: [String]) async throws -> AudioManager {
        let audio = AudioManager()
        try await audio.awaitQueueRestoration()
        audio.networkMonitor = MockNetworkMonitor(isConnected: false)
        audio.currentItem = makeItem(id: "ep1", title: "Episode 1")
        audio.testableSetPlaybackState(position: 3590, duration: 3600)
        if !queue.isEmpty {
            audio.appendToQueue(queue.map { makeItem(id: $0, title: "Episode \($0)") })
        }
        audio.isPlaying = true
        audio.setWantsPlaybackForTest(true)
        return audio
    }

    private func pollUntil(_ condition: @escaping () -> Bool, timeout: TimeInterval = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }

    // MARK: - SleepTimerManager: End of Episode Flag
    
    func test_startEndOfEpisode_setsFlag() {
        let timer = SleepTimerManager()
        XCTAssertFalse(timer.stopAfterCurrentEpisode)
        
        timer.startEndOfEpisode()
        
        XCTAssertTrue(timer.stopAfterCurrentEpisode,
                      "startEndOfEpisode should set the flag to true")
    }
    
    func test_startEndOfEpisode_cancelsCountdownTimer() {
        let timer = SleepTimerManager()
        timer.start(minutes: 15)
        XCTAssertTrue(timer.isActive)
        
        timer.startEndOfEpisode()
        
        XCTAssertFalse(timer.isActive,
                       "Activating end-of-episode should cancel any running countdown")
        XCTAssertTrue(timer.stopAfterCurrentEpisode)
    }
    
    func test_cancelEndOfEpisode_clearsFlag() {
        let timer = SleepTimerManager()
        timer.startEndOfEpisode()
        XCTAssertTrue(timer.stopAfterCurrentEpisode)
        
        timer.cancelEndOfEpisode()
        
        XCTAssertFalse(timer.stopAfterCurrentEpisode)
    }
    
    func test_startCountdown_clearsEndOfEpisodeFlag() {
        let timer = SleepTimerManager()
        timer.startEndOfEpisode()
        XCTAssertTrue(timer.stopAfterCurrentEpisode)
        
        timer.start(minutes: 15)
        
        XCTAssertFalse(timer.stopAfterCurrentEpisode,
                       "Starting a countdown timer should clear the end-of-episode flag")
    }
    
    func test_stop_clearsEndOfEpisodeFlag() {
        let timer = SleepTimerManager()
        timer.startEndOfEpisode()
        XCTAssertTrue(timer.stopAfterCurrentEpisode)
        
        timer.stop()
        
        XCTAssertFalse(timer.stopAfterCurrentEpisode,
                       "stop() should clear everything including end-of-episode")
    }
    
    // MARK: - AudioManager: shouldAutoAdvanceToNextEpisode Hook
    
    func test_autoAdvance_stopsWhenHookReturnsFalse() async throws {
        let audio = AudioManager()
        try await audio.awaitQueueRestoration()
        audio.networkMonitor = MockNetworkMonitor(isConnected: false)
        audio.currentItem = makeItem(id: "ep1", title: "Episode 1")
        audio.testableSetPlaybackState(position: 3590, duration: 3600)
        audio.appendToQueue([makeItem(id: "ep2", title: "Episode 2")])
        audio.isPlaying = true
        audio.setWantsPlaybackForTest(true)   // seeded true, so the wantsPlayback assertion can fail
        var completed: [String] = []
        audio.onEpisodeCompleted = { completed.append($0.id) }
        audio.shouldAutoAdvanceToNextEpisode = { false }

        let transition = audio.testableDeliverEndOfItem()

        XCTAssertNil(transition, "a vetoed advance starts no transition")
        XCTAssertEqual(completed, ["ep1"], "the episode that ran out still completes")
        XCTAssertNil(audio.currentItem, "the veto stops the player")
        XCTAssertFalse(audio.wantsPlaybackForTest, "stop() drops the intent to play")
        XCTAssertEqual(audio.queue.map(\.id), ["ep2"], "Up Next keeps ep2 for the next manual play")
    }

    func test_autoAdvance_proceedsWhenHookReturnsTrue() async throws {
        let audio = try await makeAudioAtEndOfEp1(queue: ["ep2"])
        var completed: [String] = []
        audio.onEpisodeCompleted = { completed.append($0.id) }
        audio.shouldAutoAdvanceToNextEpisode = { true }   // hook allows the advance

        _ = try XCTUnwrap(audio.testableDeliverEndOfItem(), "an allowed advance starts the transition")

        let advanced = await pollUntil { audio.currentItem?.id == "ep2" }
        XCTAssertTrue(advanced, "Should advance to next episode when hook returns true")
        XCTAssertEqual(completed, ["ep1"])
    }

    func test_autoAdvance_proceedsWhenHookNotSet() async throws {
        let audio = try await makeAudioAtEndOfEp1(queue: ["ep2"])
        var completed: [String] = []
        audio.onEpisodeCompleted = { completed.append($0.id) }
        audio.shouldAutoAdvanceToNextEpisode = nil   // default behavior

        _ = try XCTUnwrap(audio.testableDeliverEndOfItem(), "an allowed advance starts the transition")

        let advanced = await pollUntil { audio.currentItem?.id == "ep2" }
        XCTAssertTrue(advanced, "Should advance normally when hook is nil")
        XCTAssertEqual(completed, ["ep1"])
    }

    // MARK: - Integration: SleepTimerManager + AudioManager

    func test_endOfEpisode_integration_stopsAndResetsFlag() async throws {
        let timer = SleepTimerManager()
        let audio = try await makeAudioAtEndOfEp1(queue: ["ep2"])
        var completed: [String] = []
        audio.onEpisodeCompleted = { completed.append($0.id) }

        // The same closure YourPodsApp installs, pinned by test_driftOffVeto_isWiredInYourPodsApp
        timer.startEndOfEpisode()
        audio.shouldAutoAdvanceToNextEpisode = { [weak timer] in
            guard let timer else { return true }
            if timer.stopAfterCurrentEpisode {
                timer.cancelEndOfEpisode()
                return false
            }
            return true
        }

        let transition = audio.testableDeliverEndOfItem()

        XCTAssertNil(transition, "Should stop, not advance")
        XCTAssertEqual(completed, ["ep1"])
        XCTAssertNil(audio.currentItem, "the veto stops the player")
        XCTAssertFalse(audio.wantsPlaybackForTest, "stop() drops the intent to play")
        XCTAssertFalse(timer.stopAfterCurrentEpisode, "Flag should be reset after being consumed")
        // Next manual play should auto-advance normally
        XCTAssertEqual(audio.queue.map(\.id), ["ep2"], "Queue preserved")
    }

    func test_endOfEpisode_doesNotAffectNormalPlaybackWhenNotSet() async throws {
        let timer = SleepTimerManager()
        let audio = try await makeAudioAtEndOfEp1(queue: ["ep2"])
        var completed: [String] = []
        audio.onEpisodeCompleted = { completed.append($0.id) }

        // Wire integration (the same closure YourPodsApp installs) but DON'T activate end-of-episode
        audio.shouldAutoAdvanceToNextEpisode = { [weak timer] in
            guard let timer else { return true }
            if timer.stopAfterCurrentEpisode {
                timer.cancelEndOfEpisode()
                return false
            }
            return true
        }

        _ = try XCTUnwrap(audio.testableDeliverEndOfItem(), "an allowed advance starts the transition")

        let advanced = await pollUntil { audio.currentItem?.id == "ep2" }
        XCTAssertTrue(advanced, "Should advance normally when end-of-episode is not active")
        XCTAssertEqual(completed, ["ep1"])
    }

    /// The behavioural tests above install their own copy of the DriftOff closure; this pins that
    /// `YourPodsApp` still installs the real one, with the same body.
    func test_driftOffVeto_isWiredInYourPodsApp() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/YourPodsApp.swift")
        let app = try String(contentsOf: url, encoding: .utf8)
        let start = try XCTUnwrap(app.range(of: "audio.shouldAutoAdvanceToNextEpisode = {"),
                                  "YourPodsApp no longer wires the DriftOff veto into AudioManager")
        let end = try XCTUnwrap(app.range(of: "\n        }\n", range: start.upperBound..<app.endIndex),
                                "could not find the end of the DriftOff closure")
        let closure = String(app[start.lowerBound..<end.upperBound])
        for needle in ["sleepTimer.stopAfterCurrentEpisode", "sleepTimer.cancelEndOfEpisode()", "return false"] {
            XCTAssertTrue(closure.contains(needle), "the DriftOff veto lost `\(needle)`:\n\(closure)")
        }
    }

    // MARK: - Auto-advance with the automatic sleep timer

    private enum AutoSleepWorld: CaseIterable {
        /// The default: the feature is off, even at 01:00.
        case featureOff
        /// On, End of episode, first played at noon: nothing arms.
        case onOutsideTheWindow
        /// On, armed automatically at 01:00, paused, played again at 08:00.
        case armedLastNightResumedThisMorning
        /// On, armed automatically at 01:00 on the queue's last episode, which ended (`handlePlaybackCompleted` stops before it
        /// asks the gate, so the flag outlives it); at 08:00 the listener plays an episode with Up Next behind it.
        case armedLastNightQueueRanOut
    }

    /// Auto-advance is this app's first priority: outside the window an episode end advances, whatever the automatic timer did
    /// last night. The coordinator and the gate are the real ones (the gate as `test_driftOffVeto_isWiredInYourPodsApp` pins).
    func test_episodeEndAdvances_withTheAutoTimerOff_andOutsideItsWindow() async throws {
        for world in AutoSleepWorld.allCases {
            clearAudioPersistenceDefaults()
            try await checkAdvance(world)
        }
    }

    private func checkAdvance(_ world: AutoSleepWorld) async throws {
        let suite = "SleepTimerEndOfEpisodeAutoTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        if world != .featureOff {
            settings.sleepTimerAutoEnabled = true
            settings.sleepTimerAutoMode = .endOfEpisode
        }
        let clock = TestClock()
        let isoDate = { (value: String) in try XCTUnwrap(ISO8601DateFormatter().date(from: value)) }
        clock.now = try isoDate(world == .onOutsideTheWindow ? "2026-11-26T12:00:00Z" : "2026-11-26T01:00:00Z")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let timer = SleepTimerManager(now: { clock.now })
        defer { timer.stop() }
        let lastNightsQueue = world == .armedLastNightQueueRanOut ? [] : ["ep2"]
        let audio = try await makeAudioAtEndOfEp1(queue: lastNightsQueue)
        audio.shouldAutoAdvanceToNextEpisode = { [weak timer] in
            guard let timer else { return true }
            if timer.stopAfterCurrentEpisode {
                timer.cancelEndOfEpisode()
                return false
            }
            return true
        }
        let coordinator = AutoSleepCoordinator(settings: settings, sleepTimer: timer, defaults: defaults,
                                               isPlaying: { audio.isPlaying }, now: { clock.now }, calendar: { calendar })
        coordinator.startObserving()
        let armsAtNight = world == .armedLastNightResumedThisMorning || world == .armedLastNightQueueRanOut
        XCTAssertEqual(timer.stopAfterCurrentEpisode, armsAtNight, "\(world)")

        switch world {
        case .featureOff, .onOutsideTheWindow:
            break
        case .armedLastNightResumedThisMorning:
            audio.isPlaying = false
            coordinator.applicationDidBecomeActive()
            clock.now = try isoDate("2026-11-26T08:00:00Z")
            audio.isPlaying = true
        case .armedLastNightQueueRanOut:
            XCTAssertNil(audio.testableDeliverEndOfItem(), "the queue ran out")
            XCTAssertTrue(timer.stopAfterCurrentEpisode, "\(world): the gate was never asked")
            coordinator.applicationDidBecomeActive()
            clock.now = try isoDate("2026-11-26T08:00:00Z")
            audio.currentItem = makeItem(id: "ep1", title: "Episode 1")
            audio.testableSetPlaybackState(position: 3590, duration: 3600)
            audio.appendToQueue([makeItem(id: "ep2", title: "Episode 2")])
            audio.setWantsPlaybackForTest(true)
            audio.isPlaying = true
        }
        if armsAtNight {
            let withdrawn = await pollUntil({ !timer.stopAfterCurrentEpisode }, timeout: 2)
            XCTAssertTrue(withdrawn, "\(world): played again outside the window, the automatic End of episode is withdrawn")
        }
        var completed: [String] = []
        audio.onEpisodeCompleted = { completed.append($0.id) }

        _ = try XCTUnwrap(audio.testableDeliverEndOfItem(), "\(world): an episode end outside the window advances")

        let advanced = await pollUntil { audio.currentItem?.id == "ep2" }
        XCTAssertTrue(advanced, "\(world)")
        XCTAssertEqual(completed, ["ep1"], "\(world)")
    }

    // MARK: - EDGE: Empty Queue with End of Episode
    
    func test_EDGE_endOfEpisode_withEmptyQueue_stopsNormally() async throws {
        // Queue is empty — auto-advance would stop anyway
        let audio = try await makeAudioAtEndOfEp1(queue: [])
        var completed: [String] = []
        audio.onEpisodeCompleted = { completed.append($0.id) }
        audio.shouldAutoAdvanceToNextEpisode = { false }

        let transition = audio.testableDeliverEndOfItem()

        XCTAssertNil(transition, "No next item regardless")
        XCTAssertNil(audio.currentItem)
        XCTAssertEqual(completed, ["ep1"])
    }

    // MARK: - Skip Outro

    func test_skipOutro_stopsInsteadOfAdvancing_whenTheHookVetoes() async throws {
        let audio = AudioManager()
        try await audio.awaitQueueRestoration()
        audio.currentItem = makeItem(id: "ep1", title: "Episode 1")
        audio.testableSetPlaybackState(position: 3570, duration: 3600)
        audio.skipOutroSeconds = 60
        audio.appendToQueue([makeItem(id: "ep2", title: "Episode 2")])
        audio.isPlaying = true
        var vetoes = 0
        audio.shouldAutoAdvanceToNextEpisode = { vetoes += 1; return false }
        var completed: [String] = []
        audio.onEpisodeCompleted = { completed.append($0.id) }

        audio.testablePlayerTick(3570)   // engine running: audio reached the outro mark

        XCTAssertEqual(completed, ["ep1"], "the outro still finishes the episode")
        XCTAssertEqual(vetoes, 1, "DriftOff is asked once")
        XCTAssertNil(audio.currentItem, "playback stops after this episode")
        XCTAssertFalse(audio.testableIsAdvancingQueue)
        XCTAssertEqual(audio.queue.map(\.id), ["ep2"], "the next episode is not consumed")
    }
}
