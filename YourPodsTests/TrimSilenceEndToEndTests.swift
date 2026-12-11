import XCTest
@testable import YourPods

/// Trim Silence through the path it actually runs on: real render blocks into
/// `AudioEffectsTap.process`, then the rate actuator that reads the tap's flag.
///
/// **Why this class exists.** In an earlier build the gap detector was correct in
/// isolation (`AudioDSPTests` drives it one sample at a time and is green) and
/// the tap fed it ONCE PER RENDER CALL. Its 0.35 s hold is a count of samples —
/// 16,800 at 48 kHz — so a gap needed 16,800 consecutive silent buffers: about
/// six minutes at 1,024 frames, 26 minutes at 4,096 frames and 44.1 kHz. Trim
/// Silence never shortened anything, and every unit test passed. These tests run
/// the real block sizes a tap sees, at the real sample rates.
///
/// The detector reads an envelope with a 50 ms release, so the time from the last
/// speech sample to an open gap is the hold PLUS the envelope's fall to −50 dBFS
/// — about 0.46 s for the −30 dBFS speech used here, longer after louder speech.
///
/// Scope limit: the Simulator cannot tell you what a 3× gap sounds like, or
/// whether the first syllable after a gap is clipped. That needs a device.
final class TrimSilenceEndToEndTests: XCTestCase {

    /// The block sizes a tap is handed in practice, at both common podcast rates.
    private static let configurations: [(blockSize: Int, sampleRate: Float)] = [
        (1_024, 44_100), (1_024, 48_000), (4_096, 44_100), (4_096, 48_000),
    ]

    // MARK: - Material

    /// Speech-level programme: two partials, ≈ −30 dBFS peak.
    private static func speech(frames: Int, sampleRate: Float) -> [Float] {
        (0..<frames).map { n in
            let t = Float(n) / sampleRate
            return 0.02 * sinf(2 * .pi * 220 * t) + 0.012 * sinf(2 * .pi * 2_700 * t)
        }
    }

    private static func silence(frames: Int) -> [Float] { Array(repeating: 0, count: frames) }

    private static func blocks(covering seconds: Float, _ config: (blockSize: Int, sampleRate: Float)) -> Int {
        Int((seconds * config.sampleRate / Float(config.blockSize)).rounded(.up))
    }

    private static func gapFlags(_ mono: [Float], _ config: (blockSize: Int, sampleRate: Float)) -> [Int32] {
        TapRenderHarness.renderThroughTap([mono, mono], blockSize: config.blockSize,
                                          sampleRate: config.sampleRate, trimSilence: true).gapFlags
    }

    // MARK: - Detection through the real process path

    /// Half a second of digital silence after speech opens a gap — and not before
    /// the 0.35 s hold has elapsed.
    func test_halfASecondOfSilence_opensAGap_atEveryRealBlockSize() {
        for config in Self.configurations {
            let label = "\(config.blockSize) frames @ \(Int(config.sampleRate)) Hz"
            let speechBlocks = Self.blocks(covering: 1.0, config)
            let silentBlocks = Self.blocks(covering: 0.5, config)
            let input = Self.speech(frames: speechBlocks * config.blockSize, sampleRate: config.sampleRate)
                + Self.silence(frames: silentBlocks * config.blockSize)
            let flags = Self.gapFlags(input, config)

            XCTAssertEqual(flags.last, 1, "0.5 s of silence did not open a gap — \(label)")
            for block in 0..<speechBlocks {
                XCTAssertEqual(flags[block], 0, "a gap opened during speech, block \(block) — \(label)")
            }
            for block in speechBlocks..<flags.count {
                let secondsIntoSilence = Float((block - speechBlocks + 1) * config.blockSize) / config.sampleRate
                if secondsIntoSilence < 0.35 {
                    XCTAssertEqual(flags[block], 0, "a gap opened \(secondsIntoSilence) s into silence, inside the hold — \(label)")
                }
            }
        }
    }

    /// The ordinary rhythm of speech is not a gap: a 250 ms pause between two
    /// phrases must never trigger, or playback stutters through every sentence.
    func test_aQuarterSecondPauseBetweenPhrases_neverOpensAGap() {
        for config in Self.configurations {
            let phrase = Self.speech(frames: Int(0.8 * config.sampleRate), sampleRate: config.sampleRate)
            let input = phrase + Self.silence(frames: Int(0.25 * config.sampleRate)) + phrase
            XCTAssertFalse(Self.gapFlags(input, config).contains(1),
                           "a 250 ms pause opened a gap — \(config.blockSize) frames @ \(Int(config.sampleRate)) Hz")
        }
    }

