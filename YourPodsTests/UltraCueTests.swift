import XCTest
import CryptoKit
import MediaPlayer
@testable import YourPods

/// The topic jump's chime. `AudioManager.playCue()` plays it once and returns when
/// it ends, is stopped, or cannot play, so the run's driver can start the next part after the chime and
/// never over it.
///
/// The sound source is a seam (`UltraCueBackend`), so nothing here touches `AVAudioPlayer`. The fake
/// mirrors the real player where it matters: `stop()` does not call the finish callback (an
/// `AVAudioPlayer`'s delegate hears nothing for a player that was stopped). The tests wait by polling
/// the main actor, never by sleeping.
///
/// This file's last section, `UltraChimeAssetTests`, is the asset pin.
@MainActor
final class UltraCueTests: XCTestCase {

    // MARK: - Fixtures

    /// Records what the engine asks of it; finishes only when the test says so.
    @MainActor
    private final class FakeCueBackend: UltraCueBackend {
        private(set) var startCount = 0
        private(set) var stopCount = 0
        private let canStart: Bool
        /// Kept after `stop()` too, so a test can deliver the late finish an engine could still send.
        private(set) var lastOnFinish: (@MainActor () -> Void)?
        private var liveOnFinish: (@MainActor () -> Void)?

        init(canStart: Bool = true) { self.canStart = canStart }

        func start(onFinish: @escaping @MainActor () -> Void) -> Bool {
            startCount += 1
            guard canStart else { return false }
            lastOnFinish = onFinish
            liveOnFinish = onFinish
            return true
        }

        func stop() {
            stopCount += 1
            liveOnFinish = nil
        }

        /// The sound ended: the callback fires once.
        func finish() {
            let callback = liveOnFinish
            liveOnFinish = nil
            callback?()
        }

        /// A finish that arrives after the engine stopped this backend.
        func finishLate() { lastOnFinish?() }
    }

    /// An `AudioManager` whose cue factory hands out fakes and remembers them.
    @MainActor
    private final class Rig {
        let manager: AudioManager
        private(set) var made: [FakeCueBackend] = []
        /// The chime is not bundled: the factory has no backend to give.
        var assetIsMissing = false
        var backendsCanStart = true

        init(defaults: UserDefaults) {
            manager = AudioManager(urlResolver: GatedURLResolver(), sessionActivator: CueTestNoSession(), queueDefaults: defaults)
            manager.makeCueBackend = { [weak self] in
                guard let self, !self.assetIsMissing else { return nil }
                let backend = FakeCueBackend(canStart: self.backendsCanStart)
                self.made.append(backend)
                return backend
            }
        }
    }

    private struct CueTestNoSession: AudioSessionActivating { func activate() async {} }

