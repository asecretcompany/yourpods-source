import XCTest
@testable import YourPods

@MainActor
private final class Recorder {
    var values: [Int] = []
    var allOnMainThread = true
    func record(_ value: Int) {
        values.append(value)
        allOnMainThread = allOnMainThread && Thread.isMainThread
    }
}

final class MainActorHopTests: XCTestCase {

    // MARK: - On the main thread: synchronous, so remote-command timing is unchanged

    @MainActor
    func test_onTheMainThread_runsBeforeReturning() {
        let recorder = Recorder()
        performOnMainActor { recorder.record(1) }
        XCTAssertEqual(recorder.values, [1], "On main, the body must run synchronously")
    }

    // MARK: - Off the main thread: never traps, runs on main, keeps call order

    @MainActor
    func test_offTheMainThread_runsOnMainInCallOrder() async {
        let recorder = Recorder()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                performOnMainActor { recorder.record(1) }
                performOnMainActor { recorder.record(2) }
                performOnMainActor { recorder.record(3); done.resume() }
            }
        }
        XCTAssertEqual(recorder.values, [1, 2, 3], "Rapid remote commands must keep their order")
        XCTAssertTrue(recorder.allOnMainThread)
    }
}
