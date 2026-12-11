import XCTest
@testable import YourPods

/// What follows a clip row in Up Next.
///
/// The driver is a pure state machine: it starts runs on the run player and reacts to how each one ended. These tests give it a
/// fake host and a fake run player that both write into ONE ordered trace, so the order of the calls is asserted, not only
/// that they happened. The fake queue behaves like the real one (a drop removes the row, A returns at index 0), because a
/// recorder that left the row in place would make "continue takes the head" find the row that just played.
@MainActor
final class UltraUpNextDriverTests: XCTestCase {

    // MARK: - Fakes

    /// Every call the driver makes, in order. `whileReporting` is the subset made from inside a run-end report.
    @MainActor
    private final class Trace {
        var calls: [String] = []
        var whileReporting: [String] = []
        var reportDepth = 0

        func record(_ call: String) {
            calls.append(call)
            if reportDepth > 0 { whileReporting.append(call) }
        }
    }

    private static func short(_ id: String) -> String {
        id.replacingOccurrences(of: "ultra-moment:", with: "")
    }

    @MainActor
    private final class FakeHost: UpNextClipHost {
        let trace: Trace
        var upNextRows: [QueueItem]
        var isUltraEnabled = true
        var parkedEpisode: UltraParkedEpisode?
        var measured: [String: Int] = [:]
        /// The rows Next left at the top of Up Next, which the run passes when it ends.
        var leftIds: Set<String> = []
        private(set) var returned: [UltraParkedEpisode] = []
        /// A as the driver asked to have it finished at a hand-over.
        private(set) var completedParked: [UltraParkedEpisode] = []

        init(trace: Trace, rows: [QueueItem]) {
            self.trace = trace
            self.upNextRows = rows
        }

        func beginSessionLeavingCurrent() { trace.record("beginSessionLeavingCurrent") }

        func endSession(restoringParked: Bool) {
            trace.record("endSession(restoringParked: \(restoringParked))")
            parkedEpisode = nil
        }

        func dropRowLocally(_ row: QueueItem) {
            trace.record("dropRowLocally \(UltraUpNextDriverTests.short(row.id))")
            upNextRows.removeAll { $0.id == row.id }
        }

        func removeClipRow(_ row: QueueItem) {
            trace.record("removeClipRow \(UltraUpNextDriverTests.short(row.id))")
            upNextRows.removeAll { $0.id == row.id }
        }

        func returnParkedEpisodeToTop(_ parked: UltraParkedEpisode) {
            trace.record("returnParked \(parked.item.id)")
            returned.append(parked)
            upNextRows.insert(parked.item, at: 0)
        }

        /// Records the call and removes nothing: A is not in the fake's rows (it was set aside, not queued).
        func completeParkedEpisode(_ parked: UltraParkedEpisode) {
            trace.record("completeParked \(parked.item.id)")
            completedParked.append(parked)
        }

        func playEpisodeRow(_ row: QueueItem) {
            trace.record("playEpisodeRow \(row.id)")
            upNextRows.removeAll { $0.id == row.id }
        }

        func announceClipCannotPlay() { trace.record("announceClipCannotPlay") }

        func measuredDurationSec(for row: QueueItem) -> Int? { measured[row.id] }

        func isLeftByNext(_ row: QueueItem) -> Bool { leftIds.contains(row.id) }

        /// DriftOff: whether the app's auto-advance gate vetoes. Like the real gate, asking is what consumes it, so the
        /// fake counts the asks. It writes nothing to the trace: every existing trace is unchanged.
        var vetoesAutoAdvance = false
        private(set) var vetoAsks = 0

        func consumeAutoAdvanceVeto() -> Bool {
            vetoAsks += 1
            return vetoesAutoAdvance
        }
    }

    @MainActor
    private final class FakeRunner: UpNextRunPlaying {
        struct Play {
            let run: UltraRun
            let source: UltraRunSource
            let origin: UltraRunOrigin
        }

        let trace: Trace
        var onUpNextEnded: ((String, UltraUpNextOutcome) -> Void)?
        private(set) var plays: [Play] = []
        private(set) var endedSessions: [Bool] = []
        /// Runs after a play is recorded: the stand-in for the session the real run player opens (and parks A in).
        var onPlay: (() -> Void)?
        /// The Up Next row whose run is live. Starting another run reports it as superseded first, as `UltraRunPlayer.play` does.
        private var liveRowId: String?

        init(trace: Trace) { self.trace = trace }

        func play(_ run: UltraRun, source: UltraRunSource, origin: UltraRunOrigin) {
            if let live = liveRowId {
                liveRowId = nil
                report(live, .superseded(by: origin))
            }
            trace.record("play \(UltraUpNextDriverTests.short(run.clipId))")
            plays.append(Play(run: run, source: source, origin: origin))
            if case .upNext(let rowId) = origin { liveRowId = rowId }
            onPlay?()
        }

        func upNextSessionEnded(restoredParked: Bool) { endedSessions.append(restoredParked) }

        /// The run player reporting an end. Like the real one, it forgets the run first, so a driver that plays the next row
        /// from inside the report finds no live run.
        func report(_ rowId: String, _ outcome: UltraUpNextOutcome) {
            if liveRowId == rowId { liveRowId = nil }
            trace.reportDepth += 1
            onUpNextEnded?(rowId, outcome)
            trace.reportDepth -= 1
        }
    }

    @MainActor
    private struct Rig {
        let trace: Trace
        let host: FakeHost
        let runner: FakeRunner
        let driver: UltraUpNextDriver

        var calls: [String] { trace.calls }
    }

    /// `parkedOnPlay` is A, set aside by the first `play` (the real run player opens the session and parks the listener's
    /// episode there). `parkedBefore` is a stash that already exists (a screen run's).
    private func makeRig(rows: [QueueItem], enabled: Bool = true,
                         parkedOnPlay: UltraParkedEpisode? = nil,
                         parkedBefore: UltraParkedEpisode? = nil) -> Rig {
        let trace = Trace()
        let host = FakeHost(trace: trace, rows: rows)
        host.isUltraEnabled = enabled
        host.parkedEpisode = parkedBefore
        let runner = FakeRunner(trace: trace)
        if let parkedOnPlay {
            runner.onPlay = { [unowned host] in
                if host.parkedEpisode == nil { host.parkedEpisode = parkedOnPlay }
            }
        }
        let driver = UltraUpNextDriver(host: host, runner: runner)
        return Rig(trace: trace, host: host, runner: runner, driver: driver)
    }