    /// Speech ends the gap on the first buffer it appears in. Late is worse than
    /// early here: every buffer spent in a gap after speech resumes plays at 3×.
    func test_theGapCloses_onTheFirstBufferBackAtLevel() {
        for config in Self.configurations {
            let label = "\(config.blockSize) frames @ \(Int(config.sampleRate)) Hz"
            let speechBlocks = Self.blocks(covering: 0.5, config)
            let silentBlocks = Self.blocks(covering: 0.8, config)
            let phrase = Self.speech(frames: speechBlocks * config.blockSize, sampleRate: config.sampleRate)
            let input = phrase + Self.silence(frames: silentBlocks * config.blockSize) + phrase
            let flags = Self.gapFlags(input, config)
            let lastSilent = speechBlocks + silentBlocks - 1
            XCTAssertEqual(flags[lastSilent], 1, "precondition: the gap must be open before speech returns — \(label)")
            XCTAssertEqual(flags[lastSilent + 1], 0, "the gap was still open in the first buffer of speech — \(label)")
        }
    }

    // MARK: - The actuator that reads the flag

    /// Inside a gap the ENGINE runs at the user's rate × 3; outside it, at the
    /// user's rate. The user's own rate (`playbackRate`, what the UI, CarPlay and
    /// Now Playing read) never moves.
    @MainActor
    func test_actuator_speedsUpInsideAGap_andRestoresTheUsersRateAfter() {
        for userRate: Float in [1.0, 1.5] {
            let manager = AudioManager()
            manager.setPlaybackRate(userRate)
            manager.isPlaying = true
            manager.skipSilenceEnabled = true

            manager.audioEffects.parameters.inSilenceGap = 1
            manager.testableApplyTrimSilenceRate()
            XCTAssertEqual(manager.testablePlayerRate, userRate * 3, accuracy: 1e-4, "in a gap at \(userRate)×")
            XCTAssertEqual(manager.playbackRate, userRate, "the user's rate must never carry the gap boost")

            manager.audioEffects.parameters.inSilenceGap = 0
            manager.testableApplyTrimSilenceRate()
            XCTAssertEqual(manager.testablePlayerRate, userRate, accuracy: 1e-4, "after the gap at \(userRate)×")
            manager.skipSilenceEnabled = false
        }
    }

    /// EDGE: at the top of the speed ladder the gap rate is clamped, not 9×.
    @MainActor
    func test_EDGE_actuator_clampsTheGapRate() {
        let manager = AudioManager()
        manager.setPlaybackRate(3.0)
        manager.isPlaying = true
        manager.skipSilenceEnabled = true
        manager.audioEffects.parameters.inSilenceGap = 1
        manager.testableApplyTrimSilenceRate()
        XCTAssertEqual(manager.testablePlayerRate, TrimSilenceRateController.maximumEffectiveRate, accuracy: 1e-4)
        manager.skipSilenceEnabled = false
    }

    /// Switching Trim Silence off in the middle of a gap hands the engine straight
    /// back to the user's rate — it must not stay stuck at 3×.
    @MainActor
    func test_switchingTrimSilenceOff_midGap_restoresTheUsersRate() {
        let manager = AudioManager()
        manager.isPlaying = true
        manager.skipSilenceEnabled = true
        manager.audioEffects.parameters.inSilenceGap = 1
        manager.testableApplyTrimSilenceRate()
        XCTAssertEqual(manager.testablePlayerRate, 3, accuracy: 1e-4, "precondition: in a gap")
        manager.skipSilenceEnabled = false
        XCTAssertEqual(manager.testablePlayerRate, 1, accuracy: 1e-4)
        XCTAssertEqual(manager.audioEffects.parameters.trimSilenceEnabled, 0)
    }

    /// Paused means paused: a gap flag left over from before the pause must not
    /// start the engine.
    @MainActor
    func test_actuator_doesNothing_whilePaused() {
        let manager = AudioManager()
        manager.isPlaying = false
        manager.skipSilenceEnabled = true
        manager.audioEffects.parameters.inSilenceGap = 1
        let before = manager.testablePlayerRate
        manager.testableApplyTrimSilenceRate()
        XCTAssertEqual(manager.testablePlayerRate, before)
        manager.skipSilenceEnabled = false
    }

