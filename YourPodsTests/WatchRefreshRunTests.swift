import XCTest
@testable import YourPods

@MainActor
final class WatchRefreshRunTests: XCTestCase {
    @MainActor
    private final class Boundaries {
        var activation: (@MainActor (Bool) -> Void)?
        var deadline: (@MainActor () -> Void)?
        var reply: (@MainActor (WatchRefreshCoordinator.Queue?) -> Void)?
        var error: (@MainActor () -> Void)?
        var events: [String] = []
        var activated = true
        var reachable = true
        var context: WatchRefreshCoordinator.Queue? = nil

        func coordinator(latch: WatchRefreshCancellationLatch = WatchRefreshCancellationLatch()) -> WatchRefreshCoordinator {
            WatchRefreshCoordinator(
                waitForActivation: { self.activation = $0 },
                scheduleDeadline: { callback in self.deadline = callback; return {} },
                isActivated: { self.activated },
                readContext: { self.events.append("context"); return self.context },
                isReachable: { self.reachable },
                send: { reply, error in self.events.append("send"); self.reply = reply; self.error = error },
                apply: { queue in self.events.append("apply:\(queue.first?["id"] as? String ?? "")") },
                isCancelled: { !latch.begin() }
            )
        }
    }

    func test_deadlineThenReply_doesNotApplyLateQueue() {
        let b = Boundaries()
        let run = b.coordinator().start { b.events.append("complete") }
        b.activation?(true)
        b.deadline?()
        b.reply?([["id": "late"]])
        XCTAssertEqual(b.events, ["context", "send", "complete"])
        XCTAssertFalse(run.isActive)
    }

    func test_deadlineThenActivation_doesNotReadContextOrSend() {
        let b = Boundaries()
        b.context = [["id": "context"]]
        _ = b.coordinator().start { b.events.append("complete") }
        b.deadline?()
        b.activation?(true)
        XCTAssertEqual(b.events, ["complete"])
    }

    func test_reply_appliesBeforeCompletingExactlyOnce() {
        let b = Boundaries()
        _ = b.coordinator().start { b.events.append("complete") }
        b.activation?(true)
        b.reply?([["id": "fresh"]])
        b.error?()
        b.deadline?()
        XCTAssertEqual(b.events, ["context", "send", "apply:fresh", "complete"])
    }

    func test_cancellationAndError_eachCompleteOnce() {
        for useError in [false, true] {
            let b = Boundaries()
            let run = b.coordinator().start { b.events.append("complete") }
            b.activation?(true)
            if useError { b.error?() } else { run.cancel() }
            run.cancel()
            b.error?()
            XCTAssertEqual(b.events.filter { $0 == "complete" }.count, 1)
        }
    }

    func test_lateReplyFromPriorRun_doesNotAffectNextRun() {
        let a = Boundaries(), b = Boundaries()
        _ = a.coordinator().start { a.events.append("complete") }
        a.activation?(true)
        a.deadline?()
        let next = b.coordinator().start { b.events.append("complete") }
        b.activation?(true)
        a.reply?([["id": "old"]])
        XCTAssertEqual(a.events, ["context", "send", "complete"])
        XCTAssertEqual(b.events, ["context", "send"])
        XCTAssertTrue(next.isActive)
        b.reply?([["id": "new"]])
        XCTAssertEqual(b.events, ["context", "send", "apply:new", "complete"])
    }
    func test_cancellationBeforeInstallation_cancelsTheInstalledRun() {
        let cancellation = WatchRefreshCancellation()
        cancellation.cancel()
        let b = Boundaries()
        let run = b.coordinator().start { b.events.append("complete") }
        cancellation.install(run)
        b.activation?(true)
        XCTAssertEqual(b.events, ["complete"])
        XCTAssertFalse(run.isActive)
    }

    func test_synchronousDeadline_closesRunAndCancelsDeadlineWithoutStartingActivation() {
        var events: [String] = []
        let coordinator = WatchRefreshCoordinator(
            waitForActivation: { _ in events.append("activation") },
            scheduleDeadline: { callback in callback(); return { events.append("cancel deadline") } },
            isActivated: { true }, readContext: { nil }, isReachable: { true },
            send: { _, _ in }, apply: { _ in }
        )
        let run = coordinator.start { events.append("complete") }
        XCTAssertEqual(events, ["complete", "cancel deadline"])
        XCTAssertFalse(run.isActive)
    }

    func test_cancelledEntry_doesNotActivateOrStartRefresh() {
        let latch = WatchRefreshCancellationLatch()
        latch.cancel()
        var events: [String] = []
        WatchRefreshEntry.start(latch: latch, cancelled: { events.append("complete") }) {
            events.append("activate")
        }
        XCTAssertEqual(events, ["complete"])
    }

    func test_cancelledLatchBeforeQueuedActivation_stopsSessionWorkAndCompletesOnce() {
        let latch = WatchRefreshCancellationLatch()
        let cancellation = WatchRefreshCancellation()
        let b = Boundaries()
        b.context = [["id": "context"]]
        let run = b.coordinator(latch: latch).start { b.events.append("complete") }
        cancellation.install(run)
        latch.cancel()
        b.activation?(true)
        cancellation.cancel()
        XCTAssertEqual(b.events, ["complete"])
        XCTAssertFalse(run.isActive)
    }

    func test_cancelledLatchBeforeQueuedReply_doesNotApplyAndCompletesOnce() {
        let latch = WatchRefreshCancellationLatch()
        let cancellation = WatchRefreshCancellation()
        let b = Boundaries()
        let run = b.coordinator(latch: latch).start { b.events.append("complete") }
        cancellation.install(run)
        b.activation?(true)
        latch.cancel()
        b.reply?([["id": "late"]])
        cancellation.cancel()
        XCTAssertEqual(b.events, ["context", "send", "complete"])
        XCTAssertFalse(run.isActive)
    }

}
