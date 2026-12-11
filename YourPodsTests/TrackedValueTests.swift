import XCTest
import Observation
@testable import YourPods

/// `TrackedValue` is how the transcript reader and the episode sheet hold the source inputs: a view that re-renders on every
/// playback tick reads its stored `value`, and the computation behind it runs only when something it read changes (plan 3,
/// review #7). The counting seam is `computeCount`; the positive control in each test is a real change that must recompute.
@MainActor
final class TrackedValueTests: XCTestCase {

    /// Stands in for the settings and the store: what the computation reads.
    @Observable @MainActor final class FakeSources {
        var global: String?
        /// Read by the computation but not part of its answer, so a change here recomputes to an equal value.
        var unrelatedRevision = 0
        init(global: String? = nil) { self.global = global }
    }

    /// Stands in for the player: it changes twice a second and no computation reads it.
    @Observable @MainActor final class FakePlayback {
        var position: TimeInterval = 0
    }

    /// Counts the times a `withObservationTracking` `onChange` fired.
    // Concurrency-safety: `onChange` is `@Sendable` and may run on any thread, but the tests mutate and read `count` on the main
    // actor, and read it only after the mutation that fires `onChange` has returned.
    private final class FireCounter: @unchecked Sendable { var count = 0 }

    private static func inputs(_ global: String?) -> TranscriptSourceInputs {
        TranscriptSourceInputs(episodeChoice: nil, podcastOverride: nil, global: global, ultraURL: nil)
    }

    /// Yields to the main actor, up to 200 times, until `done()`. The hop an `onChange` makes is one task, so a recompute that
    /// is going to happen has happened well inside the bound; one that is not going to happen costs the full 200 yields.
    private func pollUntil(_ done: @MainActor () -> Bool) async {
        for _ in 0..<200 where !done() { await Task.yield() }
    }

    func test_aPositionTick_doesNotRecompute_andARealChangeDoes() async {
        let sources = FakeSources()
        let playback = FakePlayback()
        let tracked = TrackedValue<TranscriptSourceInputs>()
        tracked.track { Self.inputs(sources.global) }
        XCTAssertEqual(tracked.computeCount, 1, "tracking computes once, now")

        for _ in 0..<20 {
            playback.position += 0.5
            _ = tracked.value   // what a body does on a render
            await Task.yield()
        }
        XCTAssertEqual(tracked.computeCount, 1, "twenty ticks and twenty renders: nothing was recomputed")

        sources.global = "publisher"
        await pollUntil { tracked.computeCount == 2 }
        XCTAssertEqual(tracked.computeCount, 2, "positive control: a real change recomputes, once")
        XCTAssertEqual(tracked.value?.global, "publisher")
    }

    func test_anEqualRecompute_leavesTheValueAlone_andANewTrackDropsTheOld() async {
        let first = FakeSources(global: "publisher")
        let tracked = TrackedValue<TranscriptSourceInputs>()
        tracked.track { _ = first.unrelatedRevision; return Self.inputs(first.global) }
        XCTAssertEqual(tracked.value, Self.inputs("publisher"), "precondition: the first computation is held")

        // A view that reads `value` is invalidated by an assignment to it, so an equal recompute must make none.
        let invalidations = FireCounter()
        withObservationTracking { _ = tracked.value } onChange: { invalidations.count += 1 }
        first.unrelatedRevision += 1
        await pollUntil { tracked.computeCount == 2 }
        XCTAssertEqual(tracked.computeCount, 2, "the computation read the revision, so it ran again")
        XCTAssertEqual(tracked.value, Self.inputs("publisher"), "and came out equal")
        XCTAssertEqual(invalidations.count, 0, "an equal recompute re-renders nothing")

        // Positive control for the counter above: it can only read 0 if it can read 1. The observation armed above is still
        // pending (an equal recompute assigns nothing, so it never fired), and a recompute that changes the value fires it once.
        first.global = "mine"
        await pollUntil { tracked.computeCount == 3 }
        XCTAssertEqual(tracked.value, Self.inputs("mine"), "the changed answer was assigned")
        XCTAssertEqual(invalidations.count, 1, "positive control: a recompute that changes the value invalidates a reader exactly once")

        // A new `track` replaces the old computation. The change below fires the old one's `onChange`, whose hop to the main
        // actor is still pending when `track` runs, so it is dropped when it arrives.
        let second = FakeSources(global: "ultra")
        first.global = "publisher"
        tracked.track { Self.inputs(second.global) }
        XCTAssertEqual(tracked.computeCount, 4, "tracking again computes now")
        await pollUntil { tracked.computeCount != 4 }
        XCTAssertEqual(tracked.computeCount, 4, "the old computation's pending recompute was dropped")
        XCTAssertEqual(tracked.value, Self.inputs("ultra"))
        first.global = "mine"
        await pollUntil { tracked.computeCount != 4 }
        XCTAssertEqual(tracked.computeCount, 4, "and what it read is no longer watched")
        second.global = "publisher"
        await pollUntil { tracked.computeCount == 5 }
        XCTAssertEqual(tracked.computeCount, 5, "positive control: the new computation is the live one")

        // `stop()` clears the value and ends tracking, a pending change included.
        second.global = "mine"
        tracked.stop()
        XCTAssertNil(tracked.value)
        await pollUntil { tracked.computeCount != 5 }
        XCTAssertEqual(tracked.computeCount, 5, "nothing recomputes after stop()")
        XCTAssertNil(tracked.value)
        second.global = "ultra"
        await pollUntil { tracked.computeCount != 5 }
        XCTAssertEqual(tracked.computeCount, 5)
    }

    /// The Swift 6.4 toolchain (SE-0470) warns `capture of non-Sendable type 'Value.Type' in an isolated closure` where `run`'s
    /// inner `Task` captures the generic parameter's metatype. The Mac clean-build gate fails on any production warning, so the
    /// constraint that clears it is pinned: both production users (`TranscriptSourceInputs`, `Int`) are `Sendable` already.
    func test_theGenericParameter_isSendable_soTheInnerTaskCaptureStaysWarningFree() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Utilities/TrackedValue.swift"), encoding: .utf8)
        let squeezed = source.filter { !$0.isWhitespace }
        XCTAssertTrue(squeezed.contains("finalclassTrackedValue<Value:Equatable&Sendable>{"),
                      "the class is declared `TrackedValue<Value: Equatable & Sendable>`")
        XCTAssertFalse(squeezed.contains("finalclassTrackedValue<Value:Equatable>{"), "and not the bare `Equatable` form")
    }

    /// A computation that answers nil holds no value, and it is still watched.
    func test_aComputationThatAnswersNil_holdsNoValue_andStillRecomputesWhenItsInputChanges() async {
        let sources = FakeSources()
        let tracked = TrackedValue<TranscriptSourceInputs>()
        tracked.track { sources.global.map { Self.inputs($0) } }
        XCTAssertNil(tracked.value)
        XCTAssertEqual(tracked.computeCount, 1)

        sources.global = "ultra"
        await pollUntil { tracked.computeCount == 2 }
        XCTAssertEqual(tracked.value, Self.inputs("ultra"))
        sources.global = nil
        await pollUntil { tracked.computeCount == 3 }
        XCTAssertNil(tracked.value, "an answer of nil replaces the old value")
    }
}