    // MARK: - AirPlay: the route the gap rate must leave alone

    /// Over AirPlay 2 (`.longFormAudio`) the receiver renders the audio: every
    /// `player.rate` write forces it to resync, and the tap's gap detector is
    /// not guaranteed to run at all, so its flag can be stale. The actuator
    /// holds the user's rate for the whole AirPlay stretch.
    @MainActor
    func test_actuator_holdsTheUsersRate_whileTheOutputIsAirPlay() {
        let manager = AudioManager()
        manager.setPlaybackRate(1.5)
        manager.isPlaying = true
        manager.skipSilenceEnabled = true
        manager.currentRouteIsAirPlay = { true }
        manager.testableHandleRouteChange(reason: .routeConfigurationChange)
        manager.audioEffects.parameters.inSilenceGap = 1
        manager.testableApplyTrimSilenceRate()
        XCTAssertEqual(manager.testablePlayerRate, 1.5, accuracy: 1e-4,
                       "a gap must not move the engine's rate while AirPlay renders the audio")
        XCTAssertEqual(manager.playbackRate, 1.5, "the user's rate never moves")
        manager.skipSilenceEnabled = false
    }

    /// EDGE: a handoff to AirPlay in the middle of a gap hands the engine
    /// straight back to the user's rate — it must not stay stuck at 3×.
    @MainActor
    func test_EDGE_aHandoffToAirPlay_midGap_restoresTheUsersRate() {
        let manager = AudioManager()
        manager.isPlaying = true
        manager.skipSilenceEnabled = true
        manager.audioEffects.parameters.inSilenceGap = 1
        manager.testableApplyTrimSilenceRate()
        XCTAssertEqual(manager.testablePlayerRate, 3, accuracy: 1e-4, "precondition: in a gap at 3×")
        manager.currentRouteIsAirPlay = { true }
        manager.testableHandleRouteChange(reason: .newDeviceAvailable)
        manager.testableApplyTrimSilenceRate()
        XCTAssertEqual(manager.testablePlayerRate, 1, accuracy: 1e-4)
        manager.skipSilenceEnabled = false
    }

    /// The cached route flag follows every parsed route change, not just the
    /// pausing `.oldDeviceUnavailable` — a silent reroute must refresh it.
    @MainActor
    func test_everyParsedRouteChange_updatesTheAirPlayFlag() {
        let manager = AudioManager()
        manager.currentRouteIsAirPlay = { true }
        manager.testableHandleRouteChange(reason: .routeConfigurationChange)
        XCTAssertTrue(manager.outputRouteIsAirPlayForTest,
                      "a non-pausing route change must still refresh the cached AirPlay flag")
        manager.currentRouteIsAirPlay = { false }
        manager.testableHandleRouteChange(reason: .override)
        XCTAssertFalse(manager.outputRouteIsAirPlayForTest)
    }

    // MARK: - The tap attaches only when an effect needs it

    private static func fixtureItem(id: String) -> QueueItem {
        QueueItem(id: id, title: "Episode", podcastTitle: "Pod",
                  audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil,
                  durationSeconds: 3600, positionSeconds: 0,
                  podcastUrl: "https://example.com/feed", pubDate: nil)
    }

    /// An `audioMix` carrying a tap forces the phone to render the audio, which
    /// over buffered AirPlay 2 is a silent-audio hazard — and with every effect
    /// off it buys nothing. No effect on → no attach request.
    @MainActor
    func test_playEpisode_requestsNoTapAttach_whenEveryEffectIsOff() async {
        let manager = AudioManager()
        await manager.playEpisode(Self.fixtureItem(id: "fx-off"), autoPlay: false)
        XCTAssertEqual(manager.testableEffectsTapAttachRequests, 0,
                       "with every effect off, nothing may attach an audioMix to the item")
        manager.stop()
    }

    @MainActor
    func test_playEpisode_requestsTheTapAttach_whenAnEffectIsOn() async {
        let manager = AudioManager()
        manager.volumeBoostEnabled = true
        await manager.playEpisode(Self.fixtureItem(id: "fx-on"), autoPlay: false)
        XCTAssertEqual(manager.testableEffectsTapAttachRequests, 1,
                       "an effect that is on needs the tap on the item being built")
        manager.volumeBoostEnabled = false
        manager.stop()
    }

