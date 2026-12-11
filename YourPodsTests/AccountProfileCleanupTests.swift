import XCTest
@testable import YourPods

@MainActor
final class AccountProfileCleanupTests: XCTestCase {
    private enum Refused: Error { case localWrite, remoteRequest }

    func test_remoteSuccessSurvivesLocalFailure_andRetriesOnlyTheUnfinishedPhase() async throws {
        for failure in ["local-write", "local-cancellation", "remote-rejection"] {
            let recovery = AccountProfileCleanup()
            var remoteRequests = 0
            var localAttempts = 0
            var acknowledged = false
            if failure == "remote-rejection" {
                do {
                    try await recovery.performRemote { remoteRequests += 1; throw Refused.remoteRequest }
                    XCTFail("server rejection must propagate")
                } catch {}
                XCTAssertFalse(recovery.needsLocalCleanup)
                XCTAssertFalse(recovery.isComplete)
                do { try await recovery.finishLocal { localAttempts += 1 } } catch {}
                XCTAssertEqual(localAttempts, 0, "failed server operation must leave the local profile intact")
            }
            try await recovery.performRemote { remoteRequests += 1 }
            XCTAssertTrue(recovery.needsLocalCleanup, failure)
            if failure != "remote-rejection" {
                do {
                    try await recovery.finishLocal {
                        localAttempts += 1
                        if failure == "local-cancellation" { throw CancellationError() }
                        throw Refused.localWrite
                    }
                    XCTFail("failed device cleanup cannot claim completion")
                } catch {}
                XCTAssertTrue(recovery.needsLocalCleanup, "remote success survives local failure: \(failure)")
                XCTAssertFalse(recovery.isComplete)
            }
            // The user retries after sign-out/revocation. No repeated irreversible server request is allowed.
            try await recovery.performRemote { remoteRequests += 1 }
            XCTAssertEqual(remoteRequests, failure == "remote-rejection" ? 2 : 1)
            let gate = DownloadTestGate()
            let entered = expectation(description: "local cleanup retry entered")
            let retry = Task {
                try await recovery.finishLocal {
                    localAttempts += 1
                    entered.fulfill()
                    await gate.wait()
                    try Task.checkCancellation()
                }
                acknowledged = recovery.isComplete
            }
            let reached = await XCTWaiter.fulfillment(of: [entered], timeout: 2)
            XCTAssertEqual(reached, .completed)
            XCTAssertTrue(recovery.needsLocalCleanup)
            XCTAssertFalse(recovery.isComplete)
            XCTAssertFalse(acknowledged, "no dismiss/saved acknowledgement while local receipt is parked")
            await gate.open()
            try await retry.value
            XCTAssertTrue(acknowledged)
            XCTAssertTrue(recovery.isComplete)
            XCTAssertFalse(recovery.needsLocalCleanup)
            XCTAssertEqual(localAttempts, failure == "remote-rejection" ? 1 : 2)
            try await recovery.performRemote { remoteRequests += 1 }
            try await recovery.finishLocal { localAttempts += 1 }
            XCTAssertEqual(remoteRequests, failure == "remote-rejection" ? 2 : 1)
            XCTAssertEqual(localAttempts, failure == "remote-rejection" ? 1 : 2,
                "a completed cleanup is not repeated by a second OK tap")
        }
    }
}