    // MARK: - Fixtures

    private func clip(_ name: String, startSec: Int = 110, endSec: Int = 420, audioUrl: String? = nil) throws -> QueueItem {
        let clip = try XCTUnwrap(QueueClip(id: "ultra-moment:\(name)", title: "Clip \(name)", startSec: startSec, endSec: endSec,
                                           parts: nil, episodeGuid: "source"))
        let source = UltraRunSource(episodeGuid: "source", podcastUrl: "https://example.com/feed",
                                    audioUrl: audioUrl ?? "https://example.com/source.mp3", episodeTitle: "Source",
                                    podcastTitle: "Pod", artworkUrl: nil, durationSeconds: 3600)
        return QueueItem.clipRow(clip, source: source)
    }

    /// A clip row that cannot become a run: it was pulled with no range (0...0).
    private func unplayableClip(_ name: String) throws -> QueueItem {
        try clip(name, startSec: 0, endSec: 0)
    }

    private func episode(_ id: String, played: Bool = false) -> QueueItem {
        var item = QueueItem(id: id, title: "Episode \(id)", podcastTitle: "Pod",
                             audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil,
                             durationSeconds: 1800, positionSeconds: 0,
                             podcastUrl: "https://example.com/feed", pubDate: nil)
        item.isPlayed = played
        return item
    }

    private func parkedA(played: Bool = false, completion: UltraParkedCompletion = .notReached, observed: Bool = true,
                         adoptedOnly: Bool = false, claimedButUnheard: Bool = false) -> UltraParkedEpisode {
        UltraParkedEpisode(item: episode("A", played: played), position: 1234,
                           playbackEventTime: Date(timeIntervalSince1970: 1_000), observedThisLaunch: observed,
                           adoptedOnly: adoptedOnly, claimedButUnheard: claimedButUnheard, completion: completion)
    }

    private func assertCleared(_ rig: Rig, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(rig.driver.playingRowId, "no row plays", file: file, line: line)
        XCTAssertTrue(rig.driver.failedRowIds.isEmpty, "the failed set is cleared with the session", file: file, line: line)
        XCTAssertNil(rig.driver.parked, "A is forgotten", file: file, line: line)
        XCTAssertFalse(rig.driver.returnsA, "nothing returns A", file: file, line: line)
    }

    // MARK: - Wiring

    func test_init_installsItsHandlerOnTheRunner() {
        let rig = makeRig(rows: [])
        XCTAssertNotNil(rig.runner.onUpNextEnded, "the driver is the run player's Up Next listener")
        // The real run player is the driver's runner: this line is the compile-time proof.
        let _: any UpNextRunPlaying.Type = UltraRunPlayer.self
    }

    // MARK: - Entering

    func test_measuredDuration_isPassedToTheRun() throws {
        let c1 = try clip("c1")
        let c2 = try clip("c2")
        let rig = makeRig(rows: [c1, c2])
        rig.host.measured = [c1.id: 7200]
        rig.driver.enter(c1, .tapped)
        rig.runner.report(c1.id, .done)

        XCTAssertEqual(rig.runner.plays.map(\.run.clipId), [c1.id, c2.id])
        XCTAssertEqual(rig.runner.plays.map(\.origin), [.upNext(rowId: c1.id), .upNext(rowId: c2.id)])
        XCTAssertEqual(rig.runner.plays.map(\.source.measuredDurationSec), [7200, nil],
                       "the host's measured length rides on the source; an unmeasured episode stays nil")
        XCTAssertEqual(rig.runner.plays.first?.source.audioUrl, c1.audioUrl)
    }

    func test_anUpNextRowTappedDuringAScreenRun_takesTheScreenRunsStashAsA() throws {
        let c1 = try clip("c1")
        let b = episode("B")
        let rig = makeRig(rows: [c1, b], parkedBefore: parkedA())
        rig.driver.enter(c1, .tapped)

        XCTAssertEqual(rig.driver.parked, parkedA(), "A is the stash the screen run already holds")
        XCTAssertTrue(rig.driver.returnsA)
        XCTAssertEqual(rig.calls, ["play c1"], "no session is begun or ended: the screen run's stays open")

        rig.runner.report(c1.id, .done)
        XCTAssertEqual(rig.host.returned, [parkedA()], "and a following episode gets A back")
    }

    func test_tappedRowThatCannotPlay_changesNothing() throws {
        // No store, a disabled store, or a row that cannot become a run. Announce, and leave the row and the player alone.
        let cases: [(name: String, enabled: Bool, row: QueueItem)] = [
            ("the store is disabled", false, try clip("c1")),
            ("the clip has no range", true, try unplayableClip("c1")),
            ("the episode has no audio address", true, try clip("c1", audioUrl: "")),
        ]
        for (name, enabled, row) in cases {
            let b = episode("B")
            let rig = makeRig(rows: [row, b], enabled: enabled, parkedOnPlay: parkedA())
            rig.driver.enter(row, .tapped)

            XCTAssertEqual(rig.calls, ["announceClipCannotPlay"], name)
            XCTAssertTrue(rig.runner.plays.isEmpty, name)
            XCTAssertEqual(rig.host.upNextRows.map(\.id), [row.id, b.id], "\(name): the row stays, not done")
            assertCleared(rig)
        }
    }

    func test_aTappedRowThatCannotPlay_duringAnUpNextRun_leavesTheRunAlone() throws {
        let c1 = try clip("c1")
        let bad = try unplayableClip("bad")
        let b = episode("B")
        let rig = makeRig(rows: [c1, bad, b], parkedOnPlay: parkedA())
        rig.driver.enter(c1, .tapped)
        rig.driver.enter(bad, .tapped)

        XCTAssertEqual(rig.calls, ["play c1", "announceClipCannotPlay"])
        XCTAssertEqual(rig.driver.playingRowId, c1.id, "the run that plays keeps playing")
        XCTAssertTrue(rig.driver.failedRowIds.isEmpty, "a tapped row that cannot play is not marked failed")
        XCTAssertEqual(rig.driver.parked, parkedA())

        // The run ends: the unplayable row is now met by the advance, which skips it for the session and plays B.
        rig.runner.report(c1.id, .done)
        XCTAssertEqual(Array(rig.calls.dropFirst(2)), [
            "dropRowLocally c1", "announceClipCannotPlay", "endSession(restoringParked: false)", "returnParked A", "playEpisodeRow B",
        ])
    }

