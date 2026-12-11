import os
import XCTest
@testable import YourPods

/// The run player: a moment or a topic plays as a run of parts on the segment seam, and between two
/// parts it makes the jump. Everything here is driven through fakes — a `PlaylistSegmentEngine` that echoes
/// `.paused` / `.resumed` the way `AudioManager` does, a cue and an announcer that finish when the test says so, and
/// an injected `sleep` — so nothing sleeps in real time. The tests wait by polling the main actor with
/// `Task.yield()`, never by sleeping.
///
/// The jump is asserted on one shared `trace`, so the order of its steps is pinned, not only that each happened:
/// the next part loads paused, the chime plays, "Later in the episode" is announced, and only then the part plays.
@MainActor
final class UltraRunPlayerTests: XCTestCase {

    // MARK: - Doubles

    /// The order in which the engine, the cue, the announcer and the listener callback were asked for things.
    @MainActor
    private final class Trace {
        private(set) var lines: [String] = []
        func add(_ line: String) { lines.append(line) }
    }

    /// `AudioManager` as the run sees it: one session that sets the listener's episode aside, loads that finish
    /// when told to, and a `.paused` / `.resumed` echo for a segment, raised synchronously from the call.
    @MainActor
    private final class FakeEngine: PlaylistSegmentEngine {
        weak var player: UltraRunPlayer?
        let trace: Trace
        var isInSegmentSession = false
        var enginePosition: TimeInterval = 0
        var engineIsPlaying = false
        /// The engine means to play but is not sounding: a stream that is buffering or recovering (`isPlaying` false,
        /// `intendsPlayback` true). A session that begins pauses the episode, which clears the intent too.
        var stalledButIntending = false
        var engineIntendsPlayback: Bool { engineIsPlaying || stalledButIntending }
        /// What `PlayerManager` would report as the current item: the listener's episode, then the part loaded.
        var currentItemId: String? = "listener-episode"
        /// The episode `endSegmentSession()` puts back; a test changes it to model a server adopt.
        var restoredItemId: String?
        private var stashedItemId: String?
        /// A load that lands this far from where it was asked to start.
        var landingOffset: TimeInterval = 0
        /// Where the next loads land, whatever they were asked for (a seek accepted while the load was in flight).
        var landingPosition: TimeInterval?
        var holdLoads = false
        private var heldLoads: [CheckedContinuation<Void, Never>] = []
        /// Loads that have started and not finished.
        var heldLoadCount: Int { heldLoads.count }

        private(set) var loaded: [(item: QueueItem, autoPlay: Bool)] = []
        /// Whether each load kept the engine's rate (`keepingRate`), parallel to `loaded`.
        private(set) var keptRates: [Bool] = []
        private(set) var seeks: [TimeInterval] = []
        private(set) var beginCount = 0
        private(set) var endCount = 0
        private(set) var pauseCount = 0
        private(set) var resumeCount = 0

        init(trace: Trace) { self.trace = trace }

        func beginSegmentSession() {
            trace.add("begin")
            beginCount += 1
            isInSegmentSession = true
            stashedItemId = currentItemId
            restoredItemId = currentItemId
            engineIsPlaying = false      // beginning a session pauses the listener's episode
            stalledButIntending = false
        }

        func loadSegment(_ item: QueueItem, autoPlay: Bool, keepingRate: Bool) async {
            trace.add("load:\(item.id):\(autoPlay)")
            loaded.append((item, autoPlay))
            keptRates.append(keepingRate)
            currentItemId = item.id
            if holdLoads { await withCheckedContinuation { heldLoads.append($0) } }
            enginePosition = landingPosition ?? (TimeInterval(item.positionSeconds) + landingOffset)
            engineIsPlaying = autoPlay
        }

        func releaseLoads() {
            holdLoads = false
            let waiting = heldLoads
            heldLoads = []
            waiting.forEach { $0.resume() }
        }

        func seekSegment(to seconds: TimeInterval) {
            trace.add("seek:\(Int(seconds))")
            seeks.append(seconds)
            enginePosition = seconds
        }

        func pauseSegment() {
            trace.add("pause")
            pauseCount += 1
            engineIsPlaying = false
            player?.handle(.paused)
        }

        func resumeSegment() {
            trace.add("resume")
            resumeCount += 1
            engineIsPlaying = true
            player?.handle(.resumed)
        }

        func endSegmentSession() {
            trace.add("end")
            endCount += 1
            isInSegmentSession = false
            engineIsPlaying = false
            enginePosition = 0           // AudioManager resets currentPosition to the stash
            currentItemId = restoredItemId
        }
    }

    /// Plays until the test calls `finish()`; `stopCue()` ends it like the real one does.
    @MainActor
    private final class FakeCue: UltraCuePlaying {
        let trace: Trace
        private(set) var playCount = 0
        private(set) var stopCount = 0
        private var continuation: CheckedContinuation<Void, Never>?
        var isPlaying: Bool { continuation != nil }

        init(trace: Trace) { self.trace = trace }

        func playCue() async {
            trace.add("cue.start")
            playCount += 1
            await withCheckedContinuation { continuation = $0 }
        }

        func stopCue() {
            trace.add("cue.stop")
            stopCount += 1
            finish()
        }

        /// The chime ended by itself.
        func finish() {
            let waiting = continuation
            continuation = nil
            waiting?.resume()
        }
    }

    /// Speaks until the test calls `release()`, or the awaiting task is cancelled (as the real one returns).
    @MainActor
    private final class FakeAnnouncer: UltraJumpAnnouncing {
        let trace: Trace
        private(set) var calls: [(text: String, limit: Duration)] = []
        private(set) var cancelledCount = 0
        private var continuation: CheckedContinuation<Void, Never>?
        var isSpeaking: Bool { continuation != nil }

        init(trace: Trace) { self.trace = trace }

