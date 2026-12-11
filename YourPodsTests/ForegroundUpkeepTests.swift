// YourPodsTests/ForegroundUpkeepTests.swift
import XCTest
@testable import YourPods

/// The come-forward upkeep: a failed Up Next restore is retried and held
/// protected downloads resume, on iOS from `.active` and on the Mac from `applicationDidBecomeActive`.
@MainActor
final class ForegroundUpkeepTests: XCTestCase {
    func test_run_retriesRestoration_whenItFailed_andAlwaysResumesDownloads() {
        var retries = 0, resumes = 0
        ForegroundUpkeep.run(queueRestorationFailed: { true }, retryQueueRestoration: { retries += 1 }, resumeProtectedDownloads: { resumes += 1 })
        XCTAssertEqual(retries, 1); XCTAssertEqual(resumes, 1)
    }

    func test_run_doesNotRetry_whenRestorationDidNotFail() {
        var retries = 0, resumes = 0
        ForegroundUpkeep.run(queueRestorationFailed: { false }, retryQueueRestoration: { retries += 1 }, resumeProtectedDownloads: { resumes += 1 })
        XCTAssertEqual(retries, 0); XCTAssertEqual(resumes, 1)
    }

    /// Proves only that `run` re-reads the state on each call. Production's retry flips the state later, inside a
    /// `Task`; what stops a second come-forward from starting a second load is `AudioManager.beginQueueRestoration`'s
    /// `guard queueBootstrap == nil`, backed by `QueueSnapshotStore.load()` joining an in-flight load
    /// (QueueSnapshotStoreTests.test_twoBackToBackRetriesFromFailed_loadTheStoreOnce).
    func test_run_readsTheRestorationStateOnEachCall() {
        var failed = true, retries = 0
        let run = { ForegroundUpkeep.run(queueRestorationFailed: { failed }, retryQueueRestoration: { retries += 1; failed = false }, resumeProtectedDownloads: {}) }
        run(); run()
        XCTAssertEqual(retries, 1)
    }

    /// Both platforms go through the one function, so neither can drift from the other again.
    func test_bothPlatformsCallTheSharedFunction() throws {
        let app = try source("YourPods/YourPods/YourPodsApp.swift")
        let delegate = try source("YourPods/YourPods/Mac/MacAppDelegate.swift")
        let mac = try source("YourPods/YourPods/Mac/MacForegroundUpkeep.swift")
        XCTAssertEqual(app.components(separatedBy: "ForegroundUpkeep.run(").count - 1, 1)
        XCTAssertFalse(app.contains("if audioManager.queueRestorationState == .failed {"), "the .active branch decides through ForegroundUpkeep.run")
        XCTAssertEqual(app.components(separatedBy: "audioManager.retryQueueRestoration()").count - 1, 1, "only as the closure handed to ForegroundUpkeep.run")
        XCTAssertEqual(app.components(separatedBy: "downloadManager.resumePendingProtectedDownloads()").count - 1, 1, "only as the closure handed to ForegroundUpkeep.run")
        XCTAssertTrue(delegate.contains("MacForegroundUpkeep.appDidBecomeActive()"))
        XCTAssertTrue(mac.contains("ForegroundUpkeep.run("))
        XCTAssertTrue(mac.contains("shouldRun(isTestHost: MacForegroundSync.isTestHost)"),
                      "a hosted Mac test run is the developer's real app: the upkeep must not start real downloads there")
    }

    // MARK: - Helpers

    private func source(_ path: String) throws -> String {
        try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(path), encoding: .utf8)
    }
}