    func test_automaticWithoutAutoPlay_handsOver_andPlaysNothing() throws {
        // Next with auto-play off hands A over, empties the player and leaves the clip row at the head, unplayed.
        let c1 = try clip("c1")
        let b = episode("B")
        let rig = makeRig(rows: [c1, b], parkedOnPlay: parkedA())
        rig.driver.enter(c1, .automatic(autoPlay: false))

        XCTAssertEqual(rig.calls, ["beginSessionLeavingCurrent", "endSession(restoringParked: false)"])
        XCTAssertTrue(rig.runner.plays.isEmpty, "a clip never starts sounding on a path that loads an episode paused")
        XCTAssertEqual(rig.host.upNextRows.map(\.id), [c1.id, b.id], "the row stays at the head")
        assertCleared(rig)
    }

    func test_automatic_neverReturnsA() throws {
        // Whatever the host still reports as set aside, an automatic entry has handed A over: A is not the driver's to return.
        let outcomes: [(name: String, outcome: UltraUpNextOutcome)] = [
            ("done, then an episode", .done),
            ("an episode played over the run", .replacedByEpisode(itemId: "B")),
        ]
        for (name, outcome) in outcomes {
            let c1 = try clip("c1")
            let b = episode("B")
            let rig = makeRig(rows: [c1, b], parkedOnPlay: parkedA())
            rig.driver.enter(c1, .automatic(autoPlay: true))

            XCTAssertEqual(rig.calls, ["beginSessionLeavingCurrent", "play c1"], name)
            XCTAssertNil(rig.driver.parked, name)
            XCTAssertFalse(rig.driver.returnsA, name)
            XCTAssertEqual(rig.driver.playingRowId, c1.id, name)

            rig.runner.report(c1.id, outcome)
            XCTAssertTrue(rig.host.returned.isEmpty, "\(name): A is not returned")
            XCTAssertFalse(rig.calls.contains("returnParked A"), name)
            if outcome == .done {
                XCTAssertEqual(Array(rig.calls.dropFirst(2)), ["dropRowLocally c1", "endSession(restoringParked: false)", "playEpisodeRow B"], name)
            }
        }
    }

    func test_automatic_whenTheRowCannotPlay_fromOutsideASession_announcesMarksItFailedAndContinues() throws {
        let bad = try unplayableClip("bad")
        let c2 = try clip("c2")
        let rig = makeRig(rows: [bad, c2])
        rig.driver.enter(bad, .automatic(autoPlay: true))

        XCTAssertEqual(rig.calls, ["beginSessionLeavingCurrent", "announceClipCannotPlay", "play c2"],
                       "A was handed over, so the row is skipped as for Next")
        XCTAssertEqual(rig.driver.failedRowIds, [bad.id])
        XCTAssertEqual(rig.driver.playingRowId, c2.id)
        XCTAssertEqual(rig.host.upNextRows.map(\.id), [bad.id, c2.id], "the failed row stays in Up Next")
    }

    func test_anAutomaticEntry_insideTheSession_doesNotHandOverAgain() throws {
        // The advance finds another clip row: same session, same A. A second begin would hand A over a second time.
        let c1 = try clip("c1")
        let c2 = try clip("c2")
        let rig = makeRig(rows: [c1, c2], parkedOnPlay: parkedA())
        rig.driver.enter(c1, .tapped)
        rig.driver.enter(c2, .automatic(autoPlay: true))

        XCTAssertEqual(rig.calls, ["play c1", "play c2"], "no beginSessionLeavingCurrent inside the driver's own session")
        XCTAssertEqual(rig.driver.parked, parkedA(), "A is untouched")
        XCTAssertTrue(rig.driver.returnsA)
        XCTAssertEqual(rig.driver.playingRowId, c2.id)
    }

    func test_aSecondRowTapped_duringAnUpNextRun_keepsTheParkedEpisode() throws {
        let c1 = try clip("c1")
        let c2 = try clip("c2")
        let b = episode("B")
        let rig = makeRig(rows: [c1, c2, b], parkedOnPlay: parkedA())
        rig.driver.enter(c1, .tapped)
        rig.driver.enter(c2, .tapped)   // the run player reports c1 as superseded while it starts c2

        XCTAssertEqual(rig.calls, ["play c1", "play c2"])
        XCTAssertEqual(rig.driver.parked, parkedA(), "the replacement keeps A")
        XCTAssertTrue(rig.driver.returnsA)
        XCTAssertEqual(rig.driver.playingRowId, c2.id, "the new row's entry sets the playing row")

        rig.runner.report(c2.id, .done)    // the head is c1 again: it was interrupted, not done
        rig.runner.report(c1.id, .done)
        XCTAssertEqual(rig.host.returned, [parkedA()], "A returns once, after the last clip")
        XCTAssertEqual(rig.calls.last, "playEpisodeRow B")
    }

    // MARK: - The end of a run

    func test_tapped_thenAnEpisode_returnsAOnce_thenPlaysB() throws {
        let c1 = try clip("c1")
        let b = episode("B")
        let rig = makeRig(rows: [c1, b], parkedOnPlay: parkedA())
        rig.driver.enter(c1, .tapped)

        XCTAssertEqual(rig.calls, ["play c1"])
        XCTAssertEqual(rig.runner.plays.map(\.origin), [.upNext(rowId: c1.id)])
        XCTAssertEqual(rig.driver.playingRowId, c1.id)
        XCTAssertEqual(rig.driver.parked, parkedA(), "A is read from the host AFTER play, which opened the session")
        XCTAssertTrue(rig.driver.returnsA)

        rig.runner.report(c1.id, .done)
        XCTAssertEqual(rig.calls, [
            "play c1", "dropRowLocally c1", "endSession(restoringParked: false)", "returnParked A", "playEpisodeRow B",
        ])
        XCTAssertEqual(rig.runner.endedSessions, [false], "the B handoff clears saved resume intent")
        XCTAssertEqual(rig.host.returned, [parkedA()], "A comes back with its position, once")
        assertCleared(rig)
    }