    private func makeRig() -> Rig {
        let suite = "UltraCueTests-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            XCTFail("no isolated defaults suite")
            return Rig(defaults: .standard)
        }
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return Rig(defaults: defaults)
    }

    /// Bounded poll on the main actor. A count of yields, not a time: nothing sleeps.
    private func poll(maxIterations: Int = 10_000, until condition: () -> Bool) async -> Bool {
        var i = 0
        while !condition() {
            guard i < maxIterations else { return false }
            i += 1
            await Task.yield()
        }
        return true
    }

    private func segmentItem() -> QueueItem {
        QueueItem(id: QueueItem.playlistSegmentIdPrefix + "m1", title: "Moment m1", podcastTitle: "Pod",
                  audioUrl: "https://cdn.example.com/m1.mp3", artworkUrl: nil,
                  durationSeconds: 3600, positionSeconds: 0,
                  podcastUrl: "https://example.com/feed", pubDate: nil,
                  startSec: 0, endSec: 90)
    }

    // MARK: - Waiting

    func test_playCue_returnsOnlyAfterTheBackendFinishes() async {
        let rig = makeRig()
        var done = false
        let task = Task { await rig.manager.playCue(); done = true }

        let started = await poll { rig.made.first?.startCount == 1 }
        XCTAssertTrue(started, "playCue() never started its backend")
        _ = await poll(maxIterations: 200) { done }   // give a wrongly early return every chance to show
        XCTAssertFalse(done, "playCue() returned while the chime was still playing")

        rig.made.first?.finish()
        await task.value
        XCTAssertTrue(done)
        XCTAssertEqual(rig.made.count, 1)
        XCTAssertEqual(rig.made.first?.stopCount, 0, "a chime that ended by itself needs no stop")
    }

    func test_playCue_withNoBackend_returnsAtOnce() async {
        let rig = makeRig()
        rig.assetIsMissing = true

        await rig.manager.playCue()   // would hang forever if it waited for a sound that cannot play

        XCTAssertEqual(rig.made.count, 0)
    }

    func test_playCue_whenTheBackendCannotStart_returnsAtOnce() async {
        let rig = makeRig()
        rig.backendsCanStart = false

        await rig.manager.playCue()

        XCTAssertEqual(rig.made.count, 1)
        XCTAssertEqual(rig.made.first?.startCount, 1)
    }

    func test_aCue_playsAgain_afterTheLastOneFinished() async {
        let rig = makeRig()
        for round in 1...2 {
            let task = Task { await rig.manager.playCue() }
            let started = await poll { rig.made.count == round && rig.made.last?.startCount == 1 }
            XCTAssertTrue(started, "cue \(round) never started")
            rig.made.last?.finish()
            await task.value
        }
        XCTAssertEqual(rig.made.map(\.stopCount), [0, 0])
    }

    // MARK: - Stopping

    func test_stopCue_endsAWaitingCue_andStopsTheBackend() async {
        let rig = makeRig()
        var done = false
        let task = Task { await rig.manager.playCue(); done = true }
        let started = await poll { rig.made.first?.startCount == 1 }
        XCTAssertTrue(started)
        XCTAssertFalse(done)

        rig.manager.stopCue()
        await task.value

        XCTAssertTrue(done, "stopCue() must end the wait")
        XCTAssertEqual(rig.made.first?.stopCount, 1)
    }

    func test_stopCue_withNoCue_doesNothing() {
        let rig = makeRig()

        rig.manager.stopCue()

        XCTAssertEqual(rig.made.count, 0)
    }

    /// EDGE: the exactly-once rule. A finish that reaches the engine after the cue was stopped must not
    /// resume anything twice (a second resume traps).
    func test_aFinishAfterStopCue_isIgnored() async {
        let rig = makeRig()
        let task = Task { await rig.manager.playCue() }
        let started = await poll { rig.made.first?.startCount == 1 }
        XCTAssertTrue(started)

        rig.manager.stopCue()
        await task.value
        rig.made.first?.finishLate()

        XCTAssertEqual(rig.made.first?.stopCount, 1)
    }

    func test_aSecondCue_stopsTheFirst() async {
        let rig = makeRig()
        var firstDone = false
        var secondDone = false
        let first = Task { await rig.manager.playCue(); firstDone = true }
        let firstStarted = await poll { rig.made.first?.startCount == 1 }
        XCTAssertTrue(firstStarted)

        let second = Task { await rig.manager.playCue(); secondDone = true }
        let secondStarted = await poll { rig.made.count == 2 && rig.made.last?.startCount == 1 }
        XCTAssertTrue(secondStarted, "the second cue never started")

        await first.value
        XCTAssertTrue(firstDone, "starting a second cue must end the first")
        XCTAssertEqual(rig.made.first?.stopCount, 1, "the first chime must be stopped, not left to overlap")
        XCTAssertFalse(secondDone)

        // The first backend's late finish belongs to a cue that is over: it must not end the second one.
        rig.made.first?.finishLate()
        _ = await poll(maxIterations: 200) { secondDone }
        XCTAssertFalse(secondDone, "a stale finish ended the cue that replaced it")
        XCTAssertEqual(rig.made.last?.stopCount, 0)

        rig.made.last?.finish()
        await second.value
        XCTAssertTrue(secondDone)
    }

    // MARK: - What the cue never touches

    /// The cue is not playback: it plays beside the paused episode and writes nothing the player
    /// shows or the engine decides on.
    func test_playCue_touchesNoPlaybackState() async {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        // The Now Playing center is process-global: don't leave this test's item on it for the next one.
        addTeardownBlock { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil }
        let rig = makeRig()
        let manager = rig.manager
        let item = segmentItem()
        manager.currentItem = item
        manager.testableSetPlaybackState(position: 12, duration: 3600)
        manager.playbackRate = 1.5   // the cue runs at 1× whatever this says; it must not be reset either
        manager.testableUpdateNowPlayingInfo(for: item)
        let before = snapshot(of: manager)
        XCTAssertNotNil(before.nowPlaying, "the fixture should have put something on Now Playing to compare")

        let task = Task { await manager.playCue() }
        let started = await poll { rig.made.first?.startCount == 1 }
        XCTAssertTrue(started)
        let during = snapshot(of: manager)
        rig.made.first?.finish()
        await task.value

        XCTAssertEqual(during, before, "state changed while the chime played")
        XCTAssertEqual(snapshot(of: manager), before, "state changed by the chime")
    }

    private struct PlaybackSnapshot: Equatable {
        var nowPlaying: NSDictionary?
        var isPlaying: Bool
        var wantsPlayback: Bool
        var currentItemId: String?
        var engineRate: Float
        var playbackRate: Float
        var position: TimeInterval
        var errorMessage: String?
        var playbackEventTime: Date
        var isBuffering: Bool
        var isRecovering: Bool
        var recoveryAttempts: Int
        var clipState: ClipPlaybackState
    }

    private func snapshot(of manager: AudioManager) -> PlaybackSnapshot {
        // The artwork is applied to Now Playing asynchronously by the update the fixture started, long
        // before any cue; the cue writes none of it. Every other key is compared.
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo
        info?[MPMediaItemPropertyArtwork] = nil
        return PlaybackSnapshot(
            nowPlaying: info.map { $0 as NSDictionary },
            isPlaying: manager.isPlaying,
            wantsPlayback: manager.wantsPlaybackForTest,
            currentItemId: manager.currentItem?.id,
            engineRate: manager.testablePlayerRate,
            playbackRate: manager.playbackRate,
            position: manager.currentPosition,
            errorMessage: manager.errorMessage,
            playbackEventTime: manager.playbackEventTime,
            isBuffering: manager.isBuffering,
            isRecovering: manager.isRecoveringForTest,
            recoveryAttempts: manager.recoveryAttemptsForTest,
            clipState: manager.clipState)
    }
}

