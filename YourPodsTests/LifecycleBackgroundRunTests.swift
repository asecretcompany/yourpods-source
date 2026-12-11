import XCTest
import Foundation
@testable import YourPods

@MainActor
final class LifecycleBackgroundRunTests: XCTestCase {
    // Concurrency-safety: callbacks may run on any thread; all mutable state is protected by lock.
    private final class Leases: @unchecked Sendable {
        private let lock = NSLock()
        private var callbacks: [String: @Sendable () -> Void] = [:]
        private var ends: [String: Int] = [:]
        var synchronousExpiration = false
        var denied = false

        func acquire(_ name: String, _ expire: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)? {
            lock.lock()
            callbacks[name] = expire
            let expireNow = synchronousExpiration
            let decline = denied
            lock.unlock()
            if expireNow { expire() }
            if decline { return nil }
            return { [self] in
                lock.lock(); ends[name, default: 0] += 1; lock.unlock()
            }
        }
        func expire(_ name: String) {
            lock.lock(); let callback = callbacks[name]; lock.unlock()
            callback?()
        }
        func endCount(_ name: String) -> Int {
            lock.lock(); defer { lock.unlock() }; return ends[name, default: 0]
        }
    }

    @MainActor private final class Gate { var isOpen = false }

    func test_deniedOrSynchronouslyExpiredLease_startsNoWork() async {
        for denied in [true, false] {
            let leases = Leases()
            leases.denied = denied
            leases.synchronousExpiration = !denied
            var starts = 0
            let run = LifecycleBackgroundRun.start(name: "run", acquire: leases.acquire) { starts += 1 }
            await run.wait()
            XCTAssertEqual(starts, 0, "denied=\(denied)")
            XCTAssertEqual(leases.endCount("run"), denied ? 0 : 1)
        }
    }

    func test_normalCompletion_releasesOnce() async {
        let leases = Leases()
        var starts = 0
        let run = LifecycleBackgroundRun.start(name: "run", acquire: leases.acquire) { starts += 1 }
        await run.wait()
        leases.expire("run")
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(leases.endCount("run"), 1)
    }

    func test_expirationCancelsOnlyItsOwnRun_andStopsNextStage() async {
        for cancelBeforeReplacement in [false, true] {
            let leases = Leases()
            let gate = Gate()
            var startedA = false, startedB = false
            var cancelledA = false, cancelledB = false, nextStage = false
            let a = LifecycleBackgroundRun.start(name: "A", acquire: leases.acquire) {
                startedA = true
                while !gate.isOpen { await Task.yield() }
                cancelledA = Task.isCancelled
                guard !Task.isCancelled else { return }
                nextStage = true
            }
            while !startedA { await Task.yield() }
            if cancelBeforeReplacement { a.cancel() }
            let b = LifecycleBackgroundRun.start(name: "B", acquire: leases.acquire) {
                startedB = true
                while !gate.isOpen { await Task.yield() }
                cancelledB = Task.isCancelled
            }
            while !startedB { await Task.yield() }
            leases.expire("A")
            leases.expire("A")
            XCTAssertEqual(leases.endCount("A"), 1)
            gate.isOpen = true
            await a.wait()
            await b.wait()
            XCTAssertTrue(cancelledA)
            XCTAssertFalse(cancelledB)
            XCTAssertFalse(nextStage)
            XCTAssertEqual(leases.endCount("A"), 1)
            XCTAssertEqual(leases.endCount("B"), 1)
        }
    }
}