    func test_tapped_thenNothing_restoresAParked_andReturnsNothing() throws {
        let c1 = try clip("c1")
        let rig = makeRig(rows: [c1], parkedOnPlay: parkedA())
        rig.driver.enter(c1, .tapped)
        rig.runner.report(c1.id, .done)

        XCTAssertEqual(rig.calls, ["play c1", "dropRowLocally c1", "endSession(restoringParked: true)"])
        XCTAssertEqual(rig.runner.endedSessions, [true], "the runner applies its resume rule after A is restored")
        XCTAssertTrue(rig.host.returned.isEmpty, "A is restored in the player, not queued")
        assertCleared(rig)
    }

    func test_tapped_thenAClip_thenAnEpisode_returnsAOnce() throws {
        let c1 = try clip("c1")
        let c2 = try clip("c2")
        let b = episode("B")
        let rig = makeRig(rows: [c1, c2, b], parkedOnPlay: parkedA())
        rig.driver.enter(c1, .tapped)
        rig.runner.report(c1.id, .done)

        XCTAssertEqual(rig.calls, ["play c1", "dropRowLocally c1", "play c2"], "another clip row plays inside the session")
        XCTAssertEqual(rig.driver.playingRowId, c2.id)
        XCTAssertEqual(rig.driver.parked, parkedA(), "A is kept across the clips")
        XCTAssertTrue(rig.driver.returnsA)

        rig.runner.report(c2.id, .done)
        XCTAssertEqual(Array(rig.calls.dropFirst(3)), [
            "dropRowLocally c2", "endSession(restoringParked: false)", "returnParked A", "playEpisodeRow B",
        ])
        XCTAssertEqual(rig.host.returned.count, 1, "A returns once")
        assertCleared(rig)
    }

    func test_aFinishedA_isNotReturned() throws {
        // Only an A that is not finished comes back.
        let outcomes: [(name: String, outcome: UltraUpNextOutcome)] = [
            ("the advance reaches an episode", .done),
            ("an episode is played over the run", .replacedByEpisode(itemId: "B")),
        ]
        for (name, outcome) in outcomes {
            let c1 = try clip("c1")
            let b = episode("B")
            let rig = makeRig(rows: [c1, b], parkedOnPlay: parkedA(played: true))
            rig.driver.enter(c1, .tapped)
            XCTAssertTrue(rig.driver.returnsA, "\(name): it was parked by a tapped entry")

            rig.runner.report(c1.id, outcome)
            XCTAssertTrue(rig.host.returned.isEmpty, name)
            if outcome == .done {
                XCTAssertEqual(Array(rig.calls.dropFirst()), ["dropRowLocally c1", "endSession(restoringParked: false)", "playEpisodeRow B"], name)
            }
            assertCleared(rig)
        }
    }

    /// A tapped run over an A that was past its completion point finishes A at the hand-over to an
    /// episode, and never returns it. The hand-over is the only moment: what the session decided at the park (`completion`) is
    /// read here, with the gates that keep today's return (adopt-only, played but never heard, not observed in this launch).
    func test_aTappedRunOverAPastCompletionA_completesAAtTheHandOver_andNeverReturnsIt_table() throws {
        enum Outcome { case done, playedOver(String) }
        struct Row {
            let name: String
            let outcome: Outcome
            let parkedA: UltraParkedEpisode
            /// The driver's calls after the tap, in order.
            let calls: [String]
            let returns: Bool
            let completes: Bool
        }
        let handOver = ["play c1", "dropRowLocally c1", "endSession(restoringParked: false)"]
        let rows: [Row] = [
            Row(name: "the advance reaches an episode", outcome: .done, parkedA: parkedA(completion: .due),
                calls: handOver + ["completeParked A", "playEpisodeRow B"], returns: false, completes: true),
            Row(name: "an episode is played over the run", outcome: .playedOver("B"), parkedA: parkedA(completion: .due),
                calls: ["play c1", "completeParked A"], returns: false, completes: true),
            Row(name: "EDGE: A itself is played over the run", outcome: .playedOver("A"), parkedA: parkedA(completion: .due),
                calls: ["play c1"], returns: false, completes: false),
            Row(name: "adopt-only: today's return", outcome: .done, parkedA: parkedA(completion: .due, adoptedOnly: true),
                calls: handOver + ["returnParked A", "playEpisodeRow B"], returns: true, completes: false),
            Row(name: "played but never heard: today's return", outcome: .done,
                parkedA: parkedA(completion: .due, observed: false, claimedButUnheard: true),
                calls: handOver + ["returnParked A", "playEpisodeRow B"], returns: true, completes: false),
            Row(name: "not observed in this launch: today's return", outcome: .done,
                parkedA: parkedA(completion: .due, observed: false),
                calls: handOver + ["returnParked A", "playEpisodeRow B"], returns: true, completes: false),
            Row(name: "control: not past completion", outcome: .done, parkedA: parkedA(completion: .notReached),
                calls: handOver + ["returnParked A", "playEpisodeRow B"], returns: true, completes: false),
            Row(name: "already marked played: neither", outcome: .done, parkedA: parkedA(played: true, completion: .due),
                calls: handOver + ["playEpisodeRow B"], returns: false, completes: false),
            Row(name: "EDGE: completion already reported in the end-to-advance window, the advance reaches an episode: neither",
                outcome: .done, parkedA: parkedA(played: false, completion: .alreadyReported),
                calls: handOver + ["playEpisodeRow B"], returns: false, completes: false),
            Row(name: "EDGE: completion already reported, an episode is played over the run: neither",
                outcome: .playedOver("B"), parkedA: parkedA(played: false, completion: .alreadyReported),
                calls: ["play c1"], returns: false, completes: false),
        ]
        for row in rows {
            let c1 = try clip("c1")
            let rig = makeRig(rows: [c1, episode("B")], parkedOnPlay: row.parkedA)
            rig.driver.enter(c1, .tapped)
            XCTAssertTrue(rig.driver.returnsA, "\(row.name): it was parked by a tapped entry")

            switch row.outcome {
            case .done: rig.runner.report(c1.id, .done)
            case .playedOver(let id): rig.runner.report(c1.id, .replacedByEpisode(itemId: id))
            }

            XCTAssertEqual(rig.calls, row.calls, row.name)
            XCTAssertEqual(rig.host.returned.map(\.item.id), row.returns ? ["A"] : [], "\(row.name): A returned")
            XCTAssertEqual(rig.host.completedParked.map(\.item.id), row.completes ? ["A"] : [], "\(row.name): A completed")
            assertCleared(rig)
        }
    }

