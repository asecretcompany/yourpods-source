// YourPodsTests/BackgroundActivityRunTests.swift
import XCTest
import os
@testable import YourPods

/// One scheduled background refresh on the Mac. The system's "defer" request is
/// polled, so it must reach the running sync as cancellation (awaiting a `Task`'s
/// value doesn't propagate cancellation). Shared code, so the iOS suite tests it.
@MainActor
final class BackgroundActivityRunTests: XCTestCase {
    func test_aDeferBeforeTheStart_neverSyncs() async {
        let syncs = OSAllocatedUnfairLock(initialState: 0)
        let outcome = await BackgroundActivityRun.run(
            shouldDefer: { true },
            poll: { await Task.yield() },
            sync: { syncs.withLock { $0 += 1 } })
        XCTAssertEqual(outcome, .deferred)
        XCTAssertEqual(syncs.withLock { $0 }, 0)
    }

    func test_noDefer_finishesTheSync() async {
        let syncs = OSAllocatedUnfairLock(initialState: 0)
        let outcome = await BackgroundActivityRun.run(
            shouldDefer: { false },
            poll: { await Task.yield() },
            sync: { syncs.withLock { $0 += 1 } })
        XCTAssertEqual(outcome, .finished)
        XCTAssertEqual(syncs.withLock { $0 }, 1)
    }

    /// A sync already in flight covers this run. Starting one would join it, and a later defer would
    /// then cancel the user's own sync. Nothing runs, and nothing polls.
    func test_skip_startsNothing_andNeverReadsShouldDefer() async {
        let syncs = OSAllocatedUnfairLock(initialState: 0)
        let deferReads = OSAllocatedUnfairLock(initialState: 0)
        let outcome = await BackgroundActivityRun.run(
            skip: { true },
            shouldDefer: {
                deferReads.withLock { $0 += 1 }
                return false
            },
            poll: { await Task.yield() },
            sync: { syncs.withLock { $0 += 1 } })
        XCTAssertEqual(outcome, .skipped)
        XCTAssertEqual(syncs.withLock { $0 }, 0, "a skipped run started a sync")
        XCTAssertEqual(deferReads.withLock { $0 }, 0, "a skipped run read shouldDefer")
    }

    func test_aDeferMidSync_cancelsTheSync_andReportsDeferred() async {
        let deferNow = OSAllocatedUnfairLock(initialState: false)
        let sawCancel = OSAllocatedUnfairLock(initialState: false)
        let outcome = await BackgroundActivityRun.run(
            shouldDefer: { deferNow.withLock { $0 } },
            poll: { await Task.yield() },
            sync: {
                deferNow.withLock { $0 = true }    // the system asks to defer once the sync runs
                var spins = 0
                while !Task.isCancelled && spins < 5_000 {
                    await Task.yield()
                    spins += 1
                }
                sawCancel.withLock { $0 = Task.isCancelled }
            })
        XCTAssertEqual(outcome, .deferred)
        XCTAssertTrue(sawCancel.withLock { $0 }, "the defer never reached the sync as cancellation")
    }

    /// A defer that arrives once the sync is done must not relabel it: the outcome comes from the
    /// sync, not from what the watcher saw last.
    func test_aDeferAfterTheSyncFinished_stillReportsFinished() async {
        let deferNow = OSAllocatedUnfairLock(initialState: false)
        let outcome = await BackgroundActivityRun.run(
            shouldDefer: { deferNow.withLock { $0 } },
            poll: { await Task.yield() },
            sync: {
                for _ in 0..<3 { await Task.yield() }
                deferNow.withLock { $0 = true }    // the system asks to defer as the sync ends
            })
        XCTAssertEqual(outcome, .finished)
    }

    /// Cancelling the call (not a defer) has to reach the sync too: awaiting a `Task`'s value
    /// doesn't propagate cancellation, so `run` forwards it itself.
    func test_cancellingTheRun_cancelsTheSync() async {
        let started = OSAllocatedUnfairLock(initialState: false)
        let sawCancel = OSAllocatedUnfairLock(initialState: false)
        let runTask = Task { @MainActor in
            await BackgroundActivityRun.run(
                shouldDefer: { false },
                poll: { await Task.yield() },
                sync: {
                    started.withLock { $0 = true }
                    var spins = 0
                    while !Task.isCancelled && spins < 5_000 {
                        await Task.yield()
                        spins += 1
                    }
                    sawCancel.withLock { $0 = Task.isCancelled }
                })
        }
        var waits = 0
        while !started.withLock({ $0 }) && waits < 5_000 {
            await Task.yield()
            waits += 1
        }
        XCTAssertTrue(started.withLock { $0 }, "the sync never started")
        runTask.cancel()
        let outcome = await runTask.value
        XCTAssertTrue(sawCancel.withLock { $0 }, "cancelling the run never reached the sync")
        XCTAssertEqual(outcome, .deferred)
    }
}