    /// Scenario: every effect off at load, one switched on mid-episode — the
    /// tap attaches lazily, once, and a second effect does not attach it again.
    @MainActor
    func test_togglingAnEffectOn_midEpisode_attachesTheTapLazily_once() async {
        let manager = AudioManager()
        await manager.playEpisode(Self.fixtureItem(id: "fx-lazy"), autoPlay: false)
        XCTAssertEqual(manager.testableEffectsTapAttachRequests, 0, "precondition: nothing attached at load")
        manager.skipSilenceEnabled = true
        XCTAssertEqual(manager.testableEffectsTapAttachRequests, 1, "the first effect switched on attaches the tap")
        manager.voiceBoostEnabled = true
        XCTAssertEqual(manager.testableEffectsTapAttachRequests, 1, "the item already carries the tap")
        manager.skipSilenceEnabled = false
        manager.voiceBoostEnabled = false
        manager.stop()
    }

    /// EDGE: toggling an effect on with nothing loaded attaches nothing (and
    /// must not crash on the missing item).
    @MainActor
    func test_EDGE_togglingAnEffectOn_withNothingLoaded_attachesNothing() {
        let manager = AudioManager()
        manager.normalizeLoudnessEnabled = true
        XCTAssertEqual(manager.testableEffectsTapAttachRequests, 0)
        manager.normalizeLoudnessEnabled = false
    }

    // MARK: - The actuator's lifetime (audit 02.6)

    @MainActor
    func test_trimSilenceTimer_stops_whenPaused() {
        let manager = AudioManager()
        manager.skipSilenceEnabled = true
        XCTAssertFalse(manager.testableTrimSilenceTimerIsRunning, "switched on while paused: nothing to actuate")
        manager.handlePlayerRateChange(1)
        XCTAssertTrue(manager.testableTrimSilenceTimerIsRunning, "playing with Trim Silence on: the actuator polls")
        manager.handlePlayerRateChange(0)
        XCTAssertFalse(manager.testableTrimSilenceTimerIsRunning, "paused: the 50 ms timer must not keep waking main")
        manager.handlePlayerRateChange(1)
        manager.skipSilenceEnabled = false
        XCTAssertFalse(manager.testableTrimSilenceTimerIsRunning)
    }

    /// Guard for the fix (passes before it): starting the actuator because playback started must not write
    /// `player.rate`. `startPlayerAtCurrentRate` defers a non-1× rate through `pendingPlaybackRate`, because a rate
    /// written on an item that is not ready yet is the "silent stop".
    @MainActor
    func test_startingTheActuator_writesNoRate() {
        let manager = AudioManager()
        manager.setPlaybackRate(1.5)
        manager.skipSilenceEnabled = true
        manager.isPlaying = true   // as play() and the rate KVO set it
        XCTAssertEqual(manager.testablePlayerRate, 0, accuracy: 1e-4, "the actuator's start must not touch the engine rate")
        manager.skipSilenceEnabled = false
    }

    // MARK: - The gap flag across episodes (audit 02.8)

    @MainActor
    func test_aNewEpisodeStartsOutOfTheGap_whenThePreviousEndedInsideOne() async {
        let manager = AudioManager(urlResolver: GatedURLResolver(), sessionActivator: TranscriptNoopSession())
        manager.skipSilenceEnabled = true
        manager.audioEffects.parameters.inSilenceGap = 1   // the previous episode's last buffer was inside a gap
        await manager.playEpisode(Self.fixtureItem(id: "next"), autoPlay: false)
        XCTAssertEqual(manager.audioEffects.parameters.inSilenceGap, 0, "a new item starts outside any gap")
        manager.audioEffects.parameters.inSilenceGap = 1
        manager.stop()
        XCTAssertEqual(manager.audioEffects.parameters.inSilenceGap, 0, "and a stop leaves no gap behind")
        manager.skipSilenceEnabled = false
    }

    func test_prepare_clearsAStaleGapFlag() {
        let tap = AudioEffectsTap()
        tap.parameters.inSilenceGap = 1
        tap.prepare(channelCount: 2, sampleRate: 44_100)
        XCTAssertEqual(tap.parameters.inSilenceGap, 0)
    }
}