    /// A past-completion A is finished only when the run hands over to an episode. Every other end leaves A
    /// alone: the engine restored it paused, or a screen run owns the stash, or nothing follows the clips ("When nothing
    /// follows the run, A stays loaded and paused and nothing is pushed for it"). An explicit Stop is the opt-out.
    func test_aPastCompletionA_isCompletedOnlyWhenTheRunHandsOverToAnEpisode_table() throws {
        struct Row {
            let name: String
            /// Up Next as the tap finds it.
            let rows: (UltraUpNextDriverTests) throws -> [QueueItem]
            /// The reports that end the run, row by row, until the session is over.
            let reports: [(String, UltraUpNextOutcome)]
        }
        let rows: [Row] = [
            Row(name: "Stop", rows: { [try $0.clip("c1"), $0.episode("B")] }, reports: [("c1", .stopped)]),
            Row(name: "a screen run takes over", rows: { [try $0.clip("c1"), $0.episode("B")] },
                reports: [("c1", .superseded(by: .screen))]),
            Row(name: "Keep listening", rows: { [try $0.clip("c1"), $0.episode("B")] }, reports: [("c1", .keptListening)]),
            Row(name: "the clips end with nothing after them", rows: { [try $0.clip("c1")] }, reports: [("c1", .done)]),
            Row(name: "three failures in a row", rows: { [try $0.clip("c1"), try $0.clip("c2"), try $0.clip("c3"), $0.episode("B")] },
                reports: [("c1", .failed), ("c2", .failed), ("c3", .failed)]),
        ]
        for row in rows {
            let rig = makeRig(rows: try row.rows(self), parkedOnPlay: parkedA(completion: .due))
            let tapped = try XCTUnwrap(rig.host.upNextRows.first)
            rig.driver.enter(tapped, .tapped)

            for (name, outcome) in row.reports { rig.runner.report("ultra-moment:\(name)", outcome) }

            XCTAssertFalse(rig.calls.contains("completeParked A"), "\(row.name): \(rig.calls)")
            XCTAssertTrue(rig.host.completedParked.isEmpty, "\(row.name): A is not finished")
            XCTAssertTrue(rig.host.returned.isEmpty, "\(row.name): and the driver does not return it either")
            assertCleared(rig)
        }
    }

    // MARK: - DriftOff at a clip's natural end

    /// DriftOff armed before a clip: the clip's natural end is the "episode" it stops after. The session ends with A restored
    /// (when a tapped entry parked it) and NOTHING resumed or played: the runner hears `restoredParked: false`, so its resume
    /// rule runs nothing, even for an A that was playing.
    func test_aNaturalEnd_underDriftOff_continuesNothing_restoresA_andResumesNothing_table() throws {
        struct Row {
            let name: String
            let entry: ClipRowEntry
            let parkedOnPlay: UltraParkedEpisode?
            /// The driver's calls from the entry to the end of the session, in order.
            let calls: [String]
        }
        let rows: [Row] = [
            Row(name: "tapped", entry: .tapped, parkedOnPlay: parkedA(),
                calls: ["play c1", "dropRowLocally c1", "endSession(restoringParked: true)"]),
            Row(name: "automatic", entry: .automatic(autoPlay: true), parkedOnPlay: nil,
                calls: ["beginSessionLeavingCurrent", "play c1", "dropRowLocally c1", "endSession(restoringParked: true)"]),
        ]
        for row in rows {
            let c1 = try clip("c1")
            let rig = makeRig(rows: [c1, try clip("c2"), episode("B")], parkedOnPlay: row.parkedOnPlay)
            rig.host.vetoesAutoAdvance = true
            rig.driver.enter(c1, row.entry)
            rig.runner.report(c1.id, .done)

            XCTAssertEqual(rig.calls, row.calls, "\(row.name): the session ends at the clip's end, nothing else plays")
            XCTAssertEqual(rig.runner.endedSessions, [false], "\(row.name): the runner's resume rule must run nothing")
            XCTAssertEqual(rig.runner.plays.map(\.run.clipId), [c1.id], "\(row.name): no second clip")
            XCTAssertEqual(rig.host.vetoAsks, 1, "\(row.name): the gate is asked once, and asking consumes it")
            XCTAssertTrue(rig.host.returned.isEmpty, "\(row.name): A is restored in the player, never queued")
            XCTAssertTrue(rig.host.completedParked.isEmpty, "\(row.name): A is not finished by a veto")
            XCTAssertEqual(rig.host.upNextRows.map(\.id), ["ultra-moment:c2", "B"], "\(row.name): the rows after the clip stay")
            assertCleared(rig)
        }
    }

    /// Next and a failure are not a natural end: `AudioManager` consults the gate only on auto-advance, so the
    /// listener's Next plays the next row and DriftOff stays armed for the next natural end.
    func test_nextAndAFailure_neverAskTheDriftOffGate() throws {
        let cases: [(name: String, outcome: UltraUpNextOutcome, calls: [String])] = [
            ("Next", .next, ["play c1", "removeClipRow c1", "play c2"]),
            ("a failure", .failed, ["play c1", "announceClipCannotPlay", "play c2"]),
        ]
        for (name, outcome, calls) in cases {
            let c1 = try clip("c1")
            let rig = makeRig(rows: [c1, try clip("c2"), episode("B")], parkedOnPlay: parkedA())
            rig.host.vetoesAutoAdvance = true
            rig.driver.enter(c1, .tapped)
            rig.runner.report(c1.id, outcome)

            XCTAssertEqual(rig.calls, calls, name)
            XCTAssertEqual(rig.host.vetoAsks, 0, "\(name): the gate stays armed for the next natural end")
            XCTAssertEqual(rig.driver.playingRowId, "ultra-moment:c2", name)
        }
    }

