import XCTest
@testable import YourPods

/// The launch order the gate depends on. Source guards, because `YourPodsApp.init`
/// cannot run in a unit test.
final class EntitlementLaunchWiringTests: XCTestCase {

    private func appSource() throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/YourPodsApp.swift")
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func offset(of needle: String, in source: String, file: StaticString = #filePath, line: UInt = #line) throws -> String.Index {
        try XCTUnwrap(source.range(of: needle)?.lowerBound, "missing in YourPodsApp.swift: \(needle)", file: file, line: line)
    }

    func test_launchStampsBeforeRewire_andAssignsTheGateBeforeRewire() throws {
        let source = try appSource()
        let gate = try offset(of: "podcast.syncAdmission = entitlements", in: source)
        let stamp = try offset(of: "entitlements.recordFirstLaunch(", in: source)
        let rewire = try offset(of: "SyncClientFactory.makeClient(for: active, authProvider: authProvider)", in: source)
        XCTAssertLessThan(gate, rewire, "the gate must be assigned before the launch rewire, or launch runs ungated")
        XCTAssertLessThan(stamp, rewire, "the first-launch record must exist before the rewire asks the gate")
    }

    func test_stampRunsOnlyWhereALaunchAttachesAProfile() throws {
        let source = try appSource()
        XCTAssertNotNil(source.range(of: "if attachesSyncProfile, defaultsReadable {\n            entitlements.recordFirstLaunch("),
                        "the Mac test host must not write the developer's real defaults")
    }

    /// The stamp is irreversible. Before the first unlock after a reboot `UserDefaults` reads return nothing, so
    /// stamping then would record a 26.9 syncing user as having no profile for good. Readability is asked of the
    /// store file (same default protection class as the defaults), never of the device's lock state: a background
    /// launch with the phone locked, after the first unlock, reads everything and must stamp. The Mac has no such
    /// window.
    func test_stampIsSkippedOnIOS_whileTheDefaultsAreUnreadable_judgedByTheFileNotTheLockState() throws {
        let source = try appSource()
        let check = try offset(of: "let defaultsReadable = liveStoreURL.map { StoreHealthProbe.storeIsReadable(storeURL: $0) } ?? false", in: source)
        let stamp = try offset(of: "entitlements.recordFirstLaunch(", in: source)
        XCTAssertLessThan(check, stamp, "readability must be read before the stamp")
        XCTAssertNil(source.range(of: "UIApplication.shared.isProtectedDataAvailable"),
                     "the device lock state is the wrong question: defaults are readable on a locked phone after the first unlock")
        XCTAssertNotNil(source.range(of: "#else\n        let defaultsReadable = liveStoreURL != nil\n        #endif"),
                        "a normal Mac launch has a durable store and must still stamp; the isolated test host has none")
        let durableBranch = try offset(of: "}, durable: {", in: source)
        let liveURL = try offset(of: "liveStoreURL = storeURL", in: source)
        XCTAssertLessThan(durableBranch, liveURL, "only durable composition supplies the live store URL")
        XCTAssertLessThan(liveURL, check, "readability uses the opened durable store")
        XCTAssertEqual(source.components(separatedBy: "liveStoreURL = storeURL").count - 1, 1)
        XCTAssertNotNil(source.range(of: "} else if attachesSyncProfile {\n            entitlements.deferFirstLaunchRecords()"),
                        "a skipped stamp must be remembered, and logged by the store, so the first foreground retries it")
    }

    /// A skipped stamp is retried in the same process: iOS suspends a background-launched app rather than
    /// killing it, so the user's first open resumes it and `App.init` does not run again. The retry sits in the
    /// `.active` branch ahead of the foreground sync, and only on iOS (the Mac never defers).
    func test_aDeferredStamp_retriesAtTheFirstSceneActive_beforeTheForegroundSync() throws {
        let source = try appSource()
        let phase = try offset(of: ".onChange(of: scenePhase, initial: false)", in: source)
        let active = try XCTUnwrap(source.range(of: "if newPhase == .active {", range: phase..<source.endIndex)?.lowerBound,
                                   "the .active branch")
        let iOSOnly = try XCTUnwrap(source.range(of: "#if os(iOS)", range: active..<source.endIndex)?.lowerBound)
        let retry = try XCTUnwrap(source.range(of: "entitlementStore.retryDeferredFirstLaunch(", range: active..<source.endIndex)?.lowerBound,
                                  "the .active branch must retry a deferred first-launch stamp")
        let foregroundSync = try XCTUnwrap(source.range(of: "bgService.foregroundAction(platform: platform)", range: active..<source.endIndex)?.lowerBound)
        XCTAssertLessThan(iOSOnly, retry, "the retry is iOS-only")
        XCTAssertLessThan(retry, foregroundSync, "the stamp must exist before the foreground sync asks the gate")
        XCTAssertNotNil(source.range(of: "isReadable: { StoreHealthProbe.storeIsReadable(storeURL: Self.modelStoreURL()) }"),
                        "the retry asks the same question the launch asked")
        XCTAssertNotNil(source.range(of: "hasSyncProfile: { ServerProfile.loadSaved().contains { !$0.isLocal } }"),
                        "the retry reads the saved profiles only after the defaults are readable")
        XCTAssertEqual(source.components(separatedBy: "entitlementStore.retryDeferredFirstLaunch(").count - 1, 1)
    }

