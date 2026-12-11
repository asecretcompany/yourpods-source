import XCTest
import os
@testable import YourPods

final class TakeOnceHandlerTests: XCTestCase {

    func test_take_returnsTheHandlerOnce() {
        let box = TakeOnceHandler()
        let calls = OSAllocatedUnfairLock(initialState: 0)
        box.set { calls.withLock { $0 += 1 } }
        box.take()?()
        XCTAssertNil(box.take(), "A second take must find nothing")
        XCTAssertEqual(calls.withLock { $0 }, 1)
    }

    func test_EDGE_takeWithNothingSet_returnsNil() {
        XCTAssertNil(TakeOnceHandler().take())
    }

    func test_set_replacesThePreviousHandler() {
        let box = TakeOnceHandler()
        let which = OSAllocatedUnfairLock(initialState: "")
        box.set { which.withLock { $0 = "first" } }
        box.set { which.withLock { $0 = "second" } }
        box.take()?()
        XCTAssertEqual(which.withLock { $0 }, "second")
    }

    func test_setNil_clearsTheHandler() {
        let box = TakeOnceHandler()
        box.set { }
        box.set(nil)
        XCTAssertNil(box.take())
    }

    /// Scenario: the system's completion handler races the 10-second timeout.
    /// Exactly one taker may win, or watchOS sees the handler called twice.
    func test_Scenario_concurrentTakes_exactlyOneWins() {
        for _ in 0..<50 {
            let box = TakeOnceHandler()
            box.set { }
            let winners = OSAllocatedUnfairLock(initialState: 0)
            DispatchQueue.concurrentPerform(iterations: 16) { _ in
                if box.take() != nil { winners.withLock { $0 += 1 } }
            }
            XCTAssertEqual(winners.withLock { $0 }, 1)
        }
    }
}

// MARK: - gap1-2: a cold background refresh waits for WCSession activation

/// `WCSession.activate()` is asynchronous. A cold `.appRefresh` launch used to read `activationState` in the same
/// turn, found it `.notActivated`, and skipped the whole refresh. The gate lets the refresh wait for the
/// delegate's callback, bounded, and finish exactly once whichever of the two comes first.
final class WatchActivationGateTests: XCTestCase {

    /// Records each call of a handler.
    private final class Calls: @unchecked Sendable {
        // Concurrency-safety: guarded by the lock.
        private let results = OSAllocatedUnfairLock(initialState: [Bool]())
        func record(_ activated: Bool) { results.withLock { $0.append(activated) } }
        var all: [Bool] { results.withLock { $0 } }
    }

    func test_aWaiterRegisteredBeforeActivation_runsOnceWhenItCompletes() {
        let gate = WatchActivationGate()
        let calls = Calls()
        gate.whenCompleted { calls.record($0) }
        XCTAssertEqual(calls.all, [], "activation has not completed: the refresh must still be waiting")

        gate.markCompleted()
        gate.markCompleted()   // a second callback (re-activation) must not run it again

        XCTAssertEqual(calls.all, [true])
    }

    func test_aWaiterRegisteredAfterActivation_runsAtOnce() {
        let gate = WatchActivationGate()
        gate.markCompleted()
        let calls = Calls()
        gate.whenCompleted { calls.record($0) }
        XCTAssertEqual(calls.all, [true])
    }

    /// EDGE: an unreachable or unpaired iPhone must never stall the refresh: the timeout releases the waiter.
    func test_aTimeout_releasesTheWaiterWithFalse_andALateActivationDoesNotRunItAgain() {
        let gate = WatchActivationGate()
        let calls = Calls()
        let id = gate.whenCompleted { calls.record($0) }

        gate.timeOut(id)
        XCTAssertEqual(calls.all, [false])

        gate.markCompleted()
        gate.timeOut(id)
        XCTAssertEqual(calls.all, [false], "exactly once, however the two race")
    }

    func test_aTimeoutAfterActivation_isANoOp() {
        let gate = WatchActivationGate()
        let calls = Calls()
        let id = gate.whenCompleted { calls.record($0) }
        gate.markCompleted()
        gate.timeOut(id)
        XCTAssertEqual(calls.all, [true])
    }

    func test_eachWaiterIsReleasedIndependently() {
        let gate = WatchActivationGate()
        let first = Calls(), second = Calls()
        let firstId = gate.whenCompleted { first.record($0) }
        gate.whenCompleted { second.record($0) }

        gate.timeOut(firstId)
        gate.markCompleted()

        XCTAssertEqual(first.all, [false])
        XCTAssertEqual(second.all, [true])
    }

    /// Scenario: the activation callback (WatchConnectivity's queue) races the timeout (main). Exactly one wins.
    func test_Scenario_activationRacingTheTimeout_runsTheWaiterExactlyOnce() {
        for _ in 0..<50 {
            let gate = WatchActivationGate()
            let calls = Calls()
            let id = gate.whenCompleted { calls.record($0) }
            DispatchQueue.concurrentPerform(iterations: 2) { index in
                if index == 0 { gate.markCompleted() } else { gate.timeOut(id) }
            }
            XCTAssertEqual(calls.all.count, 1)
        }
    }

    /// One timer bounds the whole refresh, so the wait for activation must leave room for the iPhone's
    /// reply, and the deadline must stay under the 15 s background budget.
    func test_refreshTiming_leavesRoomForTheReply_andStaysUnderTheBudget() {
        XCTAssertLessThan(WatchRefreshTiming.activationWait, WatchRefreshTiming.deadline)
        XCTAssertLessThanOrEqual(WatchRefreshTiming.deadline, WatchBackgroundSessionConfig.backgroundRefreshTimeout)
        XCTAssertLessThan(WatchRefreshTiming.deadline, WatchBackgroundSessionConfig.backgroundRefreshBudget)
    }

    /// The watch has no test target, so this pins the wiring (a source scan, not behavior).
    func test_wiring_theRefreshWaitsForActivation_underOneTimer_andTheDelegateOpensTheGate() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let refresh = try String(contentsOf: root.appendingPathComponent("YourPodsWatch/BackgroundRefreshManager.swift"), encoding: .utf8)
        let start = try XCTUnwrap(refresh.range(of: "func handleRefresh("))
        let body = String(refresh[start.upperBound...])
        let timer = try XCTUnwrap(body.range(of: "asyncAfter(deadline: .now() + WatchRefreshTiming.deadline,"),
                                  "one timer must bound the activation wait and the iPhone round trip together")
        let wait = try XCTUnwrap(body.range(of: "whenActivated(timeout: WatchRefreshTiming.activationWait)"))
        let check = try XCTUnwrap(body.range(of: "activationState == .activated"))
        XCTAssertNotNil(timer)
        XCTAssertLessThan(wait.lowerBound, check.lowerBound,
                          "the activation check is supplied after the wait boundary")
        let coordinator = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Services/WatchRefreshRun.swift"), encoding: .utf8)
        let scheduling = try XCTUnwrap(coordinator.range(of: "run.installDeadlineCancellation(scheduleDeadline"))
        let activation = try XCTUnwrap(coordinator.range(of: "waitForActivation {"))
        XCTAssertLessThan(scheduling.lowerBound, activation.lowerBound, "the deadline starts before activation waiting")

        let manager = try String(contentsOf: root.appendingPathComponent("YourPodsWatch/WatchSessionManager.swift"), encoding: .utf8)
        let delegate = try XCTUnwrap(manager.range(of: "func session(_ session: WCSession, activationDidCompleteWith"))
        XCTAssertTrue(String(manager[delegate.upperBound...].prefix(600)).contains("activationGate.markCompleted()"))
    }
}