        func announce(_ text: String, limit: Duration) async {
            calls.append((text, limit))
            // The non-waiting kind (the failure line) is posted and returns, as the real announcer does at `.zero`.
            if limit == .zero { return }
            trace.add("announce")
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation = $0 }
            } onCancel: {
                Task { @MainActor in self.cancel() }
            }
        }

        func release() {
            let waiting = continuation
            continuation = nil
            waiting?.resume()
        }

        private func cancel() {
            guard continuation != nil else { return }
            cancelledCount += 1
            release()
        }
    }

    /// The note's 3 s timer: asks for a sleep and waits for the test to fire it.
    @MainActor
    private final class FakeSleeper {
        private(set) var requested: [Duration] = []
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func sleep(_ duration: Duration) async {
            requested.append(duration)
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiting.append($0) }
            } onCancel: {
                Task { @MainActor in self.fireAll() }
            }
        }

        func fireAll() {
            let all = waiting
            waiting = []
            all.forEach { $0.resume() }
        }
    }

    /// One player with every double wired in.
    @MainActor
    private final class Rig {
        let trace = Trace()
        let engine: FakeEngine
        let cue: FakeCue
        let announcer: FakeAnnouncer
        let sleeper = FakeSleeper()
        var settings: UltraRunSettings
        var localFile: URL?
        /// The signed-in account, as the host reads it; a test changes it to model a switch or a sign-out.
        var account: String? = "listener@example.com"
        private(set) var localFileRequests: [String] = []
        private(set) var finished: [UltraRun] = []
        /// The account each done mark was handed over with.
        private(set) var finishedAccounts: [String] = []
        private(set) var resumeListenerCount = 0
        /// Every `onUpNextEnded` call, in order.
        private(set) var upNextEnds: [(rowId: String, outcome: UltraUpNextOutcome)] = []
        /// Advance leases the run took (`protectLoad`), and how many of them it gave back: the release closure is `@Sendable`.
        private(set) var leasesTaken = 0
        let leasesReleased = OSAllocatedUnfairLock(initialState: 0)
        private(set) var player: UltraRunPlayer!

        init(settings: UltraRunSettings = UltraRunSettings(jumpNote: true, jumpSound: true, nextLeavesTopic: false),
             listenerPlaying: Bool = true) {
            self.settings = settings
            let engine = FakeEngine(trace: trace)
            engine.engineIsPlaying = listenerPlaying
            self.engine = engine
            let cue = FakeCue(trace: trace)
            self.cue = cue
            let announcer = FakeAnnouncer(trace: trace)
            self.announcer = announcer
            player = UltraRunPlayer(
                engine: engine, cue: cue, announcer: announcer,
                settings: { [unowned self] in self.settings },
                resumeListener: { [unowned self] in
                    self.resumeListenerCount += 1
                    self.trace.add("resumeListener")
                },
                currentItemId: { [unowned self] in self.engine.currentItemId },
                localFile: { [unowned self] guid in
                    self.localFileRequests.append(guid)
                    return self.localFile
                },
                account: { [unowned self] in self.account },
                onFinished: { [unowned self] run, account in
                    self.finished.append(run)
                    self.finishedAccounts.append(account)
                    self.trace.add("finished")
                },
                sleep: { [sleeper] duration in await sleeper.sleep(duration) },
                protectLoad: { [unowned self, leasesReleased] _ in
                    self.leasesTaken += 1
                    return { leasesReleased.withLock { $0 += 1 } }
                })
            engine.player = player
            player.onUpNextEnded = { [unowned self] rowId, outcome in
                self.upNextEnds.append((rowId, outcome))
                self.trace.add("upNextEnded")
            }
        }
    }

    // MARK: - Fixtures

    private static let partOne = UltraPart(startSec: 754, endSec: 1201)
    private static let partTwo = UltraPart(startSec: 6020, endSec: 6262)
    private static let partThree = UltraPart(startSec: 7000, endSec: 7100)
    private static let one = "ultra-topic:t1#1"
    private static let two = "ultra-topic:t1#2"

    private let source = UltraRunSource(
        episodeGuid: "ep-guid", podcastUrl: "https://feed.example.com/rss",
        audioUrl: "https://dts.podtrac.com/redirect.mp3/cdn.example.com/ep.mp3",
        episodeTitle: "The Episode", podcastTitle: "The Show", artworkUrl: "https://art.example.com/a.jpg",
        durationSeconds: 7200)

    private func topicRun(parts: [UltraPart]? = nil, id: String = "ultra-topic:t1") throws -> UltraRun {
        try XCTUnwrap(UltraRun(topic: UltraTopic(id: id, title: "The whole topic", summary: nil,
                                                 parts: parts ?? [Self.partOne, Self.partTwo],
                                                 totalSec: nil, played: false)))
    }

    private func momentRun() throws -> UltraRun {
        try XCTUnwrap(UltraRun(moment: UltraMoment(id: "ultra-moment:m1", startSec: 100, endSec: 160,
                                                   title: "A moment", quote: nil)))
    }

    // MARK: - Waiting (polls the main actor; never sleeps)

    private func waitUntil(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) async {
        for _ in 0..<1_000 {
            if condition() { return }
            await Task.yield()
        }
        XCTFail("timed out waiting for \(what)", file: file, line: line)
    }

    /// Lets every ready task run, for an assertion that nothing more happens.
    private func settle() async {
        for _ in 0..<60 { await Task.yield() }
    }

    /// A rig whose run is playing part 1 of a two-part topic.
    private func playingRig(settings: UltraRunSettings = UltraRunSettings(jumpNote: true, jumpSound: true,
                                                                        nextLeavesTopic: false),
                            listenerPlaying: Bool = true, parts: [UltraPart]? = nil) async throws -> (Rig, UltraRun) {
        let rig = Rig(settings: settings, listenerPlaying: listenerPlaying)
        let run = try topicRun(parts: parts)
        rig.player.play(run, source: source)
        await waitUntil("part 1 to play") { rig.player.status == .playing }
        return (rig, run)
    }

    /// The playhead of part 1 reaches its end, the way the engine reports it: paused, then `.reachedEnd`.
    private func endPart(_ index: Int, of rig: Rig, run: UltraRun) {
        let part = run.parts[index]
        rig.engine.enginePosition = TimeInterval(part.endSec)
        rig.engine.engineIsPlaying = false
        rig.player.handle(.reachedEnd(itemId: run.partItemId(index)))
    }

    /// A rig in the middle of the chime, between part 1 and part 2.
    private func rigJumpingInTheCue() async throws -> (Rig, UltraRun) {
        let (rig, run) = try await playingRig()
        endPart(0, of: rig, run: run)
        await waitUntil("the chime") { rig.cue.isPlaying }
        return (rig, run)
    }

    /// A rig in the middle of the announcement, the chime over.
    private func rigJumpingInTheAnnouncement() async throws -> (Rig, UltraRun) {
        let (rig, run) = try await rigJumpingInTheCue()
        rig.cue.finish()
        await waitUntil("the announcement") { rig.announcer.isSpeaking }
        return (rig, run)
    }

    // MARK: - Starting a run

    /// During a topic jump the engine is paused and the next part loads with autoPlay off, so the engine says nothing is
    /// playing. The run still means to play: the sleep timer's "meant to play" reading must say so.
    func test_aJumpingRun_isMeantToPlay_forThePlayerHost() async throws {
        let (rig, _) = try await rigJumpingInTheCue()
        let host = PlayerManager(audioManager: AudioManager())
        host.ultraRun = rig.player
        XCTAssertEqual(rig.player.status, .jumping, "precondition")
        XCTAssertTrue(host.isMeantToPlay, "a run in its jump is meant to play")
    }

    func test_play_beginsTheSession_thenLoadsPartOneWithAutoPlay_readingWasPlayingBeforeBegin() async throws {
        let rig = Rig(listenerPlaying: true)
        rig.localFile = URL(fileURLWithPath: "/tmp/ep.mp3")
        let run = try topicRun()

        rig.player.play(run, source: source)

        XCTAssertEqual(rig.trace.lines, ["begin"], "the session opens synchronously; the load is deferred")
        XCTAssertEqual(rig.player.status, .loading)
        XCTAssertEqual(rig.player.run, run)
        XCTAssertEqual(rig.player.source, source)
        XCTAssertEqual(rig.player.partIndex, 0)
        await waitUntil("part 1 to play") { rig.player.status == .playing }
        XCTAssertEqual(rig.trace.lines, ["begin", "load:\(Self.one):true"])
        let item = try XCTUnwrap(rig.engine.loaded.first?.item)
        XCTAssertEqual(item.startSec, 754)
        XCTAssertEqual(item.endSec, 1201)
        XCTAssertEqual(item.positionSeconds, 754)
        XCTAssertEqual(item.localFileUrl, rig.localFile, "a download plays from disk")
        XCTAssertEqual(rig.localFileRequests, ["ep-guid"])
        XCTAssertFalse(item.privacyMode)

        rig.player.stop()
        XCTAssertEqual(rig.resumeListenerCount, 1,
                       "the listener was playing before the session began, and beginning it paused them: wasPlaying is read first")
    }

    func test_play_secondRunWhileOneIsOpen_keepsTheFirstStash() async throws {
        let (rig, _) = try await playingRig(listenerPlaying: true)
        let other = try topicRun(id: "ultra-topic:t2")

        rig.player.play(other, source: source)
        await waitUntil("the second run to play") { rig.player.status == .playing && rig.player.run == other }

        XCTAssertEqual(rig.engine.beginCount, 1, "AudioManager.beginSegmentSession is idempotent; the run does not reopen it")
        XCTAssertEqual(rig.engine.loaded.last?.item.id, "ultra-topic:t2#1")
        rig.player.stop()
        XCTAssertEqual(rig.resumeListenerCount, 1, "wasPlaying and the stashed episode survive from the first run")
        XCTAssertEqual(rig.engine.endCount, 1)
    }

    // MARK: - The jump

    func test_reachedEndOfPartOne_makesTheJumpInOrder_loadChimeAnnouncementThenPlay() async throws {
        let (rig, run) = try await playingRig()
        endPart(0, of: rig, run: run)

        await waitUntil("the chime") { rig.cue.isPlaying }
        XCTAssertEqual(rig.trace.lines, ["begin", "load:\(Self.one):true", "load:\(Self.two):false", "cue.start"],
                       "the next part loads paused first, so it buffers while the chime plays")
        XCTAssertEqual(rig.player.status, .jumping)
        XCTAssertEqual(rig.player.partIndex, 1)
        XCTAssertEqual(rig.engine.resumeCount, 0)
        XCTAssertTrue(rig.announcer.calls.isEmpty, "never over the chime")

        rig.cue.finish()
        await waitUntil("the announcement") { rig.announcer.isSpeaking }
        XCTAssertEqual(rig.announcer.calls.count, 1)
        XCTAssertEqual(rig.announcer.calls.first?.text, UltraRunCopy.laterInEpisode)
        XCTAssertFalse(UltraRunCopy.laterInEpisode.isEmpty)
        XCTAssertEqual(rig.announcer.calls.first?.limit, .seconds(3))
        XCTAssertTrue(rig.player.showsJumpNote)
        XCTAssertEqual(rig.player.status, .jumping, "still jumping until the announcement ends")
        XCTAssertEqual(rig.engine.resumeCount, 0)

        rig.announcer.release()
        await waitUntil("part 2 to play") { rig.player.status == .playing }
        XCTAssertEqual(rig.trace.lines.suffix(2), ["announce", "resume"])
        XCTAssertEqual(rig.engine.resumeCount, 1)
        XCTAssertFalse(rig.player.heldAtJump)
        XCTAssertTrue(rig.player.showsJumpNote, "the note's 3 s timer started at step 3 and has not fired yet")
        XCTAssertEqual(rig.sleeper.requested, [.seconds(3)])

        rig.sleeper.fireAll()
        await waitUntil("the note to go") { !rig.player.showsJumpNote }
        XCTAssertEqual(rig.engine.pauseCount, 0, "the part had ended on its own: the engine was already paused")
        XCTAssertEqual(rig.engine.endCount, 0, "a jump never ends the session")
        XCTAssertTrue(rig.finished.isEmpty, "a jump is not the end of the run")
    }

    func test_jump_withBothTogglesOff_loadsPausedThenResumesAtOnce_withNoCueAndNoAnnouncer() async throws {
        let (rig, run) = try await playingRig(settings: UltraRunSettings(jumpNote: false, jumpSound: false,
                                                                         nextLeavesTopic: false))
        endPart(0, of: rig, run: run)

        await waitUntil("the resume") { rig.engine.resumeCount == 1 }
        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertEqual(rig.trace.lines, ["begin", "load:\(Self.one):true", "load:\(Self.two):false", "resume"])
        XCTAssertEqual(rig.cue.playCount, 0)
        XCTAssertTrue(rig.announcer.calls.isEmpty)
        XCTAssertFalse(rig.player.showsJumpNote)
        XCTAssertTrue(rig.sleeper.requested.isEmpty)
    }

    func test_jump_followsEachToggleOnItsOwn() async throws {
        let rows: [(sound: Bool, note: Bool, why: String)] = [
            (false, true, "sound off, note on: the announcer, no cue"),
            (true, false, "sound on, note off: the cue, no announcer, no note"),
        ]
        for row in rows {
            let (rig, run) = try await playingRig(settings: UltraRunSettings(jumpNote: row.note, jumpSound: row.sound,
                                                                             nextLeavesTopic: false))
            endPart(0, of: rig, run: run)

            if row.sound {
                await waitUntil("the chime — \(row.why)") { rig.cue.isPlaying }
                XCTAssertEqual(rig.announcer.calls.count, 0, row.why)
                rig.cue.finish()
            } else {
                await waitUntil("the announcement — \(row.why)") { rig.announcer.isSpeaking }
                XCTAssertEqual(rig.cue.playCount, 0, row.why)
                XCTAssertEqual(rig.announcer.calls.first?.text, UltraRunCopy.laterInEpisode, row.why)
                XCTAssertTrue(rig.player.showsJumpNote, row.why)
                rig.announcer.release()
            }
            await waitUntil("part 2 to play — \(row.why)") { rig.player.status == .playing }
            XCTAssertEqual(rig.engine.resumeCount, 1, row.why)
            XCTAssertEqual(rig.announcer.calls.count, row.note ? 1 : 0, row.why)
            if !row.note { XCTAssertFalse(rig.player.showsJumpNote, row.why) }
        }
    }

    func test_jump_fromMidPart_pausesTheEngineFirst_andItsOwnPauseIsNotAUserPause() async throws {
        let (rig, _) = try await playingRig()
        XCTAssertTrue(rig.engine.engineIsPlaying)

        rig.player.handle(.requestNext)

        await waitUntil("the chime") { rig.cue.isPlaying }
        XCTAssertEqual(rig.engine.pauseCount, 1, "step 1: the audio of the part that was playing pauses")
        XCTAssertEqual(rig.player.status, .jumping, "the run's own pause is not the listener's Pause")
        XCTAssertFalse(rig.player.heldAtJump)
        rig.cue.finish()
        await waitUntil("the announcement") { rig.announcer.isSpeaking }
        rig.announcer.release()
        await waitUntil("part 2 to play") { rig.player.status == .playing }
        XCTAssertEqual(rig.engine.resumeCount, 1)
    }

    func test_reachedEnd_ofTheLastPart_marksItDone_thenEndsTheSession_withTheResumeRule() async throws {
        let rows: [(listenerPlaying: Bool, resumes: Int, why: String)] = [
            (true, 1, "the listener was playing: the episode comes back playing"),
            (false, 0, "the listener was paused: it stays paused and unloaded"),
        ]
        for row in rows {
            let (rig, run) = try await playingRig(
                settings: UltraRunSettings(jumpNote: false, jumpSound: false, nextLeavesTopic: false),
                listenerPlaying: row.listenerPlaying)
            endPart(0, of: rig, run: run)
            await waitUntil("part 2 to play — \(row.why)") { rig.engine.loaded.count == 2 && rig.player.status == .playing }

            endPart(1, of: rig, run: run)
            XCTAssertEqual(rig.engine.endCount, 0, "nothing ends synchronously inside the engine's tick callback")
            XCTAssertTrue(rig.finished.isEmpty, "the done mark waits for the deferred reaction too")

            await waitUntil("the session to end — \(row.why)") { rig.engine.endCount == 1 }
            XCTAssertEqual(rig.finished, [run], row.why)
            XCTAssertEqual(rig.resumeListenerCount, row.resumes, row.why)
            XCTAssertEqual(rig.trace.lines.suffix(row.resumes == 1 ? 3 : 2),
                           row.resumes == 1 ? ["finished", "end", "resumeListener"] : ["finished", "end"], row.why)
            XCTAssertEqual(rig.player.status, .idle)
            XCTAssertNil(rig.player.run)
        }
    }

    func test_reachedEnd_ofAMoment_isTheLastPart() async throws {
        let rig = Rig()
        let run = try momentRun()
        rig.player.play(run, source: source)
        await waitUntil("the moment to play") { rig.player.status == .playing }
        XCTAssertEqual(rig.engine.loaded.first?.item.id, "ultra-moment:m1#1")

        endPart(0, of: rig, run: run)
        await waitUntil("the session to end") { rig.engine.endCount == 1 }

        XCTAssertEqual(rig.finished, [run])
        XCTAssertEqual(rig.cue.playCount, 0)
        XCTAssertEqual(rig.engine.loaded.count, 1)
    }

    // MARK: - The resume rule reads the listener's intent

    /// The rule asks whether the listener MEANT to be playing, not whether the engine was sounding: an episode that is
    /// buffering (or between stream-recovery retries) has `isPlaying` false and the intent true, and a topic started then
    /// must still hand it back playing. Every way a run ends applies the rule.
    func test_aListenerEpisodeThatWasBufferingNotSounding_resumesWhenTheRunEnds_whicheverWayItEnds() async throws {
        enum End: String, CaseIterable { case stop, lastPartEnds, failure }
        for end in End.allCases {
            let rig = Rig(listenerPlaying: false)
            rig.engine.stalledButIntending = true
            let run = try momentRun()
            rig.player.play(run, source: source)
            await waitUntil("the moment to play — \(end.rawValue)") { rig.player.status == .playing }

            switch end {
            case .stop: rig.player.stop()
            case .lastPartEnds: endPart(0, of: rig, run: run)
            case .failure: rig.player.handle(.failed(itemId: run.partItemId(0)))
            }
            await waitUntil("the session to end — \(end.rawValue)") { rig.engine.endCount == 1 }
            XCTAssertEqual(rig.resumeListenerCount, 1, "[\(end.rawValue)] the listener meant to play, so the episode comes back playing")
        }
    }

    /// The other side of the same read: an episode that neither sounded nor meant to (the listener paused it) stays paused.
    func test_aListenerEpisodeThatWasPaused_staysPaused_whenTheRunEnds() async throws {
        let rig = Rig(listenerPlaying: false)
        rig.player.play(try momentRun(), source: source)
        await waitUntil("the moment to play") { rig.player.status == .playing }
        rig.player.stop()
        XCTAssertEqual(rig.engine.endCount, 1)
        XCTAssertEqual(rig.resumeListenerCount, 0)
    }

    func test_reachedEnd_forAStaleId_isIgnored() async throws {
        let (rig, run) = try await playingRig()
        let before = rig.trace.lines
        let stale = [run.partItemId(1), "ultra-topic:other#1", "playback-segment:x", "listener-episode", ""]

        for id in stale { rig.player.handle(.reachedEnd(itemId: id)) }
        await settle()

        XCTAssertEqual(rig.trace.lines, before, "a report for a part that is not the current one changes nothing")
        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertEqual(rig.player.partIndex, 0)
    }

    func test_reachedEnd_reportedTwiceForOnePart_jumpsOnce() async throws {
        let (rig, run) = try await playingRig(parts: [Self.partOne, Self.partTwo, Self.partThree])
        endPart(0, of: rig, run: run)
        rig.player.handle(.reachedEnd(itemId: run.partItemId(0)))

        await waitUntil("the chime") { rig.cue.isPlaying }
        await settle()

        XCTAssertEqual(rig.engine.loaded.map(\.item.id), [Self.one, Self.two], "part 3 is not loaded by a repeated report")
        XCTAssertEqual(rig.player.partIndex, 1)
    }

    func test_aQueuedReaction_isDroppedWhenAnotherRunStartsBeforeItRuns() async throws {
        let (rig, run) = try await playingRig()
        let other = try topicRun(id: "ultra-topic:t2")
        endPart(0, of: rig, run: run)                    // schedules the jump from part 1 of the old run

        rig.player.play(other, source: source)           // before that reaction runs

        await waitUntil("the other run to play") { rig.player.status == .playing && rig.player.run == other }
        await settle()
        XCTAssertEqual(rig.player.partIndex, 0, "the old run's jump must not move the new run on")
        XCTAssertEqual(rig.cue.playCount, 0)
        XCTAssertEqual(rig.engine.loaded.map(\.item.id), [Self.one, "ultra-topic:t2#1"])
    }

    // MARK: - Next

    func test_requestNext_inPartMode_midPart_makesTheJumpWithTheCue() async throws {
        let (rig, _) = try await playingRig()

        rig.player.handle(.requestNext)

        await waitUntil("the chime") { rig.cue.isPlaying }
        XCTAssertEqual(rig.player.status, .jumping)
        XCTAssertEqual(rig.engine.loaded.last?.item.id, Self.two)
        XCTAssertEqual(rig.engine.loaded.last?.autoPlay, false)
        XCTAssertEqual(rig.engine.endCount, 0)
    }

    func test_requestNext_duringTheJump_cutsTheCueAndPlaysTheNextPartNow() async throws {
        let (rig, run) = try await playingRig()
        endPart(0, of: rig, run: run)
        await waitUntil("the chime") { rig.cue.isPlaying }

        rig.player.handle(.requestNext)

        await waitUntil("part 2 to play") { rig.player.status == .playing }
        XCTAssertEqual(rig.cue.stopCount, 1)
        XCTAssertEqual(rig.engine.resumeCount, 1)
        XCTAssertTrue(rig.announcer.calls.isEmpty, "the announcement wait is skipped")
        XCTAssertFalse(rig.player.showsJumpNote)
    }

    func test_requestNext_duringTheAnnouncement_endsTheWaitAndPlaysNow() async throws {
        let (rig, _) = try await rigJumpingInTheAnnouncement()

        rig.player.handle(.requestNext)

        await waitUntil("part 2 to play") { rig.player.status == .playing }
        XCTAssertEqual(rig.announcer.cancelledCount, 1, "the wait is cancelled, not run out")
        XCTAssertEqual(rig.engine.resumeCount, 1)
    }

    func test_requestNext_whereItLeavesTheTopic_stopsWithoutTheDoneMark() async throws {
        let leaves = UltraRunSettings(jumpNote: true, jumpSound: true, nextLeavesTopic: true)
        let rows: [(settings: UltraRunSettings, parts: [UltraPart], why: String)] = [
            (leaves, [Self.partOne, Self.partTwo], "item mode, mid-part"),
            (UltraRunSettings(jumpNote: true, jumpSound: true, nextLeavesTopic: false), [Self.partOne],
             "part mode on the last (only) part"),
        ]
        for row in rows {
            let (rig, _) = try await playingRig(settings: row.settings, parts: row.parts)

            rig.player.handle(.requestNext)

            await waitUntil("the session to end — \(row.why)") { rig.engine.endCount == 1 }
            XCTAssertTrue(rig.finished.isEmpty, "Next does not mark the topic done: \(row.why)")
            XCTAssertEqual(rig.player.status, .idle, row.why)
            XCTAssertEqual(rig.engine.loaded.count, 1, row.why)
            XCTAssertEqual(rig.cue.playCount, 0, row.why)
            XCTAssertEqual(rig.resumeListenerCount, 1, "the resume rule applies: \(row.why)")
        }
    }

    func test_requestNext_inPartMode_onTheLastPartAfterAJump_stopsWithoutTheDoneMark() async throws {
        let (rig, run) = try await playingRig(settings: UltraRunSettings(jumpNote: false, jumpSound: false,
                                                                         nextLeavesTopic: false))
        endPart(0, of: rig, run: run)
        await waitUntil("part 2 to play") { rig.engine.loaded.count == 2 && rig.player.status == .playing }

        rig.player.handle(.requestNext)

        await waitUntil("the session to end") { rig.engine.endCount == 1 }
        XCTAssertTrue(rig.finished.isEmpty)
    }

    // MARK: - A speed picked during a topic (A5)

    func test_aRunsFirstLoad_andANewRunsFirstLoad_resolveTheSpeed() async throws {
        let (rig, _) = try await playingRig()
        XCTAssertEqual(rig.engine.keptRates, [false], "the run's first load resolves its show's speed")

        rig.player.play(try momentRun(), source: source)
        await waitUntil("the new run's part to play") { rig.engine.keptRates.count == 2 && rig.player.status == .playing }

        XCTAssertEqual(rig.engine.keptRates.last, false, "a new run resolves its own show's speed")
    }

    /// Every load after a run's first keeps the engine's rate: the listener's pick survives the part jumps, a cross-part
    /// scrub, Previous during the jump and a reload after a Pause held the jump.
    func test_everyLaterPartLoadOfARun_keepsTheRate_table() async throws {
        let noJumpExtras = UltraRunSettings(jumpNote: false, jumpSound: false, nextLeavesTopic: false)
        /// `loadsBefore` is what the rig has loaded when the row acts: the run's first load, plus (for a row that starts
        /// inside the chime) the jump's own paused load of part 2. `partAfter` is nil where the row does not move the part.
        let rows: [(name: String, build: () async throws -> (Rig, UltraRun), loadsBefore: Int,
                    act: (Rig, UltraRun) -> Void, partAfter: Int?)] = [
            ("the jump", { try await self.playingRig(settings: noJumpExtras) }, 1,
             { rig, run in self.endPart(0, of: rig, run: run) }, 1),
            // Part 1 is 447 s, so joined 460 is in part 2 at 6033.
            ("a scrub into the other part", { try await self.playingRig() }, 1,
             { rig, _ in rig.player.seek(toJoined: 460) }, 1),
            ("Previous during the jump", { try await self.rigJumpingInTheCue() }, 2,
             { rig, _ in rig.player.handle(.requestPrevious) }, 0),
            ("Play on a run a Pause held at the jump", { try await self.rigJumpingInTheCue() }, 2,
             { rig, _ in
                 rig.player.pause()
                 XCTAssertTrue(rig.player.heldAtJump, "scaffolding: the Pause held the run at the jump")
                 rig.player.resume()
             }, nil),
        ]
        for row in rows {
            let (rig, run) = try await row.build()
            let before = rig.engine.keptRates.count
            XCTAssertEqual(before, row.loadsBefore, "\(row.name), scaffolding: the loads made before the act")

            row.act(rig, run)
            // The jump sets `.playing` before it awaits its load, so the count is the proof the load was asked for.
            await waitUntil("\(row.name): a part load") { rig.player.status == .playing && rig.engine.keptRates.count > before }
            await settle()

            XCTAssertEqual(Array(rig.engine.keptRates.dropFirst(before)), [true],
                           "\(row.name): exactly one new load, and it kept the rate")
            if let part = row.partAfter { XCTAssertEqual(rig.player.partIndex, part, row.name) }
        }
    }

    // MARK: - Previous

    func test_requestPrevious_midPart_restartsThePart() async throws {
        let (rig, run) = try await playingRig(settings: UltraRunSettings(jumpNote: false, jumpSound: false,
                                                                         nextLeavesTopic: false))
        rig.player.handle(.requestPrevious)
        await waitUntil("the restart") { rig.engine.seeks == [754] }

        endPart(0, of: rig, run: run)
        await waitUntil("part 2 to play") { rig.engine.loaded.count == 2 && rig.player.status == .playing }
        rig.player.handle(.requestPrevious)
        await waitUntil("the second restart") { rig.engine.seeks == [754, 6020] }
        XCTAssertEqual(rig.player.partIndex, 1, "Previous restarts the stretch; it does not go back a part")
        XCTAssertEqual(rig.engine.endCount, 0)
    }

    func test_requestPrevious_duringTheJump_cancelsItAndReloadsThePartThatEnded() async throws {
        let (rig, run) = try await rigJumpingInTheCue()

        rig.player.handle(.requestPrevious)

        await waitUntil("part 1 to play again") { rig.player.status == .playing }
        XCTAssertEqual(rig.cue.stopCount, 1)
        XCTAssertEqual(rig.engine.loaded.last?.item.id, run.partItemId(0))
        XCTAssertEqual(rig.engine.loaded.last?.item.positionSeconds, 754)
        XCTAssertEqual(rig.engine.loaded.last?.autoPlay, true)
        XCTAssertEqual(rig.player.partIndex, 0)
        XCTAssertEqual(rig.engine.resumeCount, 0)
        XCTAssertTrue(rig.announcer.calls.isEmpty, "the jump was cancelled before its announcement")
    }

    // MARK: - Pause and Play around the jump

    func test_pause_duringTheJump_holdsTheRunAtTheNextPart_andPlayReloadsItAtItsStart() async throws {
        let (rig, run) = try await rigJumpingInTheCue()

        rig.player.handle(.paused)

        XCTAssertEqual(rig.player.status, .paused)
        XCTAssertTrue(rig.player.heldAtJump)
        XCTAssertEqual(rig.cue.stopCount, 1)
        XCTAssertFalse(rig.player.showsJumpNote)

        rig.cue.finish()
        await settle()
        XCTAssertEqual(rig.engine.resumeCount, 0, "the jump never goes on after the listener paused")
        XCTAssertTrue(rig.announcer.calls.isEmpty)
        XCTAssertEqual(rig.player.status, .paused)

        XCTAssertTrue(rig.player.interceptPlay(), "the run takes the press")
        XCTAssertEqual(rig.player.status, .loading)
        await waitUntil("part 2 to play") { rig.player.status == .playing }
        XCTAssertEqual(rig.engine.loaded.last?.item.id, run.partItemId(1))
        XCTAssertEqual(rig.engine.loaded.last?.item.positionSeconds, 6020, "at the part's start, not at the old part's end")
        XCTAssertEqual(rig.engine.loaded.last?.autoPlay, true)
        XCTAssertFalse(rig.player.heldAtJump)
    }

    func test_pause_duringTheAnnouncement_cancelsTheWait_andFreesTheReactionsBehindIt() async throws {
        let (rig, run) = try await rigJumpingInTheAnnouncement()

        rig.player.handle(.paused)
        XCTAssertTrue(rig.player.interceptPlay())

        await waitUntil("part 2 to play") { rig.player.status == .playing }
        XCTAssertEqual(rig.announcer.cancelledCount, 1, "the announcement wait is cancelled, so the chained reload is not blocked behind it")
        XCTAssertEqual(rig.engine.loaded.last?.item.id, run.partItemId(1))
        XCTAssertEqual(rig.engine.resumeCount, 0)
    }

    func test_resume_whenHeldAtTheJump_reloadsThePartLikePlay() async throws {
        let (rig, run) = try await rigJumpingInTheCue()
        rig.player.handle(.paused)

        rig.player.resume()

        await waitUntil("part 2 to play") { rig.player.status == .playing }
        XCTAssertEqual(rig.engine.loaded.last?.item.id, run.partItemId(1))
        XCTAssertEqual(rig.engine.loaded.last?.item.positionSeconds, 6020)
        XCTAssertEqual(rig.engine.resumeCount, 0, "the engine's own resume would play from the old part's end")
    }

    /// A Pause during the jump invalidated the engine's load, so a seek on it is lost and `resume()` would reload the part at its
    /// start. A skip, an in-app scrub or a lock-screen scrub (`seekDecision`, a file second) while held reloads the part paused at
    /// the target instead, which clears the hold, and Play then resumes it from there. Part 2 begins at joined 447, so joined 462 is
    /// 15 s into it: 6035.
    func test_aSkip_whileHeldAtTheJump_isWhereResumeLands() async throws {
        let rows: [(move: String, act: (Rig) -> Void)] = [
            ("a skip of 15 s", { rig in rig.player.skip(by: 15) }),
            ("a scrub to joined 462", { rig in rig.player.seek(toJoined: 462) }),
            ("a lock-screen scrub to file 6035", { rig in
                XCTAssertEqual(rig.player.seekDecision(forFileTarget: 6035), .handled,
                               "a lock-screen scrub: the run loads the part itself, and the host seeks nothing")
            }),
        ]
        for row in rows {
            let (rig, run) = try await rigJumpingInTheCue()
            rig.player.pause()
            XCTAssertEqual(rig.player.status, .paused, "\(row.move), scaffolding: the Pause holds the run")
            XCTAssertTrue(rig.player.heldAtJump, "\(row.move), scaffolding: the Pause held the run at the jump")

            row.act(rig)
            await settle()

            XCTAssertFalse(rig.player.heldAtJump, "\(row.move): the skip clears the hold, so Play does not reload the part at its start")
            XCTAssertTrue(rig.engine.seeks.isEmpty, "\(row.move): no seek on the item the Pause invalidated")
            XCTAssertEqual(rig.engine.loaded.last?.item.id, run.partItemId(1), row.move)
            XCTAssertEqual(rig.engine.loaded.last?.item.positionSeconds, 6035, "\(row.move): part 2 is loaded at the target")
            XCTAssertEqual(rig.engine.loaded.last?.autoPlay, false, "\(row.move): the run is paused, so the load is")
            XCTAssertEqual(rig.player.status, .paused, row.move)

            rig.player.resume()
            await settle()

            XCTAssertEqual(rig.player.status, .playing, row.move)
            XCTAssertEqual(rig.engine.loaded.count, 3, "\(row.move): the part, the jump's paused load, the skip's: Play reloads nothing")
            XCTAssertEqual(rig.engine.loaded.last?.item.positionSeconds, 6035, "\(row.move): Play resumes where the skip put it, not at the part's start")
            XCTAssertEqual(rig.engine.enginePosition, 6035, row.move)
            XCTAssertEqual(rig.engine.resumeCount, 1, "\(row.move): the engine's own resume plays the loaded part")
        }
    }

    /// An Up Next run's first part load holds an advance lease, because the screen is often locked and nothing plays. A skip in
    /// that load asks for the load again at the new place: the run is still loading, so the lease carries over to the new load and is
    /// given back once, when it settles, or when the run stops before it does. Part 1 begins at 754, so a skip of 15 s asks for 769.
    func test_aSkip_duringAnUpNextRunsFirstLoad_keepsTheLeaseUntilTheNewLoadSettles() async throws {
        let rows: [(why: String, stopsDuringTheNewLoad: Bool)] = [
            ("the new load settles", false),
            ("EDGE: the run stops while the new load is in flight", true),
        ]
        for row in rows {
            let rig = Rig()
            rig.engine.holdLoads = true
            rig.player.play(try topicRun(), source: source, origin: .upNext(rowId: "row-1"))
            await waitUntil("the first load to start — \(row.why)") { rig.engine.heldLoadCount == 1 }
            XCTAssertEqual(rig.leasesTaken, 1, "\(row.why), scaffolding: the first load of an Up Next run holds a lease")

            XCTAssertTrue(rig.player.skip(by: 15))

            XCTAssertEqual(rig.leasesReleased.withLock { $0 }, 0,
                           "\(row.why): the skip asks for the load again; the run is still loading, so the lease is kept")
            rig.engine.releaseLoads()
            rig.engine.holdLoads = row.stopsDuringTheNewLoad
            if row.stopsDuringTheNewLoad {
                await waitUntil("the new load to start — \(row.why)") { rig.engine.heldLoadCount == 1 }
                XCTAssertEqual(rig.leasesReleased.withLock { $0 }, 0, "\(row.why): the superseded load gives nothing back")
                rig.player.stop()
                XCTAssertEqual(rig.leasesReleased.withLock { $0 }, 1, "\(row.why): the stop gives the lease back")
                rig.engine.releaseLoads()
                await settle()
            } else {
                await waitUntil("the new load to play — \(row.why)") { rig.player.status == .playing }
                XCTAssertEqual(rig.engine.loaded.last?.item.positionSeconds, 769, row.why)
            }
            XCTAssertEqual(rig.leasesReleased.withLock { $0 }, 1, "\(row.why): the lease is given back exactly once")
            XCTAssertEqual(rig.leasesTaken, 1, "\(row.why): the new load takes no lease of its own")
        }
    }

    func test_pause_whileLoading_holdsTheRun_andANewLoadIsNotAdoptedAsPlaying() async throws {
        let rig = Rig()
        rig.engine.holdLoads = true
        let run = try topicRun()
        rig.player.play(run, source: source)
        await waitUntil("the load to start") { rig.engine.loaded.count == 1 }

        rig.player.handle(.paused)
        rig.engine.releaseLoads()
        await settle()

        XCTAssertEqual(rig.player.status, .paused, "a load that finishes after Pause must not turn the run into 'playing'")
        XCTAssertTrue(rig.player.heldAtJump, "Pause invalidated the load, so Play reloads the part")
        XCTAssertTrue(rig.player.interceptPlay())
        await waitUntil("part 1 to play") { rig.player.status == .playing }
        XCTAssertEqual(rig.engine.loaded.last?.item.id, run.partItemId(0))
        XCTAssertEqual(rig.engine.loaded.last?.autoPlay, true)
    }

    func test_interceptPlay_takesThePressOnlyAroundAHeldOrRunningJump() async throws {
        let (rig, _) = try await playingRig()
        XCTAssertFalse(rig.player.interceptPlay(), "while playing: not the run's press")
        rig.player.handle(.paused)
        XCTAssertEqual(rig.player.status, .paused)
        XCTAssertFalse(rig.player.interceptPlay(), "an ordinary pause resumes through the engine")
        XCTAssertEqual(rig.engine.loaded.count, 1)

        let idle = Rig()
        XCTAssertFalse(idle.player.interceptPlay(), "idle")

        let (jumping, run) = try await playingRig()
        endPart(0, of: jumping, run: run)
        await waitUntil("the chime") { jumping.cue.isPlaying }
        let before = jumping.trace.lines
        XCTAssertTrue(jumping.player.interceptPlay(), "during the jump the press is the run's: nothing extra")
        await settle()
        XCTAssertEqual(jumping.trace.lines, before)
        XCTAssertEqual(jumping.player.status, .jumping)
    }

    func test_pausedAndResumed_flipPlayingAndPaused() async throws {
        let (rig, _) = try await playingRig()

        rig.player.pause()
        XCTAssertEqual(rig.player.status, .paused)
        XCTAssertEqual(rig.engine.pauseCount, 1)
        XCTAssertFalse(rig.player.heldAtJump)

        rig.player.resume()
        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertEqual(rig.engine.resumeCount, 1)

        rig.player.handle(.paused)
        XCTAssertEqual(rig.player.status, .paused)
        rig.player.handle(.resumed)
        XCTAssertEqual(rig.player.status, .playing)
    }

    // MARK: - Abandoning a jump

    func test_everyWayOfAbandoningAJump_cutsTheCueOnce_neverPlaysAfterwards_andLeavesTheRunInItsOutcome() async throws {
        enum Phase: String { case chime, announcement }
        let other = try topicRun(id: "ultra-topic:t2")
        /// Where the run ends up after the late events a chime or an announcement could still send.
        struct Outcome {
            var status: UltraRunPlayer.Status
            var endCount: Int
            /// The engine's loads in all: the two the jump made (part 1, then part 2 paused), plus any reload.
            var loads: Int
            var lastLoad: (id: String, autoPlay: Bool, position: Int?)
            var finished: Int
            var resumedListener: Int
            var hasRun: Bool
        }
        let jumpsLoad = (id: Self.two, autoPlay: false, position: Int?.none)
        let rows: [(name: String, act: (Rig) -> Void, outcome: Outcome)] = [
            ("stop()", { $0.player.stop() },
             Outcome(status: .idle, endCount: 1, loads: 2, lastLoad: jumpsLoad, finished: 0, resumedListener: 1, hasRun: false)),
            ("a failed report for the part being jumped to", { $0.player.handle(.failed(itemId: Self.two)) },
             Outcome(status: .failed, endCount: 1, loads: 2, lastLoad: jumpsLoad, finished: 0, resumedListener: 1, hasRun: true)),
            (".sessionEnded", { $0.player.handle(.sessionEnded) },
             Outcome(status: .idle, endCount: 0, loads: 2, lastLoad: jumpsLoad, finished: 0, resumedListener: 0, hasRun: false)),
            ("the engine's .paused", { $0.player.handle(.paused) },
             Outcome(status: .paused, endCount: 0, loads: 2, lastLoad: jumpsLoad, finished: 0, resumedListener: 0, hasRun: true)),
            ("pause()", { $0.player.pause() },
             Outcome(status: .paused, endCount: 0, loads: 2, lastLoad: jumpsLoad, finished: 0, resumedListener: 0, hasRun: true)),
            ("Next where it leaves the topic", {
                $0.settings.nextLeavesTopic = true
                $0.player.handle(.requestNext)
            }, Outcome(status: .idle, endCount: 1, loads: 2, lastLoad: jumpsLoad, finished: 0, resumedListener: 1, hasRun: false)),
            ("Previous", { $0.player.handle(.requestPrevious) },
             Outcome(status: .playing, endCount: 0, loads: 3, lastLoad: (Self.one, true, 754), finished: 0, resumedListener: 0, hasRun: true)),
            ("scrubbing the joined time line", { $0.player.seek(toJoined: 10) },
             Outcome(status: .playing, endCount: 0, loads: 3, lastLoad: (Self.one, true, 764), finished: 0, resumedListener: 0, hasRun: true)),
            ("playing another run", { [source = self.source] in $0.player.play(other, source: source) },
             Outcome(status: .playing, endCount: 0, loads: 3, lastLoad: ("ultra-topic:t2#1", true, 754), finished: 0, resumedListener: 0, hasRun: true)),
            ("keepListening()", { _ = $0.player.keepListening() },
             Outcome(status: .idle, endCount: 1, loads: 2, lastLoad: jumpsLoad, finished: 1, resumedListener: 0, hasRun: false)),
        ]
        for phase in [Phase.chime, .announcement] {
            for row in rows {
                let why = "\(row.name), during the \(phase.rawValue)"
                let made: (Rig, UltraRun)
                switch phase {
                case .chime: made = try await rigJumpingInTheCue()
                case .announcement: made = try await rigJumpingInTheAnnouncement()
                }
                let rig = made.0

                row.act(rig)
                await settle()
                // The late events an engine could still send must not revive the jump.
                rig.cue.finish()
                rig.announcer.release()
                await settle()

                XCTAssertEqual(rig.cue.stopCount, phase == .chime ? 1 : 0,
                               "the chime is cut exactly once, and only if it was playing: \(why)")
                XCTAssertEqual(rig.engine.resumeCount, 0, "the jump never resumes the engine afterwards: \(why)")
                if phase == .announcement {
                    XCTAssertEqual(rig.announcer.cancelledCount, 1, "the announcement wait is cancelled: \(why)")
                }
                XCTAssertFalse(rig.player.showsJumpNote, why)
                let outcome = row.outcome
                XCTAssertEqual(rig.player.status, outcome.status, "the run is not left jumping or loading: \(why)")
                XCTAssertEqual(rig.engine.endCount, outcome.endCount, "the session: \(why)")
                XCTAssertEqual(rig.engine.loaded.count, outcome.loads, "the loads: \(why)")
                XCTAssertEqual(rig.engine.loaded.last?.item.id, outcome.lastLoad.id, why)
                XCTAssertEqual(rig.engine.loaded.last?.autoPlay, outcome.lastLoad.autoPlay, why)
                if let position = outcome.lastLoad.position {
                    XCTAssertEqual(rig.engine.loaded.last?.item.positionSeconds, position, why)
                }
                XCTAssertEqual(rig.finished.count, outcome.finished, "the done mark: \(why)")
                XCTAssertEqual(rig.resumeListenerCount, outcome.resumedListener, "the resume rule: \(why)")
                XCTAssertEqual(rig.player.run != nil, outcome.hasRun, why)
            }
        }
    }

    // MARK: - Seeks inside a run

    func test_seekDecision_clampsAtThePartsEdges() async throws {
        let (rig, _) = try await playingRig()
        let rows: [(target: TimeInterval, expected: UltraRunPlayer.SeekDecision?, why: String)] = [
            (0, .seek(754), "before the start lands on the start"),
            (753.9, .seek(754), "just before the start"),
            (754, .seek(754), "the start itself"),
            (900, .seek(900), "inside"),
            (1200.9, .seek(1200.9), "just inside the end"),
            (1201, .endOfPart, "at the end"),
            (4000, .endOfPart, "past the end"),
            (.nan, .seek(754), "not a number lands on the start"),
        ]
        for row in rows {
            XCTAssertEqual(rig.player.seekDecision(forFileTarget: row.target), row.expected, row.why)
        }

        rig.engine.currentItemId = "listener-episode"
        XCTAssertNil(rig.player.seekDecision(forFileTarget: 900), "the run does not own the current item")
        XCTAssertNil(Rig().player.seekDecision(forFileTarget: 900), "idle")
    }

    func test_handleEndOfPart_isTheSamePathAsReachedEnd() async throws {
        let (rig, _) = try await playingRig()

        rig.player.handleEndOfPart()
        XCTAssertEqual(rig.engine.loaded.count, 1, "deferred like every reaction that loads")

        await waitUntil("the chime") { rig.cue.isPlaying }
        XCTAssertEqual(rig.player.status, .jumping)
        XCTAssertEqual(rig.engine.loaded.last?.item.id, Self.two)
        rig.player.handleEndOfPart()
        await settle()
        XCTAssertEqual(rig.engine.loaded.count, 2, "a seek past the end while jumping does not jump again")
    }

    func test_seekToJoined_withinThePart_seeksInPlace_andAcrossAPart_loadsTheOtherPart_withNoCue() async throws {
        let (rig, run) = try await playingRig()

        rig.player.seek(toJoined: 100)
        XCTAssertEqual(rig.engine.seeks, [854], "joined 100 s is 100 s into part 1")
        XCTAssertEqual(rig.engine.loaded.count, 1)

        rig.player.seek(toJoined: 447)
        await waitUntil("part 2 to load") { rig.engine.loaded.count == 2 }
        XCTAssertEqual(rig.engine.loaded.last?.item.id, run.partItemId(1))
        XCTAssertEqual(rig.engine.loaded.last?.item.positionSeconds, 6020, "a boundary lands on the next part's start")
        XCTAssertEqual(rig.engine.loaded.last?.autoPlay, true)
        XCTAssertEqual(rig.player.partIndex, 1)
        await waitUntil("part 2 to play") { rig.player.status == .playing }
        XCTAssertEqual(rig.cue.playCount, 0, "scrubbing is not a jump")
        XCTAssertTrue(rig.announcer.calls.isEmpty)

        rig.player.seek(toJoined: 460)
        await waitUntil("a seek in part 2") { rig.engine.seeks.last == 6033 }
        rig.player.seek(toJoined: 10)
        await waitUntil("part 1 to load") { rig.engine.loaded.count == 3 }
        XCTAssertEqual(rig.engine.loaded.last?.item.id, run.partItemId(0))
        XCTAssertEqual(rig.engine.loaded.last?.item.positionSeconds, 764)
    }

    func test_seekToJoined_whilePaused_loadsPaused() async throws {
        let (rig, _) = try await playingRig()
        rig.player.pause()

        rig.player.seek(toJoined: 447)

        await waitUntil("part 2 to load") { rig.engine.loaded.count == 2 }
        XCTAssertEqual(rig.engine.loaded.last?.autoPlay, false)
        await settle()
        XCTAssertEqual(rig.player.status, .paused)
        XCTAssertEqual(rig.engine.resumeCount, 0)
    }

    /// A paused run scrubbed into another part loads that part paused. A Play that lands before the load does reaches
    /// the engine (`resume()` here, `PlayerManager.play()` in the app), which raises `.resumed`; the load then honours
    /// it and audio plays. The status the load settles on must say so: `.paused` while audio plays shows a Play button
    /// over sound.
    func test_aResumeThatArrivesWhileAPausedScrubLoads_isHonouredWhenTheLoadSettles() async throws {
        let (rig, run) = try await playingRig()
        rig.player.pause()
        XCTAssertEqual(rig.player.status, .paused)
        rig.engine.holdLoads = true
        rig.player.seek(toJoined: 447)
        await waitUntil("the paused load of part 2 to start") { rig.engine.heldLoadCount == 1 }
        XCTAssertEqual(rig.engine.loaded.last?.item.id, run.partItemId(1))
        XCTAssertEqual(rig.engine.loaded.last?.autoPlay, false)
        XCTAssertEqual(rig.player.status, .paused, "nothing has asked for sound yet")

        rig.player.resume()
        XCTAssertEqual(rig.player.status, .playing, "the engine echoed .resumed")

        rig.engine.releaseLoads()
        await settle()
        XCTAssertEqual(rig.player.status, .playing, "the load settled over the resume it was asked to honour")
        XCTAssertEqual(rig.engine.endCount, 0)
    }

    /// The same load with no resume stays paused, and a resume that belongs to an EARLIER load is not carried over to
    /// the next one.
    func test_aResumeDuringOneLoad_doesNotCarryToTheNextPausedLoad() async throws {
        let (rig, _) = try await playingRig()
        rig.player.pause()
        rig.engine.holdLoads = true
        rig.player.seek(toJoined: 447)
        await waitUntil("the first paused load to start") { rig.engine.heldLoadCount == 1 }
        rig.player.resume()
        rig.engine.releaseLoads()
        await settle()
        XCTAssertEqual(rig.player.status, .playing)

        rig.player.pause()
        XCTAssertEqual(rig.player.status, .paused)
        rig.engine.holdLoads = true
        rig.player.seek(toJoined: 10)
        await waitUntil("the second paused load to start") { rig.engine.heldLoadCount == 1 }
        rig.engine.releaseLoads()
        await settle()

        XCTAssertEqual(rig.player.status, .paused, "no Play arrived during this load")
    }

    // MARK: - Skip on the joined time line (C2)

    // Part 1 is [754, 1201) = 447 s and part 2 is [6020, 6262) = 242 s, so the joined line is 689 s long and part 2 begins at
    // joined 447. A skip is the seek bar's move: elapsed on that line plus the distance, no chime, no note.

    func test_skip_forwardAcrossAPartBoundary_landsAtTheMatchingOffset_withNoCueOrNote() async throws {
        let (rig, _) = try await playingRig()
        rig.engine.enginePosition = 1191   // joined 437

        XCTAssertTrue(rig.player.skip(by: 30), "the run took the skip")

        await waitUntil("part 2 to load") { rig.engine.loaded.count == 2 }
        XCTAssertEqual(rig.engine.loaded.last?.item.positionSeconds, 6040, "joined 467 is 20 s into part 2")
        XCTAssertEqual(rig.engine.loaded.last?.autoPlay, true)
        XCTAssertEqual(rig.player.partIndex, 1)
        await waitUntil("part 2 to play") { rig.player.status == .playing }
        XCTAssertEqual(rig.cue.playCount, 0, "a skip is not a jump")
        XCTAssertTrue(rig.announcer.calls.isEmpty)
        XCTAssertFalse(rig.player.showsJumpNote)
    }

    func test_skip_backAcrossAPartBoundary_landsInThePreviousPart() async throws {
        let (rig, run) = try await playingRig()
        rig.player.seek(toJoined: 447)
        await waitUntil("part 2 to play") { rig.engine.loaded.count == 2 && rig.player.status == .playing }
        rig.engine.enginePosition = 6030   // joined 457

        XCTAssertTrue(rig.player.skip(by: -15))

        await waitUntil("part 1 to load") { rig.engine.loaded.count == 3 }
        XCTAssertEqual(rig.engine.loaded.last?.item.id, run.partItemId(0))
        XCTAssertEqual(rig.engine.loaded.last?.item.positionSeconds, 1196, "joined 442 is 442 s into part 1")
        XCTAssertEqual(rig.player.partIndex, 0)
        await waitUntil("part 1 to play") { rig.player.status == .playing }
        XCTAssertEqual(rig.cue.playCount, 0)
    }

    func test_skip_backPastTheClipsStart_clampsAtItsStart() async throws {
        let (rig, _) = try await playingRig()
        rig.engine.enginePosition = 760   // joined 6

        XCTAssertTrue(rig.player.skip(by: -15))

        XCTAssertEqual(rig.engine.seeks.last, 754, "the clip's start, never before it")
        XCTAssertEqual(rig.engine.loaded.count, 1, "inside the part: a seek, not a load")
        XCTAssertEqual(rig.player.partIndex, 0)
    }

    /// Skipping back past the clip's start from part two lands on part one's start.
    func test_skip_backPastTheClipsStart_fromPartTwo_landsOnPartOnesStart() async throws {
        let (rig, run) = try await playingRig(parts: [UltraPart(startSec: 754, endSec: 764), Self.partTwo])
        rig.player.seek(toJoined: 10)   // part 1 is 10 s long: this is part 2's start
        await waitUntil("part 2 to play") { rig.engine.loaded.count == 2 && rig.player.status == .playing }
        rig.engine.enginePosition = 6022   // joined 12

        XCTAssertTrue(rig.player.skip(by: -15))

        await waitUntil("part 1 to load") { rig.engine.loaded.count == 3 }
        XCTAssertEqual(rig.engine.loaded.last?.item.id, run.partItemId(0), "joined 0 is part 1's start, not part 2")
        XCTAssertEqual(rig.engine.loaded.last?.item.positionSeconds, 754)
        XCTAssertEqual(rig.player.partIndex, 0)
    }

    func test_skip_whilePaused_staysPaused_acrossParts() async throws {
        let (rig, _) = try await playingRig()
        rig.player.pause()
        XCTAssertEqual(rig.player.status, .paused)
        rig.engine.enginePosition = 1191

        XCTAssertTrue(rig.player.skip(by: 30))

        await waitUntil("part 2 to load") { rig.engine.loaded.count == 2 }
        XCTAssertEqual(rig.engine.loaded.last?.autoPlay, false)
        await settle()
        XCTAssertEqual(rig.player.status, .paused)
        XCTAssertEqual(rig.engine.resumeCount, 0)
    }

    func test_skip_pastTheClipsEnd_isTheDoneEnd_table() async throws {
        let rows: [(origin: String, isUpNext: Bool)] = [("an Up Next run", true), ("a screen run", false)]
        for row in rows {
            let (rig, _) = try await row.isUpNext ? upNextRig(parts: [Self.partOne, Self.partTwo]) : playingRig()
            rig.engine.enginePosition = 1191   // joined 437: +300 is past 689

            XCTAssertTrue(rig.player.skip(by: 300), row.origin)

            await waitUntil("\(row.origin): the done mark") { rig.finished.count == 1 }
            if row.isUpNext {
                await waitUntil("\(row.origin): the end report") { rig.upNextEnds.count == 1 }
                XCTAssertEqual(rig.upNextEnds.map(\.outcome), [.done], row.origin)
                XCTAssertEqual(rig.engine.endCount, 0, "\(row.origin): the session stays open for the driver's next item")
            } else {
                await waitUntil("\(row.origin): the session to end") { rig.engine.endCount == 1 }
                XCTAssertTrue(rig.upNextEnds.isEmpty, row.origin)
            }
            await settle()
            XCTAssertEqual(rig.finished.count, 1, "\(row.origin): one done mark")
            XCTAssertEqual(rig.engine.loaded.count, 1, "\(row.origin): no part load follows")
            XCTAssertEqual(rig.player.status, .idle, row.origin)
        }
    }

    func test_skip_duringTheJump_cutsTheCue_andLandsFromTheBoundary() async throws {
        let (rig, run) = try await rigJumpingInTheCue()

        XCTAssertTrue(rig.player.skip(by: 15))

        XCTAssertEqual(rig.cue.stopCount, 1, "the chime is cut, as the seek bar cuts it")
        XCTAssertFalse(rig.player.showsJumpNote)
        await waitUntil("part 2 to load again") { rig.engine.loaded.count == 3 }
        XCTAssertEqual(rig.engine.loaded.last?.item.id, run.partItemId(1))
        XCTAssertEqual(rig.engine.loaded.last?.item.positionSeconds, 6035, "the boundary (joined 447) plus 15 s")
        XCTAssertEqual(rig.engine.loaded.last?.autoPlay, true)
        await waitUntil("part 2 to play") { rig.player.status == .playing }
        XCTAssertTrue(rig.announcer.calls.isEmpty, "no \"Later in the episode\" over a skip")
    }

    /// The second press builds on where the first one is going, not on the engine's stale position. It asks for the
    /// part again at that place instead of seeking: the engine's player still holds the outgoing item until the first load lands, so
    /// a seek there is lost (`UltraRunIsolationTests.test_aSecondSkip_whileThePartsURLResolves_buildsOnTheFirstsTarget`, the real engine).
    func test_skip_twiceBeforeTheFirstLands_buildsOnTheFirstsTarget() async throws {
        let (rig, _) = try await playingRig()
        rig.engine.enginePosition = 1191   // joined 437
        rig.engine.holdLoads = true

        XCTAssertTrue(rig.player.skip(by: 30))   // part 2 at 6040
        await waitUntil("part 2's load to start") { rig.engine.heldLoadCount == 1 }
        XCTAssertEqual(rig.engine.loaded.last?.item.positionSeconds, 6040)

        XCTAssertTrue(rig.player.skip(by: 15))

        XCTAssertTrue(rig.engine.seeks.isEmpty, "the engine has not inserted part 2 yet: a seek would land on the outgoing item")
        rig.engine.releaseLoads()
        await waitUntil("part 2 to settle") { rig.player.status != .loading }
        await settle()
        XCTAssertEqual(rig.engine.loaded.suffix(2).map(\.item.positionSeconds), [6040, 6055],
                       "joined 467 + 15 = 482 is 35 s into part 2, not the stale 1191 + 15: the second load is where the two presses add up")
        XCTAssertEqual(rig.player.status, .playing, "the second load landed where it was asked to")
        XCTAssertEqual(rig.engine.endCount, 0)
    }

    func test_skip_isNotTaken_whenNoRunOwnsTheItem() async throws {
        let idle = Rig()
        XCTAssertFalse(idle.player.skip(by: 15), "no run")
        XCTAssertTrue(idle.engine.seeks.isEmpty)
        XCTAssertTrue(idle.engine.loaded.isEmpty)

        let (rig, _) = try await playingRig()
        rig.engine.currentItemId = "another-episode"
        let loads = rig.engine.loaded.count

        XCTAssertFalse(rig.player.skip(by: 15), "the engine's item is not one of the run's parts")

        await settle()
        XCTAssertTrue(rig.engine.seeks.isEmpty)
        XCTAssertEqual(rig.engine.loaded.count, loads)
        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertEqual(rig.player.partIndex, 0)
    }

    // MARK: - A seek or a Pause while a load is unsettled

    private static let bothOff = UltraRunSettings(jumpNote: false, jumpSound: false, nextLeavesTopic: false)

    /// A rig whose jump has made step 4 — the engine was told to play — while its own paused load of part 2 is still
    /// held: the "ready or not" window.
    private func rigInTheReadyOrNotWindow() async throws -> (Rig, UltraRun) {
        let (rig, run) = try await playingRig(settings: Self.bothOff)
        rig.engine.holdLoads = true
        endPart(0, of: rig, run: run)
        await waitUntil("the engine to be told to play") { rig.engine.resumeCount == 1 }
        return (rig, run)
    }

    func test_seekDecision_duringTheJump_staysInsideThePartAboutToPlay() async throws {
        let (rig, _) = try await rigJumpingInTheCue()
        let targets: [TimeInterval] = [0, 6020, 6050, 6261, 6262, 9999, .nan]
        for target in targets {
            XCTAssertEqual(rig.player.seekDecision(forFileTarget: target), .seek(6020),
                           "a seek to \(target) cannot leave the part that is about to play")
        }

        rig.cue.finish()
        await waitUntil("the announcement") { rig.announcer.isSpeaking }
        rig.announcer.release()
        await waitUntil("part 2 to play") { rig.player.status == .playing }
        await settle()
        XCTAssertEqual(rig.player.status, .playing, "the jump lands where it was asked: a skip did not fail the run")
        XCTAssertEqual(rig.engine.endCount, 0)
    }

    func test_aSeekAcceptedWhileThePartLoads_isWhereTheLoadMayLand() async throws {
        let rows: [(seek: TimeInterval?, lands: TimeInterval, status: UltraRunPlayer.Status, why: String)] = [
            (784, 784, .playing, "the accepted seek won"),
            (784, 754, .playing, "the load's own start won"),
            (784, 2000, .failed, "neither: a bad landing"),
            (784, 787.5, .failed, "more than 3 s from both"),
            (nil, 784, .failed, "no seek was accepted, so 784 is only a bad landing"),
        ]
        for row in rows {
            let rig = Rig()
            rig.engine.holdLoads = true
            rig.player.play(try topicRun(), source: source)
            await waitUntil("the load to start — \(row.why)") { rig.engine.heldLoadCount == 1 }
            if let seek = row.seek {
                XCTAssertEqual(rig.player.seekDecision(forFileTarget: seek), .seek(seek), row.why)
            }
            rig.engine.landingPosition = row.lands
            rig.engine.releaseLoads()

            await waitUntil("a verdict — \(row.why)") { rig.player.status != .loading }
            XCTAssertEqual(rig.player.status, row.status, row.why)
        }
    }

    func test_scrubbingInThePartWhileItLoads_isWhereTheLoadMayLand() async throws {
        let rig = Rig()
        rig.engine.holdLoads = true
        rig.player.play(try topicRun(), source: source)
        await waitUntil("the load to start") { rig.engine.heldLoadCount == 1 }

        rig.player.seek(toJoined: 100)
        XCTAssertEqual(rig.engine.seeks, [854])
        rig.engine.landingPosition = 854
        rig.engine.releaseLoads()

        await waitUntil("a verdict") { rig.player.status != .loading }
        XCTAssertEqual(rig.player.status, .playing)
    }

    func test_jump_tellsTheEngineToPlay_beforeItsPausedLoadSettles() async throws {
        let (rig, _) = try await rigInTheReadyOrNotWindow()

        XCTAssertEqual(rig.engine.heldLoadCount, 1, "the paused load of part 2 is still unsettled when play is asked for")
        XCTAssertEqual(rig.player.status, .playing, "ready or not")
        XCTAssertEqual(rig.engine.loaded.last?.autoPlay, false)

        rig.engine.releaseLoads()
        await settle()
        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertEqual(rig.engine.resumeCount, 1, "once")
    }

    func test_aSeekInTheReadyOrNotWindow_isWhereTheLoadMayLand() async throws {
        let (rig, _) = try await rigInTheReadyOrNotWindow()

        XCTAssertEqual(rig.player.seekDecision(forFileTarget: 6050), .seek(6050), "playing: a seek inside the part is kept")
        rig.engine.landingPosition = 6050
        rig.engine.releaseLoads()

        await settle()
        XCTAssertEqual(rig.player.status, .playing, "a skip right after the jump did not fail the run")
        XCTAssertEqual(rig.engine.endCount, 0)
    }

    func test_pause_whileTheJumpsOwnLoadIsUnsettled_holdsTheRun_andPlayReloadsThePartAtItsStart() async throws {
        let (rig, run) = try await rigInTheReadyOrNotWindow()

        rig.player.handle(.paused)

        XCTAssertEqual(rig.player.status, .paused)
        XCTAssertTrue(rig.player.heldAtJump, "Pause invalidated the engine's load: there is nothing to resume")
        rig.engine.releaseLoads()
        await settle()
        XCTAssertEqual(rig.player.status, .paused, "a load that settles after Pause is not adopted as playing")
        XCTAssertTrue(rig.player.heldAtJump)

        XCTAssertTrue(rig.player.interceptPlay())
        await waitUntil("part 2 to play") { rig.player.status == .playing }
        XCTAssertEqual(rig.engine.loaded.last?.item.id, run.partItemId(1))
        XCTAssertEqual(rig.engine.loaded.last?.item.positionSeconds, 6020)
        XCTAssertEqual(rig.engine.loaded.last?.autoPlay, true)
        XCTAssertEqual(rig.engine.resumeCount, 1, "the run's own step-4 resume only")
    }

    func test_requestNext_beforeTheChimeStarts_skipsTheChime() async throws {
        let (rig, run) = try await playingRig()
        endPart(0, of: rig, run: run)
        await waitUntil("the jump to begin") { rig.player.status == .jumping }
        XCTAssertEqual(rig.cue.playCount, 0, "the test must catch the jump before its chime")

        rig.player.handle(.requestNext)

        await waitUntil("part 2 to play") { rig.player.status == .playing }
        XCTAssertEqual(rig.cue.playCount, 0, "Next cut the jump short before the chime began")
        XCTAssertEqual(rig.cue.stopCount, 0)
        XCTAssertTrue(rig.announcer.calls.isEmpty)
        XCTAssertEqual(rig.engine.resumeCount, 1)
    }

    func test_aSeekPastTheEndOfTheLastPart_isTheEndOfTheRun_withTheDoneMark() async throws {
        let (rig, run) = try await playingRig(settings: Self.bothOff)
        endPart(0, of: rig, run: run)
        await waitUntil("part 2 to play") { rig.engine.loaded.count == 2 && rig.player.status == .playing }

        XCTAssertEqual(rig.player.seekDecision(forFileTarget: 99_999), .endOfPart)
        rig.player.handleEndOfPart()
        XCTAssertEqual(rig.engine.endCount, 0, "deferred")

        await waitUntil("the session to end") { rig.engine.endCount == 1 }
        XCTAssertEqual(rig.finished, [run], "once")
        XCTAssertEqual(rig.trace.lines.suffix(3), ["finished", "end", "resumeListener"])
        XCTAssertEqual(rig.player.status, .idle)
    }

    // MARK: - The done mark belongs to the account the run started under

    /// A mark recorded under an account the listener has since left would be filed under the wrong account's queue, or marked
    /// played in the wrong account's store. The account is read when the run starts and again when it finishes; a mark is
    /// handed over only when they are the same, with the account it started under. The run itself still ends either way.
    func test_theDoneMark_isHandedOverWithTheStartingAccount_andDroppedWhenTheAccountChanged() async throws {
        enum Way: String, CaseIterable { case lastPartEnds, keepListening }
        let rows: [(name: String, start: String?, finish: String?, marks: Bool)] = [
            ("the same account", "a@example.com", "a@example.com", true),
            ("another account at the end", "a@example.com", "b@example.com", false),
            ("signed out at the end", "a@example.com", nil, false),
            ("no account at the start", nil, nil, false),
        ]
        for way in Way.allCases {
            for row in rows {
                let label = "[\(way.rawValue), \(row.name)]"
                let rig = Rig()
                rig.account = row.start
                let run = try momentRun()
                rig.player.play(run, source: source)
                await waitUntil("\(label) the moment to play") { rig.player.status == .playing }

                rig.account = row.finish
                switch way {
                case .lastPartEnds: endPart(0, of: rig, run: run)
                case .keepListening: rig.player.keepListening()
                }
                await waitUntil("\(label) the session to end") { rig.engine.endCount == 1 }
                await settle()

                XCTAssertEqual(rig.finished, row.marks ? [run] : [], "\(label) the mark is handed over only for the starting account")
                XCTAssertEqual(rig.finishedAccounts, row.marks ? [row.start ?? ""] : [], "\(label) with the account it started under")
                XCTAssertEqual(rig.player.status, .idle, "\(label) the run ends either way")
            }
        }
    }

    // MARK: - A failure is announced by the run player, once

    /// A run that fails with the sheet closed (the normal flow: the run keeps playing when the sheet closes) has no view to say
    /// so, so the run player says it: the kind's own line, through the injected announcer, once, and without waiting (`.zero`).
    func test_aFailure_isAnnouncedOnceByTheRunPlayer_inTheRunsKindsWords_andWithoutWaiting() async throws {
        let rows: [(name: String, run: () throws -> UltraRun, words: String)] = [
            ("topic", { try self.topicRun() }, UltraResultsCopy.topicCannotPlay),
            ("moment", { try self.momentRun() }, UltraResultsCopy.momentCannotPlay),
        ]
        for row in rows {
            let rig = Rig()
            let run = try row.run()
            rig.player.play(run, source: source)
            await waitUntil("[\(row.name)] the run to play") { rig.player.status == .playing }
            XCTAssertTrue(rig.announcer.calls.isEmpty, "[\(row.name)] nothing is announced before the failure")

            rig.player.handle(.failed(itemId: run.partItemId(0)))
            await waitUntil("[\(row.name)] the failure to be announced") { !rig.announcer.calls.isEmpty }
            await settle()
            XCTAssertEqual(rig.announcer.calls.map(\.text), [row.words], "[\(row.name)] one line, the run's kind's own")
            XCTAssertEqual(rig.announcer.calls.first?.limit, .zero, "[\(row.name)] it never waits: a failure must not block anything")
            XCTAssertEqual(rig.player.status, .failed)

            rig.player.handle(.failed(itemId: run.partItemId(0)))
            await settle()
            XCTAssertEqual(rig.announcer.calls.count, 1, "[\(row.name)] a duplicate failure report does not announce again")
            rig.player.stop()
            await settle()
            XCTAssertEqual(rig.announcer.calls.count, 1, "[\(row.name)] clearing the failed run announces nothing")
        }
    }

    /// The other way a run fails: a part that loads and lands off the second it was asked to start at.
    func test_aPartThatLandsOffItsStart_isAnnouncedAsAFailure_once() async throws {
        let rig = Rig()
        rig.engine.landingOffset = 60
        rig.player.play(try topicRun(), source: source)
        await waitUntil("the failure") { rig.player.status == .failed }
        await waitUntil("the announcement") { !rig.announcer.calls.isEmpty }
        await settle()
        XCTAssertEqual(rig.announcer.calls.map(\.text), [UltraResultsCopy.topicCannotPlay])
    }

    /// Only a failure speaks: a stop, a run played to its end and a Pause announce nothing.
    func test_noOtherEnd_announcesAnything() async throws {
        let (stopped, _) = try await playingRig()
        stopped.player.pause()
        stopped.player.stop()
        await settle()
        XCTAssertTrue(stopped.announcer.calls.isEmpty, "a Pause and a stop announce nothing")

        let rig = Rig()
        let run = try momentRun()
        rig.player.play(run, source: source)
        await waitUntil("the moment to play") { rig.player.status == .playing }
        endPart(0, of: rig, run: run)
        await waitUntil("the session to end") { rig.engine.endCount == 1 }
        await settle()
        XCTAssertTrue(rig.announcer.calls.isEmpty, "a run played to its end announces nothing")
    }

    // MARK: - Failure

    func test_failedReport_ofTheCurrentPart_endsTheSession_keepsTheRun_andAppliesTheResumeRule() async throws {
        let (rig, run) = try await playingRig(listenerPlaying: true)

        rig.player.handle(.failed(itemId: Self.two))
        await settle()
        XCTAssertEqual(rig.player.status, .playing, "a failure report for another part is ignored")
        XCTAssertEqual(rig.engine.endCount, 0)

        rig.player.handle(.failed(itemId: Self.one))
        XCTAssertEqual(rig.engine.endCount, 0, "deferred")
        await waitUntil("the failure") { rig.player.status == .failed }
        XCTAssertEqual(rig.player.run, run, "the row shows the failure block with the run's part")
        XCTAssertEqual(rig.player.partIndex, 0)
        XCTAssertEqual(rig.engine.endCount, 1)
        XCTAssertEqual(rig.resumeListenerCount, 1)
        XCTAssertTrue(rig.finished.isEmpty)

        rig.player.handle(.failed(itemId: Self.one))
        await settle()
        XCTAssertEqual(rig.engine.endCount, 1, "a second report for the same part is ignored")
        XCTAssertEqual(rig.resumeListenerCount, 1)
        XCTAssertEqual(rig.player.status, .failed)
    }

    func test_failedReported_twiceInOneTurn_endsTheSessionOnce() async throws {
        let (rig, _) = try await playingRig(listenerPlaying: true)

        rig.player.handle(.failed(itemId: Self.one))
        rig.player.handle(.failed(itemId: Self.one))

        await waitUntil("the failure") { rig.player.status == .failed }
        await settle()
        XCTAssertEqual(rig.engine.endCount, 1)
        XCTAssertEqual(rig.resumeListenerCount, 1)
    }

    func test_failedReport_forAPartWhileJumping_failsTheJumpedToPart() async throws {
        let (rig, run) = try await rigJumpingInTheCue()

        rig.player.handle(.failed(itemId: run.partItemId(1)))
        rig.player.handle(.failed(itemId: run.partItemId(1)))

        await waitUntil("the failure") { rig.player.status == .failed }
        await settle()
        XCTAssertEqual(rig.player.partIndex, 1)
        XCTAssertEqual(rig.engine.endCount, 1)
        XCTAssertEqual(rig.resumeListenerCount, 1)
        XCTAssertEqual(rig.cue.stopCount, 1)
    }

    func test_landing_moreThanThreeSecondsOff_failsTheRun_butThreeIsFine() async throws {
        let rows: [(offset: TimeInterval, status: UltraRunPlayer.Status, why: String)] = [
            (0, .playing, "exactly where asked"),
            (3, .playing, "3 s off is inside the tolerance"),
            (-3, .playing, "3 s early too"),
            (3.5, .failed, "more than 3 s late"),
            (-5, .failed, "more than 3 s early"),
        ]
        for row in rows {
            let rig = Rig()
            rig.engine.landingOffset = row.offset
            let run = try topicRun()

            rig.player.play(run, source: source)

            await waitUntil("a verdict — \(row.why)") { rig.player.status != .loading }
            XCTAssertEqual(rig.player.status, row.status, row.why)
            if row.status == .failed {
                XCTAssertEqual(rig.engine.endCount, 1, row.why)
                XCTAssertEqual(rig.resumeListenerCount, 1, row.why)
            }
        }
    }

    func test_landing_moreThanThreeSecondsOffAfterTheJump_failsTheRun() async throws {
        let (rig, run) = try await playingRig(settings: UltraRunSettings(jumpNote: false, jumpSound: false,
                                                                         nextLeavesTopic: false))
        rig.engine.landingOffset = 6
        endPart(0, of: rig, run: run)

        await waitUntil("the failure") { rig.player.status == .failed }
        XCTAssertEqual(rig.player.partIndex, 1)
        XCTAssertEqual(rig.engine.endCount, 1)
        XCTAssertTrue(rig.finished.isEmpty)
    }

    // MARK: - Ending

    func test_sessionEnded_goesIdle_withNoEndAndNoResume() async throws {
        let (rig, _) = try await playingRig()

        rig.player.handle(.sessionEnded)

        XCTAssertEqual(rig.player.status, .idle)
        XCTAssertNil(rig.player.run)
        XCTAssertEqual(rig.engine.endCount, 0, "the engine already ended the session")
        XCTAssertEqual(rig.resumeListenerCount, 0)
        XCTAssertTrue(rig.finished.isEmpty)
        XCTAssertEqual(rig.player.stop(), rig.engine.enginePosition, "stop() afterwards ends nothing")
        XCTAssertEqual(rig.engine.endCount, 0)
    }

    func test_stop_returnsThePositionReadBeforeTheEnd_andResumesOnlyTheSameEpisode() async throws {
        let rows: [(restored: String?, resumes: Int, why: String)] = [
            ("listener-episode", 1, "the same episode is back: resume it"),
            ("another-episode", 0, "a server adopt swapped it: do not play something the listener did not choose"),
            (nil, 0, "nothing came back"),
        ]
        for row in rows {
            let (rig, _) = try await playingRig(listenerPlaying: true)
            rig.engine.enginePosition = 900
            rig.engine.restoredItemId = row.restored

            let position = rig.player.stop()

            XCTAssertEqual(position, 900, row.why)
            XCTAssertEqual(rig.engine.endCount, 1, row.why)
            XCTAssertEqual(rig.resumeListenerCount, row.resumes, row.why)
            XCTAssertEqual(rig.player.status, .idle, row.why)
            XCTAssertTrue(rig.finished.isEmpty, "stop() is not the done mark: \(row.why)")
        }
    }

    func test_stop_withResumeFalse_neverResumes() async throws {
        let (rig, _) = try await playingRig(listenerPlaying: true)
        rig.player.stop(resume: false)
        XCTAssertEqual(rig.engine.endCount, 1)
        XCTAssertEqual(rig.resumeListenerCount, 0)
    }

    func test_stop_afterAFailure_clearsTheRow_withoutEndingAnotherSession() async throws {
        let (rig, _) = try await playingRig()
        rig.player.handle(.failed(itemId: Self.one))
        await waitUntil("the failure") { rig.player.status == .failed }

        rig.player.stop()

        XCTAssertEqual(rig.player.status, .idle)
        XCTAssertNil(rig.player.run)
        XCTAssertEqual(rig.engine.endCount, 1, "fail() already ended it")
        XCTAssertEqual(rig.resumeListenerCount, 1)
    }

    func test_keepListening_marksTheRunDone_thenEndsWithoutTheResumeRule_andReturnsThePositionReadFirst() async throws {
        let (rig, run) = try await playingRig(listenerPlaying: true)
        rig.engine.enginePosition = 1000

        let position = rig.player.keepListening()

        XCTAssertEqual(position, 1000)
        XCTAssertEqual(rig.finished, [run], "once")
        XCTAssertEqual(rig.engine.endCount, 1)
        XCTAssertEqual(rig.resumeListenerCount, 0, "the host plays the episode from the clip's position instead")
        XCTAssertEqual(rig.trace.lines.suffix(2), ["finished", "end"])
        XCTAssertEqual(rig.player.status, .idle)

        XCTAssertEqual(rig.player.keepListening(), rig.engine.enginePosition, "idle: no second done mark")
        XCTAssertEqual(rig.finished.count, 1)
    }

    // MARK: - Reading the run

    func test_joinedProgress_followsTheFilePositionThroughTheParts() async throws {
        let (rig, run) = try await playingRig(settings: UltraRunSettings(jumpNote: false, jumpSound: false,
                                                                         nextLeavesTopic: false))
        XCTAssertNil(Rig().player.joinedProgress(filePosition: 800), "idle")
        let total = Double(run.totalSec)
        XCTAssertEqual(total, 689)

        let first = try XCTUnwrap(rig.player.joinedProgress(filePosition: 800))
        XCTAssertEqual(first.elapsed, 46)
        XCTAssertEqual(first.total, total)

        endPart(0, of: rig, run: run)
        await waitUntil("part 2 to play") { rig.engine.loaded.count == 2 && rig.player.status == .playing }
        let second = try XCTUnwrap(rig.player.joinedProgress(filePosition: 6100))
        XCTAssertEqual(second.elapsed, 447 + 80)
        XCTAssertEqual(second.total, total)
    }

    func test_isPlaying_clipId_isTrueForTheRunThatPlaysOrJumps() async throws {
        let (rig, run) = try await playingRig()
        XCTAssertTrue(rig.player.isPlaying(clipId: run.clipId))
        XCTAssertFalse(rig.player.isPlaying(clipId: "ultra-topic:other"))
        endPart(0, of: rig, run: run)
        await waitUntil("the chime") { rig.cue.isPlaying }
        XCTAssertTrue(rig.player.isPlaying(clipId: run.clipId), "its button reads pause during the jump")
        rig.player.handle(.paused)
        XCTAssertFalse(rig.player.isPlaying(clipId: run.clipId))
        XCTAssertFalse(Rig().player.isPlaying(clipId: run.clipId))
    }

    func test_isJumping_followsTheStatus() async throws {
        let (rig, run) = try await playingRig()
        XCTAssertFalse(rig.player.isJumping)
        endPart(0, of: rig, run: run)
        await waitUntil("the chime") { rig.cue.isPlaying }
        XCTAssertTrue(rig.player.isJumping)
    }

    // MARK: - Up Next origin

    /// A rig whose single-part run (a moment) came from Up Next row `rowId` and is playing.
    private func upNextRig(rowId: String = "row-1", parts: [UltraPart]? = nil,
                           settings: UltraRunSettings = UltraRunSettings(jumpNote: false, jumpSound: false,
                                                                       nextLeavesTopic: false),
                           listenerPlaying: Bool = true) async throws -> (Rig, UltraRun) {
        let rig = Rig(settings: settings, listenerPlaying: listenerPlaying)
        let run = try parts.map { try topicRun(parts: $0) } ?? momentRun()
        rig.player.play(run, source: source, origin: .upNext(rowId: rowId))
        await waitUntil("the run to play") { rig.player.status == .playing }
        return (rig, run)
    }

    func test_upNextOrigin_outcomes() async throws {
        struct Row {
            var name: String
            var parts: [UltraPart]?
            var settings = UltraRunSettings(jumpNote: false, jumpSound: false, nextLeavesTopic: false)
            /// Runs after the run plays and before `act` (a row that needs the run mid-jump).
            var setUp: ((Rig, UltraRun) async -> Void)?
            var act: (Rig, UltraRun) -> Void
            var outcome: UltraUpNextOutcome
            /// Engine session closes in this row.
            var endCount: Int
            var finished: Int
            var resumedListener: Int
        }
        let leaves = UltraRunSettings(jumpNote: false, jumpSound: false, nextLeavesTopic: true)
        let other = try topicRun(id: "ultra-topic:t2")
        let jumpingChime = UltraRunSettings(jumpNote: false, jumpSound: true, nextLeavesTopic: true)
        let rows: [Row] = [
            Row(name: "the last part ends", parts: nil, act: { self.endPart(0, of: $0, run: $1) },
                outcome: .done, endCount: 0, finished: 1, resumedListener: 0),
            Row(name: "Next on the last part", parts: nil, act: { rig, _ in rig.player.handle(.requestNext) },
                outcome: .next, endCount: 0, finished: 0, resumedListener: 0),
            Row(name: "Next in item mode", parts: [Self.partOne, Self.partTwo], settings: leaves,
                act: { rig, _ in rig.player.handle(.requestNext) },
                outcome: .next, endCount: 0, finished: 0, resumedListener: 0),
            Row(name: "Next during a topic jump, where it leaves the topic", parts: [Self.partOne, Self.partTwo],
                settings: jumpingChime,
                setUp: { rig, run in
                    self.endPart(0, of: rig, run: run)
                    await self.waitUntil("the chime") { rig.cue.isPlaying }
                    XCTAssertEqual(rig.player.status, .jumping)
                },
                act: { rig, _ in rig.player.handle(.requestNext) },
                outcome: .next, endCount: 0, finished: 0, resumedListener: 0),
            Row(name: "a part fails", parts: nil, act: { rig, run in rig.player.handle(.failed(itemId: run.partItemId(0))) },
                outcome: .failed, endCount: 0, finished: 0, resumedListener: 0),
            Row(name: ".sessionEnded", parts: nil, act: { rig, _ in rig.player.handle(.sessionEnded) },
                outcome: .stopped, endCount: 0, finished: 0, resumedListener: 0),
            Row(name: ".sessionReplaced", parts: nil,
                act: { rig, _ in rig.player.handle(.sessionReplaced(byItemId: "episode-b")) },
                outcome: .replacedByEpisode(itemId: "episode-b"), endCount: 0, finished: 0, resumedListener: 0),
            Row(name: "keepListening()", parts: nil, act: { rig, _ in _ = rig.player.keepListening() },
                outcome: .keptListening, endCount: 1, finished: 1, resumedListener: 0),
            Row(name: "a direct stop()", parts: nil, act: { rig, _ in rig.player.stop() },
                outcome: .stopped, endCount: 1, finished: 0, resumedListener: 1),
            Row(name: "stop(resume: false)", parts: nil, act: { rig, _ in rig.player.stop(resume: false) },
                outcome: .stopped, endCount: 1, finished: 0, resumedListener: 0),
            Row(name: "another run from Up Next", parts: nil,
                act: { [source = self.source] rig, _ in rig.player.play(other, source: source, origin: .upNext(rowId: "row-2")) },
                outcome: .superseded(by: .upNext(rowId: "row-2")), endCount: 0, finished: 0, resumedListener: 0),
            Row(name: "a screen run", parts: nil,
                act: { [source = self.source] rig, _ in rig.player.play(other, source: source) },
                outcome: .superseded(by: .screen), endCount: 0, finished: 0, resumedListener: 0),
        ]
        for row in rows {
            let (rig, run) = try await upNextRig(parts: row.parts, settings: row.settings)
            XCTAssertEqual(rig.player.origin, .upNext(rowId: "row-1"), row.name)

            await row.setUp?(rig, run)
            row.act(rig, run)
            await settle()

            XCTAssertEqual(rig.upNextEnds.count, 1, "reported exactly once: \(row.name)")
            XCTAssertEqual(rig.upNextEnds.first?.rowId, "row-1", row.name)
            XCTAssertEqual(rig.upNextEnds.first?.outcome, row.outcome, row.name)
            XCTAssertEqual(rig.engine.endCount, row.endCount, "the session: \(row.name)")
            XCTAssertEqual(rig.finished.count, row.finished, "the done mark: \(row.name)")
            XCTAssertEqual(rig.resumeListenerCount, row.resumedListener, "the resume rule: \(row.name)")
            XCTAssertEqual(rig.engine.beginCount, 1, "the session never reopens: \(row.name)")
            XCTAssertEqual(rig.announcer.calls.count, 0, "the run player announces nothing of its own: \(row.name)")
            if row.endCount > 0, let reported = rig.trace.lines.firstIndex(of: "upNextEnded"),
               let ended = rig.trace.lines.firstIndex(of: "end") {
                XCTAssertLessThan(reported, ended, "reported before the session closes: \(row.name)")
            }
            if case .superseded = row.outcome {
                XCTAssertEqual(rig.player.run, other, row.name)
            } else {
                XCTAssertEqual(rig.player.status, .idle, row.name)
                XCTAssertNil(rig.player.run, "no failure block is kept: \(row.name)")
                XCTAssertEqual(rig.player.origin, .screen, "a finished run has no origin: \(row.name)")
                XCTAssertEqual(rig.engine.isInSegmentSession, row.endCount == 0,
                               "the run closes the session only where the row says so (the fake engine never closes it itself): \(row.name)")
            }
            await settle()
            XCTAssertEqual(rig.upNextEnds.count, 1, "nothing is reported twice: \(row.name)")
        }
    }

    func test_externalUpNextStop_resumesOnlyTheSamePreviouslyPlayingListener() async throws {
        let cases: [(name: String, listenerPlaying: Bool, restoredId: String?, resumes: Int)] = [
            ("same episode, previously playing", true, "listener-episode", 1),
            ("same episode, previously paused", false, "listener-episode", 0),
            ("different episode restored", true, "another-episode", 0),
            ("no episode restored", true, nil, 0),
        ]
        for row in cases {
            let (rig, _) = try await upNextRig(listenerPlaying: row.listenerPlaying)
            rig.engine.restoredItemId = row.restoredId
            rig.engine.endSegmentSession()
            rig.player.handle(.sessionEnded)
            await settle()

            XCTAssertEqual(rig.player.status, .idle, row.name)
            XCTAssertFalse(rig.engine.isInSegmentSession, row.name)
            XCTAssertEqual(rig.resumeListenerCount, row.resumes, row.name)
            XCTAssertEqual(rig.upNextEnds.map(\.outcome), [.stopped], row.name)
        }
    }

    func test_externalUpNextStop_doesNotResumeWhenNoEpisodeWasStashed() async throws {
        let rig = Rig(listenerPlaying: true)
        rig.engine.currentItemId = nil
        let run = try momentRun()
        rig.player.play(run, source: source, origin: .upNext(rowId: "row-no-episode"))
        await waitUntil("the run to play") { rig.player.status == .playing }

        rig.engine.endSegmentSession()
        rig.player.handle(.sessionEnded)

        XCTAssertEqual(rig.resumeListenerCount, 0, "nil current and stash ids do not authorize a resume")
        XCTAssertEqual(rig.player.status, .idle)
    }

    func test_screenOrigin_isUnchanged_andReportsNothing() async throws {
        // The existing natural end: the done mark, then the session ends and the resume rule runs.
        let rig = Rig()
        let run = try momentRun()
        rig.player.play(run, source: source)
        await waitUntil("the run to play") { rig.player.status == .playing }
        XCTAssertEqual(rig.player.origin, .screen)
        endPart(0, of: rig, run: run)
        await waitUntil("the run to end") { rig.player.status == .idle }
        XCTAssertEqual(rig.finished.count, 1)
        XCTAssertEqual(rig.engine.endCount, 1)
        XCTAssertEqual(rig.resumeListenerCount, 1)

        // And every other way a screen run can end.
        let acts: [(String, (Rig, UltraRun) -> Void)] = [
            ("Next", { rig, _ in rig.player.handle(.requestNext) }),
            ("a failed part", { rig, run in rig.player.handle(.failed(itemId: run.partItemId(0))) }),
            (".sessionEnded", { rig, _ in rig.player.handle(.sessionEnded) }),
            (".sessionReplaced", { rig, _ in rig.player.handle(.sessionReplaced(byItemId: "b")) }),
            ("keepListening()", { rig, _ in _ = rig.player.keepListening() }),
            ("stop()", { rig, _ in rig.player.stop() }),
        ]
        for (name, act) in acts {
            let (rig, run) = try await playingRigMoment()
            act(rig, run)
            await settle()
            XCTAssertTrue(rig.upNextEnds.isEmpty, "a screen run reports nothing: \(name)")
        }
    }

    private func playingRigMoment() async throws -> (Rig, UltraRun) {
        let rig = Rig()
        let run = try momentRun()
        rig.player.play(run, source: source)
        await waitUntil("the run to play") { rig.player.status == .playing }
        return (rig, run)
    }

    func test_screenRunClipId_andIsPlaying_ignoreAnUpNextRun() async throws {
        let (upNext, run) = try await upNextRig()
        XCTAssertNil(upNext.player.screenRunClipId, "an Up Next run owns the full player, not a screen row")
        XCTAssertFalse(upNext.player.isPlaying(clipId: run.clipId))
        XCTAssertEqual(upNext.player.run, run, "the run itself is still there for the full player")

        let (screen, screenRun) = try await playingRigMoment()
        XCTAssertEqual(screen.player.screenRunClipId, screenRun.clipId)
        XCTAssertTrue(screen.player.isPlaying(clipId: screenRun.clipId))
        XCTAssertNil(Rig().player.screenRunClipId, "idle")
    }

    func test_sessionReplaced_onAScreenRun_resetsLikeSessionEnded() async throws {
        for event in [SegmentPlaybackEvent.sessionEnded, .sessionReplaced(byItemId: "episode-b")] {
            let (rig, _) = try await playingRigMoment()
            rig.player.handle(event)
            XCTAssertEqual(rig.player.status, .idle, "\(event)")
            XCTAssertNil(rig.player.run, "\(event)")
            XCTAssertEqual(rig.engine.endCount, 0, "the engine already ended the session: \(event)")
            XCTAssertEqual(rig.resumeListenerCount, 0, "\(event)")
            XCTAssertTrue(rig.finished.isEmpty, "\(event)")
        }
    }

    func test_aScreenRunStartedOverAnUpNextRun_reportsSuperseded_andKeepsTheSession() async throws {
        let (rig, _) = try await upNextRig()
        let screenRun = try topicRun()

        rig.player.play(screenRun, source: source)
        await waitUntil("the screen run to play") { rig.player.status == .playing && rig.player.run == screenRun }

        XCTAssertEqual(rig.upNextEnds.count, 1)
        XCTAssertEqual(rig.upNextEnds.first?.rowId, "row-1")
        XCTAssertEqual(rig.upNextEnds.first?.outcome, .superseded(by: .screen))
        XCTAssertEqual(rig.engine.beginCount, 1, "no second beginSegmentSession")
        XCTAssertEqual(rig.engine.endCount, 0)
        XCTAssertEqual(rig.player.origin, .screen)
        XCTAssertEqual(rig.player.screenRunClipId, screenRun.clipId)

        rig.player.stop()
        XCTAssertEqual(rig.upNextEnds.count, 1, "the screen run reports nothing when it ends")
    }

    func test_play_storesTheSourceAsGiven_measuredDurationIncluded() async throws {
        var measured = source
        measured.measuredDurationSec = 7195
        let rig = Rig()
        rig.player.play(try momentRun(), source: measured, origin: .upNext(rowId: "row-1"))
        XCTAssertEqual(rig.player.source, measured)
        XCTAssertEqual(rig.player.source?.measuredDurationSec, 7195)
    }

    // MARK: - The announcer's inactive path

    func test_announcer_returnsAtOnce_whenTheAppIsNotActive_withoutWaiting() async {
        var asked = 0
        let announcer = UltraJumpAnnouncer(isActive: { asked += 1; return false })

        await announcer.announce("Later in the episode", limit: .seconds(60))

        XCTAssertEqual(asked, 1, "it consults the app's state, and an inactive app never waits")
    }
}