// MARK: - UltraChimeAssetTests

/// The chime came from the server repo with its SHA-256. Both are
/// in this repo: the file as a resource of the iOS and Mac apps, the hash as `UltraChime.sha256`. The pin
/// check below is pure, so its table covers every pairing, including the two a half-landed change would make.
/// `UltraChimeProjectTests` pins the hash to the contract's value and both targets to the file.
final class UltraChimeAssetTests: XCTestCase {

    /// Why the file and the pinned hash disagree, or nil when they agree. Pure, so the table below can
    /// cover every pairing, not only the one this repo is in today.
    static func chimePinProblem(file: URL?, pinnedSHA256: String) -> String? {
        guard let file else {
            return pinnedSHA256.isEmpty ? nil : "a hash is pinned but no chime is bundled"
        }
        guard let data = try? Data(contentsOf: file) else { return "the bundled chime cannot be read" }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if pinnedSHA256.isEmpty { return "a chime is bundled but no hash is pinned" }
        return digest == pinnedSHA256 ? nil : "the bundled chime's SHA-256 is \(digest), not the pinned \(pinnedSHA256)"
    }

    func test_theChimeIsInTheAppBundle_andItsBytesMatchThePinnedHash() {
        XCTAssertNotNil(UltraChime.bundledURL, "the chime is a resource of the app")
        XCTAssertFalse(UltraChime.sha256.isEmpty, "the chime's hash is pinned")
        XCTAssertNil(Self.chimePinProblem(file: UltraChime.bundledURL, pinnedSHA256: UltraChime.sha256))
    }

    func test_thePinCheck_failsWhenOnlyOneOfTheTwoIsPresent() throws {
        let bytes = Data("not a chime".utf8)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ultra-chime-\(UUID().uuidString).mp3")
        try bytes.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()

        let rows: [(name: String, file: URL?, pin: String, fails: Bool)] = [
            ("neither", nil, "", false),
            ("both, and they match", file, hash, false),
            ("a chime with no pinned hash", file, "", true),
            ("a pinned hash with no chime", nil, hash, true),
            ("both, and they differ", file, String(repeating: "0", count: 64), true),
        ]
        for row in rows {
            let problem = Self.chimePinProblem(file: row.file, pinnedSHA256: row.pin)
            XCTAssertEqual(problem != nil, row.fails, "\(row.name): \(problem ?? "no problem reported")")
        }
    }
}