    func test_withoutDriftOff_aNaturalEndContinuesAsBefore() throws {
        // The control: the gate answers "advance", so this is `test_tapped_thenAnEpisode_returnsAOnce_thenPlaysB`, plus one ask.
        let c1 = try clip("c1")
        let rig = makeRig(rows: [c1, episode("B")], parkedOnPlay: parkedA())
        rig.driver.enter(c1, .tapped)
        rig.runner.report(c1.id, .done)

        XCTAssertEqual(rig.calls, [
            "play c1", "dropRowLocally c1", "endSession(restoringParked: false)", "returnParked A", "playEpisodeRow B",
        ])
        XCTAssertEqual(rig.runner.endedSessions, [false])
        XCTAssertEqual(rig.host.returned, [parkedA()], "A comes back with its position, once")
        XCTAssertEqual(rig.host.vetoAsks, 1, "a natural end asks the DriftOff gate once")
        assertCleared(rig)
    }

    func test_aLowerRowTapped_continuesWithTheHead() throws {
        // The advance takes the head of Up Next, never the row below the one that played.
        let cases: [(name: String, build: () throws -> [QueueItem], tapped: String, nextCalls: [String])] = [
            ("the head is a clip row", { [try self.clip("c1"), self.episode("B"), try self.clip("c3"), self.episode("C")] }, "c3",
             ["play c3", "dropRowLocally c3", "play c1"]),
            ("the head is an episode", { [self.episode("B"), try self.clip("c3"), self.episode("C")] }, "c3",
             ["play c3", "dropRowLocally c3", "endSession(restoringParked: false)", "returnParked A", "playEpisodeRow B"]),
        ]
        for (name, build, tapped, expected) in cases {
            let rows = try build()
            let row = try XCTUnwrap(rows.first { $0.id == "ultra-moment:\(tapped)" })
            let rig = makeRig(rows: rows, parkedOnPlay: parkedA())
            rig.driver.enter(row, .tapped)
            rig.runner.report(row.id, .done)
            XCTAssertEqual(rig.calls, expected, name)
        }
    }

    func test_next_removesTheRow_withNoDoneMark_thenContinues() throws {
        let c1 = try clip("c1")
        let c2 = try clip("c2")
        let rig = makeRig(rows: [c1, c2], parkedOnPlay: parkedA())
        rig.driver.enter(c1, .tapped)
        rig.runner.report(c1.id, .next)

        XCTAssertEqual(rig.calls, ["play c1", "removeClipRow c1", "play c2"],
                       "Next removes the row as the removal path does; the local drop after a done mark is not used")
        XCTAssertEqual(rig.driver.playingRowId, c2.id)
        XCTAssertEqual(rig.driver.parked, parkedA())
    }

    func test_done_forARowTheListenerAlreadyRemoved_dropsNothing_andStillContinues() throws {
        let c1 = try clip("c1")
        let c2 = try clip("c2")
        let rig = makeRig(rows: [c1, c2])
        rig.driver.enter(c1, .automatic(autoPlay: true))
        rig.host.upNextRows.removeAll { $0.id == c1.id }
        rig.runner.report(c1.id, .done)

        XCTAssertEqual(rig.calls, ["beginSessionLeavingCurrent", "play c1", "play c2"])
    }

    func test_stopped_keepsTheRow_andContinuesNothing() throws {
        let c1 = try clip("c1")
        let c2 = try clip("c2")
        let b = episode("B")
        let rig = makeRig(rows: [c1, c2, b], parkedOnPlay: parkedA())
        rig.driver.enter(c1, .tapped)
        rig.runner.report(c1.id, .stopped)

        XCTAssertEqual(rig.calls, ["play c1"], "the engine already restored A: the driver does nothing more")
        XCTAssertEqual(rig.host.upNextRows.map(\.id), [c1.id, c2.id, b.id], "the row stays, not done")
        assertCleared(rig)
        assertOutsideASession(rig, entering: c2)
    }

    func test_aScreenRunOverAnUpNextRun_dropsParked_andReturnsNothing() throws {
        let c1 = try clip("c1")
        let c2 = try clip("c2")
        let b = episode("B")
        let rig = makeRig(rows: [c1, c2, b], parkedOnPlay: parkedA())
        rig.driver.enter(c1, .tapped)
        rig.runner.report(c1.id, .superseded(by: .screen))

        XCTAssertEqual(rig.calls, ["play c1"], "the screen run keeps the stash: its end restores A")
        XCTAssertTrue(rig.host.returned.isEmpty)
        XCTAssertEqual(rig.host.upNextRows.map(\.id), [c1.id, c2.id, b.id])
        assertCleared(rig)
        assertOutsideASession(rig, entering: c2)
    }

    /// The driver has left its session: the next automatic entry begins a new one.
    private func assertOutsideASession(_ rig: Rig, entering row: QueueItem,
                                       file: StaticString = #filePath, line: UInt = #line) {
        let before = rig.calls.count
        rig.driver.enter(row, .automatic(autoPlay: true))
        XCTAssertEqual(Array(rig.calls.dropFirst(before)), ["beginSessionLeavingCurrent", "play \(Self.short(row.id))"],
                       "a new automatic entry starts a session of its own", file: file, line: line)
    }

    func test_playingBOverTheRun_returnsA_unlessBIsA() throws {
        let cases: [(name: String, playedId: String, returned: Int)] = [
            ("B is another episode", "B", 1),
            ("B is A itself", "A", 0),
        ]
        for (name, playedId, returned) in cases {
            let c1 = try clip("c1")
            let rig = makeRig(rows: [c1, episode("B")], parkedOnPlay: parkedA())
            rig.driver.enter(c1, .tapped)
            rig.runner.report(c1.id, .replacedByEpisode(itemId: playedId))

            XCTAssertEqual(rig.host.returned.count, returned, name)
            XCTAssertEqual(rig.calls, returned == 1 ? ["play c1", "returnParked A"] : ["play c1"],
                           "\(name): the engine already ended the session and is playing B, so nothing else is asked of it")
            XCTAssertEqual(rig.host.upNextRows.first(where: { $0.id == c1.id })?.id, c1.id, "\(name): the row stays")
            assertCleared(rig)
        }
    }