/// The episode a run plays, as plain values.
@MainActor
final class UltraRunSourceTests: XCTestCase {

    func test_sourceFromAnEpisode_isNilWithoutAnAudioAddress() {
        for audio in [nil, ""] as [String?] {
            let episode = Episode(guid: "g", title: "T", audioUrl: audio)
            XCTAssertNil(UltraRunSource(episode: episode), "audioUrl \(audio.map { "\"\($0)\"" } ?? "nil") has nothing to play")
        }
    }

    func test_sourceFromAnEpisode_carriesItAsPlainValues_withTheLogoAsArtworkFallback() throws {
        let podcast = Podcast(url: "https://feed.example.com/rss", title: "The Show", logoUrl: "https://art.example.com/logo.jpg")
        let audio = "https://dts.podtrac.com/redirect.mp3/cdn.example.com/ep.mp3?utm_source=x"

        let plain = try XCTUnwrap(UltraRunSource(episode: Episode(guid: "g1", title: "The Episode", audioUrl: audio,
                                                                  durationSeconds: 3600, podcast: podcast)))
        XCTAssertEqual(plain, UltraRunSource(episodeGuid: "g1", podcastUrl: "https://feed.example.com/rss", audioUrl: audio,
                                             episodeTitle: "The Episode", podcastTitle: "The Show",
                                             artworkUrl: "https://art.example.com/logo.jpg", durationSeconds: 3600),
                       "the enclosure is kept verbatim, and the podcast logo stands in for a missing episode image")

        let withArt = try XCTUnwrap(UltraRunSource(episode: Episode(guid: "g2", title: "T", audioUrl: audio,
                                                                    imageUrl: "https://art.example.com/ep.jpg", podcast: podcast)))
        XCTAssertEqual(withArt.artworkUrl, "https://art.example.com/ep.jpg")

        let orphan = try XCTUnwrap(UltraRunSource(episode: Episode(guid: "g3", title: "T", audioUrl: audio)))
        XCTAssertEqual(orphan.podcastUrl, "")
        XCTAssertEqual(orphan.podcastTitle, "")
        XCTAssertNil(orphan.artworkUrl)
    }
}