    /// Pruning reads the saved profiles, so it shares the stamp's guard: before the first unlock they read as
    /// none, and an unguarded prune would forget every verdict.
    func test_pruneRunsAtLaunch_underTheStampsGuard_beforeTheRewire() throws {
        let source = try appSource()
        let stamp = try offset(of: "if attachesSyncProfile, defaultsReadable {", in: source)
        let prune = try offset(of: "entitlements.pruneAccountVerdicts()", in: source)
        let deferred = try offset(of: "} else if attachesSyncProfile {", in: source)
        let rewire = try offset(of: "SyncClientFactory.makeClient(for: active, authProvider: authProvider)", in: source)
        XCTAssertLessThan(stamp, prune)
        XCTAssertLessThan(prune, deferred, "the prune must sit inside the guarded branch, not the deferred one")
        XCTAssertLessThan(prune, rewire)
        XCTAssertEqual(source.components(separatedBy: "pruneAccountVerdicts()").count - 1, 1,
                       "one launch call; the in-process retry prunes inside EntitlementStore, after its stamp")
    }

    func test_deletingAProfile_prunesTheVerdictsOfAccountsNoLongerSaved() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Views/ProfileSelectionView.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        let from = try XCTUnwrap(source.range(of: "private func deleteProfiles(at indexSet: IndexSet) async throws {"))
        let to = try XCTUnwrap(source.range(of: "private func loadProfiles()", range: from.upperBound..<source.endIndex))
        let body = source[from.lowerBound..<to.lowerBound]
        let save = try XCTUnwrap(body.range(of: "UserDefaults.standard.set(encoded, forKey: \"serverProfiles\")"))
        let prune = try XCTUnwrap(body.range(of: "entitlements.pruneAccountVerdicts()"), "deleteProfiles must prune")
        XCTAssertLessThan(save.lowerBound, prune.lowerBound, "prune reads the saved profiles, so it follows the save")
    }

    func test_transactionListenerStartsOnlyWhereALaunchAttachesAProfile() throws {
        let source = try appSource()
        XCTAssertNotNil(source.range(of: #"if attachesSyncProfile \{\s*entitlementStore\.startTransactionListener\(\)"#, options: .regularExpression),
                        "a Mac test host must never start the StoreKit transaction listener")
        XCTAssertEqual(source.components(separatedBy: "entitlementStore.startTransactionListener()").count - 1, 1,
                       "the listener starts in exactly one place")
    }

    func test_bothScenesInjectTheStore() throws {
        let source = try appSource()
        XCTAssertEqual(source.components(separatedBy: ".environment(entitlementStore)").count - 1, 2)
    }
}

/// The launch `/auth/session` check is retried on a later foreground after it fails (subs-4), within a cap.
final class LaunchSessionCheckRetryTests: XCTestCase {

    func test_aFailedCheckArmsOneRetry_perForeground_untilTheCap() {
        var retry = LaunchSessionCheckRetry()
        retry.begin()
        retry.finish(succeeded: false)
        for attempt in 1...LaunchSessionCheckRetry.maxRetries {
            XCTAssertTrue(retry.claimRetry(), "retry \(attempt) is within the cap")
            XCTAssertFalse(retry.claimRetry(), "a retry never overlaps the one in flight (retry \(attempt))")
            retry.finish(succeeded: false)
        }
        XCTAssertFalse(retry.claimRetry(), "past the cap a failing check is not re-sent on every foreground")
        XCTAssertEqual(retry.retriesUsed, LaunchSessionCheckRetry.maxRetries)
    }

    func test_aSuccessStopsRetrying() {
        var retry = LaunchSessionCheckRetry()
        retry.begin()
        retry.finish(succeeded: false)
        XCTAssertTrue(retry.claimRetry())
        retry.finish(succeeded: true)
        XCTAssertFalse(retry.claimRetry(), "the check succeeded: nothing left to retry")
        XCTAssertFalse(retry.needsRetry)
    }

    func test_nothingIsRetried_untilTheLaunchAttemptHasFailed() {
        var retry = LaunchSessionCheckRetry()
        XCTAssertFalse(retry.claimRetry(), "EDGE: the launch attempt has not run yet")
        retry.begin()
        XCTAssertFalse(retry.claimRetry(), "EDGE: the launch attempt is still in flight")
        retry.finish(succeeded: true)
        XCTAssertFalse(retry.claimRetry(), "EDGE: a launch with no YourPods client (or a good check) arms nothing")
    }

    func test_theForegroundHandlerAsksTheRetry_andTheLaunchTaskReportsToIt() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/YourPodsApp.swift")
        let app = try String(contentsOf: url, encoding: .utf8)
        let phase = try XCTUnwrap(app.range(of: ".onChange(of: scenePhase, initial: false)")?.lowerBound)
        let active = try XCTUnwrap(app.range(of: "if newPhase == .active {", range: phase..<app.endIndex)?.lowerBound)
        let background = try XCTUnwrap(app.range(of: "if newPhase == .background {", range: active..<app.endIndex)?.lowerBound)
        let activeBranch = String(app[active..<background])
        XCTAssertTrue(activeBranch.contains("launchSessionCheck.claimRetry()"),
                      "the .active branch retries the launch session check")
        XCTAssertTrue(app.contains("launchSessionCheck.finish(succeeded: false)"),
                      "a failed check arms the retry")
        // The reconnect is the other way back from an offline launch. It watches the monitor's observable value:
        // `onConnectivityRestored` is a single slot that stream recovery owns.
        let reconnect = try XCTUnwrap(app.range(of: ".onChange(of: networkMonitor.isConnected)")?.lowerBound,
                                      "a reconnect retries the launch session check")
        XCTAssertTrue(app[reconnect...].prefix(400).contains("launchSessionCheck.claimRetry()"))
        XCTAssertFalse(app.contains("onConnectivityRestored ="), "the single-slot callback stays with stream recovery")
    }
}