    func test_keptListening_dropsTheRow_andContinuesNothing() throws {
        let c1 = try clip("c1")
        let c2 = try clip("c2")
        let rig = makeRig(rows: [c1, c2, episode("B")], parkedOnPlay: parkedA())
        rig.driver.enter(c1, .tapped)
        rig.runner.report(c1.id, .keptListening)

        XCTAssertEqual(rig.calls, ["play c1", "dropRowLocally c1"],
                       "the UI plays the episode as a tapped play, which re-queues A itself")
        XCTAssertTrue(rig.host.returned.isEmpty, "the driver does not return A: the tapped play does")
        assertCleared(rig)
    }

    // MARK: - Stale reports

    func test_anOutcomeForARowTheDriverIsNotPlaying_changesNothing() throws {
        // The run player reports each run exactly once, so a report for any other row is a late or duplicate one. The driver
        // ignores it: acting on it would drop, remove or continue from a row that is not the one that played.
        let c1 = try clip("c1")
        let c2 = try clip("c2")
        let b = episode("B")
        let rig = makeRig(rows: [c1, c2, b], parkedOnPlay: parkedA())
        rig.driver.enter(c1, .tapped)

        let outcomes: [UltraUpNextOutcome] = [
            .done, .next, .failed, .stopped, .keptListening, .superseded(by: .screen),
            .superseded(by: .upNext(rowId: c2.id)), .replacedByEpisode(itemId: "B"),
        ]
        for outcome in outcomes {
            rig.runner.report(c2.id, outcome)
            XCTAssertEqual(rig.calls, ["play c1"], "\(outcome) for a row that does not play is ignored")
            XCTAssertEqual(rig.driver.playingRowId, c1.id, "\(outcome)")
            XCTAssertEqual(rig.driver.parked, parkedA(), "\(outcome)")
            XCTAssertTrue(rig.driver.returnsA, "\(outcome)")
            XCTAssertTrue(rig.driver.failedRowIds.isEmpty, "\(outcome)")
            XCTAssertEqual(rig.host.upNextRows.map(\.id), [c1.id, c2.id, b.id], "\(outcome)")
        }

        // The run that does play is still heard, and once the driver has cleared, a late report for it is ignored too.
        rig.runner.report(c1.id, .stopped)
        assertCleared(rig)
        for outcome in outcomes + [.done] {
            rig.runner.report(c1.id, outcome)
        }
        XCTAssertEqual(rig.calls, ["play c1"], "a report after the driver cleared changes nothing")
        XCTAssertEqual(rig.host.upNextRows.map(\.id), [c1.id, c2.id, b.id])
        assertCleared(rig)
    }

    // MARK: - Reporting order

    /// Calls that load, end or start something in the engine.
    private func engineCalls(_ calls: [String]) -> [String] {
        calls.filter {
            $0.hasPrefix("play ") || $0.hasPrefix("endSession") || $0.hasPrefix("playEpisodeRow")
                || $0.hasPrefix("beginSessionLeavingCurrent")
        }
    }

    func test_outcomesReportedBeforeTheRunActs_neverReenterTheEngine() throws {
        // The run player reports these BEFORE it acts, so a play or an end of the session from inside the report would race it.
        let outcomes: [UltraUpNextOutcome] = [
            .stopped, .keptListening, .superseded(by: .screen), .superseded(by: .upNext(rowId: "ultra-moment:c2")),
            .replacedByEpisode(itemId: "B"),
        ]
        for outcome in outcomes {
            let c1 = try clip("c1")
            let rig = makeRig(rows: [c1, try clip("c2"), episode("B")], parkedOnPlay: parkedA())
            rig.driver.enter(c1, .tapped)
            rig.runner.report(c1.id, outcome)
            XCTAssertEqual(engineCalls(rig.trace.whileReporting), [], "\(outcome)")
        }
    }

    func test_outcomesReportedAfterTheRunResets_mayContinueSynchronously() throws {
        // The control for the test above: these three come after the run player's own reset, and continuing from them plays
        // the next row from inside the report. If this stopped holding, the detector above would be blind.
        let outcomes: [UltraUpNextOutcome] = [.done, .next, .failed]
        for outcome in outcomes {
            let c1 = try clip("c1")
            let rig = makeRig(rows: [c1, try clip("c2")], parkedOnPlay: parkedA())
            rig.driver.enter(c1, .tapped)
            rig.runner.report(c1.id, outcome)
            XCTAssertTrue(rig.trace.whileReporting.contains("play c2"), "\(outcome)")
        }
    }

    // MARK: - Failures

    func test_aFailedRow_isSkippedForTheRestOfTheSession() throws {
        let c1 = try clip("c1")
        let c2 = try clip("c2")
        let c3 = try clip("c3")
        let rig = makeRig(rows: [c1, c2, c3], parkedOnPlay: parkedA())
        rig.driver.enter(c1, .tapped)
        rig.runner.report(c1.id, .failed)

        XCTAssertEqual(rig.calls, ["play c1", "announceClipCannotPlay", "play c2"], "announced, and the advance goes on")
        XCTAssertEqual(rig.driver.failedRowIds, [c1.id])
        XCTAssertEqual(rig.host.upNextRows.map(\.id), [c1.id, c2.id, c3.id], "the failed row stays in Up Next, not done")

        rig.runner.report(c2.id, .done)   // c1 is the head again, but it failed in this session
        XCTAssertEqual(Array(rig.calls.dropFirst(3)), ["dropRowLocally c2", "play c3"])
        rig.runner.report(c3.id, .done)    // only the failed row is left
        XCTAssertEqual(Array(rig.calls.dropFirst(5)), ["dropRowLocally c3", "endSession(restoringParked: true)"])
        assertCleared(rig)

        // A new session tries it again.
        rig.driver.enter(c1, .automatic(autoPlay: true))
        XCTAssertEqual(Array(rig.calls.suffix(2)), ["beginSessionLeavingCurrent", "play c1"])
    }

    func test_forgetFailure_letsTheAdvancePlayTheRowAgain_inTheSameSession() throws {
        let c1 = try clip("c1")
        let c2 = try clip("c2")
        let c3 = try clip("c3")
        let rig = makeRig(rows: [c1, c2, c3], parkedOnPlay: parkedA())
        rig.driver.enter(c1, .tapped)
        rig.runner.report(c1.id, .failed)   // c2 plays now, and c1 is passed over
        XCTAssertEqual(rig.calls, ["play c1", "announceClipCannotPlay", "play c2"])

        rig.driver.forgetFailure(of: c1.id)
        XCTAssertTrue(rig.driver.failedRowIds.isEmpty, "the row is no longer marked as one that cannot play")

        rig.runner.report(c2.id, .done)
        XCTAssertEqual(Array(rig.calls.dropFirst(3)), ["dropRowLocally c2", "play c1"],
                       "c1 is the head again and is no longer passed over")
    }

    func test_threeFailuresInARow_stopTheAdvance_restoringA() throws {
        let rows = [try clip("c1"), try clip("c2"), try clip("c3"), try clip("c4"), episode("B")]
        let rig = makeRig(rows: rows, parkedOnPlay: parkedA())
        rig.driver.enter(rows[0], .tapped)
        rig.runner.report(rows[0].id, .failed)
        rig.runner.report(rows[1].id, .failed)
        XCTAssertEqual(rig.driver.failedRowIds, [rows[0].id, rows[1].id])
        rig.runner.report(rows[2].id, .failed)

        XCTAssertEqual(rig.calls, [
            "play c1", "announceClipCannotPlay", "play c2", "announceClipCannotPlay", "play c3",
            "announceClipCannotPlay", "endSession(restoringParked: true)",
        ], "the third failure ends the session with A restored: no c4, no B")
        XCTAssertEqual(rig.host.upNextRows.map(\.id), rows.map(\.id), "nothing was removed")
        XCTAssertEqual(rig.runner.endedSessions, [true], "the runner applies its resume rule after the failure cap")
        assertCleared(rig)
    }

    func test_aSuccessBetweenFailures_resetsTheFailureCount() throws {
        let c1 = try clip("c1")
        let c2 = try clip("c2")
        let c3 = try clip("c3")
        let c4 = try clip("c4")
        let rig = makeRig(rows: [c1, c2, c3, c4, episode("B")], parkedOnPlay: parkedA())
        rig.driver.enter(c1, .tapped)
        rig.runner.report(c1.id, .failed)   // 1
        rig.runner.report(c2.id, .next)     // c2 played: the count restarts
        rig.runner.report(c3.id, .failed)   // 1
        rig.runner.report(c4.id, .failed)   // 2: only two in a row

        XCTAssertEqual(Array(rig.calls.suffix(3)), ["endSession(restoringParked: false)", "returnParked A", "playEpisodeRow B"],
                       "the advance went on to the episode")
    }

    func test_disabledStore_withSeveralClipRows_terminates() throws {
        // Clip rows can sit in Up Next while Ultra is off. An automatic entry cannot play any of them, so it must not loop.
        let announce = "announceClipCannotPlay"
        let cases: [(name: String, rows: () throws -> [QueueItem], expected: [String])] = [
            ("five clip rows: the third failure ends it",
             { try (1...5).map { try self.clip("c\($0)") } },
             ["beginSessionLeavingCurrent", announce, announce, announce, "endSession(restoringParked: true)"]),
            ("two clip rows: nothing playable is left",
             { try (1...2).map { try self.clip("c\($0)") } },
             ["beginSessionLeavingCurrent", announce, announce, "endSession(restoringParked: true)"]),
            ("two clip rows then an episode: the episode plays",
             { [try self.clip("c1"), try self.clip("c2"), self.episode("B")] },
             ["beginSessionLeavingCurrent", announce, announce, "endSession(restoringParked: false)", "playEpisodeRow B"]),
        ]
        for (name, rows, expected) in cases {
            let rows = try rows()
            let rig = makeRig(rows: rows, enabled: false)
            rig.driver.enter(rows[0], .automatic(autoPlay: true))

            XCTAssertEqual(rig.calls, expected, name)
            XCTAssertTrue(rig.runner.plays.isEmpty, "\(name): nothing is played")
            assertCleared(rig)
        }
    }

    func test_theStoreDisabledMidSession_endsAfterThreeFailures_restoringA() throws {
        let rows = [try clip("c1"), try clip("c2"), try clip("c3"), try clip("c4")]
        let rig = makeRig(rows: rows, parkedOnPlay: parkedA())
        rig.driver.enter(rows[0], .tapped)
        rig.host.isUltraEnabled = false
        rig.runner.report(rows[0].id, .done)

        let announce = "announceClipCannotPlay"
        XCTAssertEqual(rig.calls, ["play c1", "dropRowLocally c1", announce, announce, announce, "endSession(restoringParked: true)"])
        assertCleared(rig)
    }

    // MARK: - An episode Next left at the top

    /// Next onto a clip row from an episode heard for 30 s or more leaves that
    /// episode at the top of Up Next, above the run (`AudioManager.leftByNext`). When the run ends, by playing out or by Next
    /// inside it, what follows is the first episode BELOW it: a left episode is never auto-played, as Next and the end of an
    /// episode never play one. With only left rows below, the session ends with nothing playing and the left episode waits at the
    /// top (the current default).
    func test_automatic_aRunThatEnds_passesALeftEpisode_andPlaysTheRowBelowIt_table() throws {
        let rows: [(name: String, upNext: [String], outcome: UltraUpNextOutcome, calls: [String])] = [
            ("the clip plays out: B, below A, plays", ["A", "c1", "B"], .done,
             ["dropRowLocally c1", "endSession(restoringParked: false)", "playEpisodeRow B"]),
            ("Next inside the run: B, below A, plays", ["A", "c1", "B"], .next,
             ["removeClipRow c1", "endSession(restoringParked: false)", "playEpisodeRow B"]),
            ("EDGE: only left rows below: the session ends and nothing plays", ["A", "c1"], .done,
             ["dropRowLocally c1", "endSession(restoringParked: true)"]),
        ]
        for row in rows {
            let c1 = try clip("c1")
            let rig = makeRig(rows: row.upNext.map { $0 == "c1" ? c1 : episode($0) })
            rig.host.leftIds = ["A"]
            rig.driver.enter(c1, .automatic(autoPlay: true))
            XCTAssertEqual(rig.calls, ["beginSessionLeavingCurrent", "play c1"], "\(row.name): precondition")

            rig.runner.report(c1.id, row.outcome)

            XCTAssertEqual(Array(rig.calls.dropFirst(2)), row.calls, row.name)
            XCTAssertEqual(rig.host.upNextRows.map(\.id), ["A"], "\(row.name): A waits at the top, never auto-played")
            assertCleared(rig)
        }
    }
}
