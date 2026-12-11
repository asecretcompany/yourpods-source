import XCTest
import SwiftData
import SQLite3
import UIKit
import os
@testable import YourPods

/// Tests for the SuspensionGuard write-protection funnel.
///
/// Root cause (0xDEAD10CC crash class): the SQLite store lives in the app-group
/// container. If iOS suspends the process while ANY connection holds the write
/// lock (Core Data save or raw probe), RunningBoard kills the app — the crash
/// stack lands wherever the write happened to be (ftruncate, pwrite, fsync).
///
/// Fix: every synchronous SQLite write window runs inside a background-task
/// assertion via SuspensionGuard, so the process cannot be suspended mid-write.
final class SuspensionGuardTests: XCTestCase {

    private var savedShared: SuspensionGuard!

    override func setUp() {
        super.setUp()
        savedShared = SuspensionGuard.shared
    }

    override func tearDown() {
        SuspensionGuard.shared = savedShared
        savedShared = nil
        super.tearDown()
    }

    func test_expiredBeforeAcquisitionReturns_skipsWriteAndEndsOnce() {
        let ended = OSAllocatedUnfairLock(initialState: [UIBackgroundTaskIdentifier]())
        let id = UIBackgroundTaskIdentifier(rawValue: 41)
        let guardInstance = SuspensionGuard(acquire: { name in
            SuspensionGuard.acquireBackgroundTask(name: name, begin: { _, expire in
                expire()
                return id
            }, end: { token in ended.withLock { $0.append(token) } })
        })
        var bodyRan = false
        let result = guardInstance.withProtectionOrSkip("expired-before-return", declined: false) {
            bodyRan = true
            return true
        }
        XCTAssertFalse(bodyRan, "An assertion already expired before handoff must not admit the write")
        XCTAssertFalse(result)
        XCTAssertEqual(ended.withLock { $0 }, [id])
    }

    private final class BackgroundTasks: SuspensionBackgroundTaskClient {
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let expiration = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let identifier: UIBackgroundTaskIdentifier
        let onBegin: @Sendable () -> Void

        init(identifier: UIBackgroundTaskIdentifier = .init(rawValue: 7),
             onBegin: @escaping @Sendable () -> Void = {}) {
            self.identifier = identifier
            self.onBegin = onBegin
        }
        func begin(name: String, expiration: @escaping @Sendable () -> Void) -> UIBackgroundTaskIdentifier {
            self.expiration.withLock { $0 = expiration }
            events.withLock { $0.append("begin:\(name)") }
            onBegin()
            return identifier
        }
        func end(_ identifier: UIBackgroundTaskIdentifier) {
            events.withLock { $0.append("end:\(identifier.rawValue)") }
        }
        func expire() { expiration.withLock { $0 }?() }
    }

    func test_backgroundLease_endsExactlyOnceForReleaseAndExpirationOrderings() throws {
        for order in ["release", "expire-first", "release-first", "concurrent"] {
            let client = BackgroundTasks()
            let release = try XCTUnwrap(SuspensionGuard.acquireBackgroundTask(
                name: order, begin: client.begin, end: client.end))
            switch order {
            case "release": release(); release()
            case "expire-first": client.expire(); release(); client.expire()
            case "release-first": release(); client.expire(); release()
            default:
                DispatchQueue.concurrentPerform(iterations: 32) { i in
                    if i.isMultiple(of: 2) { release() } else { client.expire() }
                }
            }
            XCTAssertEqual(client.events.withLock { $0 }, ["begin:\(order)", "end:7"], order)
        }
    }

    func test_backgroundLease_declinedIdentifierIsNeverEnded() {
        let client = BackgroundTasks(identifier: .invalid)
        let release = SuspensionGuard.acquireBackgroundTask(name: "declined", begin: client.begin, end: client.end)
        client.expire()
        XCTAssertNil(release)
        XCTAssertEqual(client.events.withLock { $0 }, ["begin:declined"])
    }

    func test_backgroundLease_waitsForSynchronousGrantBeforeWrite() {
        let began = expectation(description: "begin reached")
        let finished = expectation(description: "write and release finished")
        let allowGrant = DispatchSemaphore(value: 0)
        let client = BackgroundTasks(onBegin: { began.fulfill(); allowGrant.wait() })
        let provider = SuspensionBackgroundTaskProvider()
        provider.install(client)
        let guardInstance = SuspensionGuard(acquire: { provider.acquire(name: $0) })
        DispatchQueue.global().async {
            guardInstance.withProtectionOrSkip("held", declined: ()) {
                client.events.withLock { $0.append("body") }
            }
            finished.fulfill()
        }
        wait(for: [began], timeout: 5)
        XCTAssertEqual(client.events.withLock { $0 }, ["begin:held"])
        allowGrant.signal()
        wait(for: [finished], timeout: 5)
        XCTAssertEqual(client.events.withLock { $0 }, ["begin:held", "body", "end:7"])
    }

    func test_backgroundProvider_missingDeclinesAndUsesOnlyMandatoryFallback() {
        let provider = SuspensionBackgroundTaskProvider()
        var events: [String] = []
        let guardInstance = SuspensionGuard(acquire: { provider.acquire(name: $0) }, fallbackAcquire: { _ in
            events.append("fallback")
            return { events.append("release") }
        })
        guardInstance.withProtectionOrSkip("early-save", declined: ()) { events.append("wrong-body") }
        guardInstance.withProtection("containerInit") { events.append("mandatory-body") }
        XCTAssertEqual(events, ["fallback", "mandatory-body", "release"])
    }

    func test_backgroundProvider_releaseUsesAcquiredClientSnapshot() throws {
        let provider = SuspensionBackgroundTaskProvider()
        let first = BackgroundTasks()
        let second = BackgroundTasks(identifier: .init(rawValue: 8))
        provider.install(first)
        let release = try XCTUnwrap(provider.acquire(name: "snapshot"))
        provider.install(second)
        release()
        XCTAssertEqual(first.events.withLock { $0 }, ["begin:snapshot", "end:7"])
        XCTAssertEqual(second.events.withLock { $0 }, [])
    }

    func test_backgroundProvider_releasesOnThrow() {
        struct Failure: Error {}
        let provider = SuspensionBackgroundTaskProvider()
        let client = BackgroundTasks()
        provider.install(client)
        let guardInstance = SuspensionGuard(acquire: { provider.acquire(name: $0) })
        XCTAssertThrowsError(try guardInstance.withProtectionOrSkip("throw", declined: ()) { throw Failure() })
        client.expire()
        XCTAssertEqual(client.events.withLock { $0 }, ["begin:throw", "end:7"])
    }

    // MARK: - Core Semantics

    /// The assertion must be acquired before the body runs and released after.
    func test_withProtection_acquiresBeforeBody_releasesAfter() {
        var events: [String] = []
        let guardInstance = SuspensionGuard(acquire: { name in
            events.append("begin:\(name)")
            return { events.append("end:\(name)") }
        })

        let result = guardInstance.withProtection("probe") { () -> Int in
            events.append("body")
            return 42
        }

        XCTAssertEqual(result, 42)
        XCTAssertEqual(events, ["begin:probe", "body", "end:probe"],
                       "Assertion must bracket the body: begin → body → end")
    }

    /// The release closure must run even when the body throws.
    func test_withProtection_releasesOnThrow() {
        var released = false
        let guardInstance = SuspensionGuard(acquire: { _ in
            return { released = true }
        })

        struct TestError: Error {}
        XCTAssertThrowsError(
            try guardInstance.withProtection("save") { throw TestError() }
        )
        XCTAssertTrue(released,
                      "Assertion must be released even when the protected body throws")
    }

    // MARK: - Abort-on-DECLINED (a declined assertion must SKIP the write)

    /// When the system DECLINES the background-task assertion (no background
    /// budget — which happens exactly at the moment of suspension), the write
    /// MUST be skipped, never run unprotected. A dropped progress/queue/sync
    /// save is recoverable on the next cycle; a commit that straddles
    /// suspension corrupts the app-group store (0xDEAD10CC).
    func test_withProtectionOrSkip_skipsBody_whenAssertionDeclined() {
        // acquire returns nil = the OS granted no background time (DECLINED).
        let guardInstance = SuspensionGuard(acquire: { _ in nil })

        var bodyRan = false
        let result = guardInstance.withProtectionOrSkip("safeSave", declined: false) {
            bodyRan = true
            return true
        }

        XCTAssertFalse(bodyRan,
                       "A declined assertion means no background budget — the write MUST be skipped, not run unprotected")
        XCTAssertFalse(result,
                       "A skipped write returns the caller's declined fallback")
    }

    /// When the assertion is granted, the body runs and the assertion is
    /// released — identical to `withProtection` on the happy path.
    func test_withProtectionOrSkip_runsBodyAndReleases_whenAssertionGranted() {
        var released = false
        let guardInstance = SuspensionGuard(acquire: { _ in { released = true } })

        var bodyRan = false
        let result = guardInstance.withProtectionOrSkip("safeSave", declined: false) {
            bodyRan = true
            return true
        }

        XCTAssertTrue(bodyRan, "A granted assertion runs the protected body")
        XCTAssertTrue(result)
        XCTAssertTrue(released, "A granted assertion must still be released after the body")
    }

    // MARK: - Fallback assertion (containerInit runs before UIKit exists)

    /// `App.init` opens the store before `UIApplicationMain`, where
    /// `beginBackgroundTask` is always declined, so `containerInit` ran bare.
    /// TestFlight 26.9.0 (51) was killed 0xDEAD10CC 10.8 s into a launch that
    /// was migrating the store. A body that runs regardless must try the
    /// fallback assertion before running unprotected, and hold it until the
    /// body ends.
    func test_withProtection_holdsTheFallback_whenThePrimaryDeclines() {
        var events: [String] = []
        let guardInstance = SuspensionGuard(
            acquire: { name in
                events.append("primary:\(name)")
                return nil
            },
            fallbackAcquire: { name in
                events.append("fallback:\(name)")
                return { events.append("release:\(name)") }
            }
        )

        guardInstance.withProtection("containerInit") { events.append("body") }

        XCTAssertEqual(events, ["primary:containerInit", "fallback:containerInit", "body", "release:containerInit"])
    }

    func test_withProtection_neverTakesTheFallback_whenThePrimaryGrants() {
        var fallbackCalls = 0
        let guardInstance = SuspensionGuard(
            acquire: { _ in {} },
            fallbackAcquire: { _ in
                fallbackCalls += 1
                return {}
            }
        )

        guardInstance.withProtection("rawWriteProbe") {}

        XCTAssertEqual(fallbackCalls, 0)
    }

    /// The fallback is only for bodies that run anyway. A skippable write
    /// still skips when the primary declines; otherwise the launch preflight,
    /// skipped in `App.init` since 2026-06-18, would start running again.
    func test_withProtectionOrSkip_stillSkips_andNeverTakesTheFallback() {
        var fallbackCalls = 0
        let guardInstance = SuspensionGuard(
            acquire: { _ in nil },
            fallbackAcquire: { _ in
                fallbackCalls += 1
                return {}
            }
        )

        var bodyRan = false
        let result = guardInstance.withProtectionOrSkip("preflightVerdict", declined: false) {
            bodyRan = true
            return true
        }

        XCTAssertFalse(bodyRan)
        XCTAssertFalse(result)
        XCTAssertEqual(fallbackCalls, 0)
    }

    /// The real fallback is a RunningBoard assertion taken through
    /// `ProcessInfo.performExpiringActivity`, which needs no UIApplication.
    func test_processAssertion_startsUnexpired_andReleases() {
        let started = expectation(description: "the expiring activity starts unexpired")
        let release = SuspensionGuard.processAssertion(name: "test", onStart: { expired in
            if !expired { started.fulfill() }
        })

        wait(for: [started], timeout: 5)
        release()
    }

    // MARK: - Production wiring of `shared`

    /// The text of `shared`'s initializer call, from `static var shared` to the call's closing parenthesis.
    static func sharedInitializer(in source: String) -> String? {
        guard let start = source.range(of: "static var shared = SuspensionGuard(") else { return nil }
        var depth = 1
        var index = start.upperBound
        while index < source.endIndex {
            switch source[index] {
            case "(": depth += 1
            case ")": depth -= 1
            default: break
            }
            if depth == 0 { return String(source[start.lowerBound...index]) }
            index = source.index(after: index)
        }
        return nil
    }

    static func sharedTakesTheProcessAssertionFallback(in source: String) -> Bool {
        guard let call = sharedInitializer(in: source) else { return false }
        return call.contains("fallbackAcquire:") && call.contains("processAssertion(")
    }

    /// `init`'s `fallbackAcquire` parameter defaults to "no fallback". A `shared` built without the
    /// argument compiles and passes every test above, while `containerInit` runs bare again at launch:
    /// the 0xDEAD10CC kill fixed in 26.9.0. Under XCTest the production primary always
    /// grants, so the fallback can't be observed through `shared`, and its wiring is pinned in source.
    /// Written for the 26.10 merge, where one side of a conflict on that line dropped the argument.
    func test_shared_isBuiltWithTheProcessAssertionFallback() throws {
        var root = URL(fileURLWithPath: #filePath)   // …/YourPodsTests/SuspensionGuardTests.swift
        root.deleteLastPathComponent()               // …/YourPodsTests
        root.deleteLastPathComponent()               // repo root
        let source = try String(
            contentsOf: root.appendingPathComponent("YourPods/YourPods/Utilities/SuspensionGuard.swift"),
            encoding: .utf8)

        XCTAssertNotNil(Self.sharedInitializer(in: source),
                        "Can't find `static var shared = SuspensionGuard(` — if `shared` changed shape, re-pin its fallback here")
        XCTAssertTrue(Self.sharedTakesTheProcessAssertionFallback(in: source),
                      "SuspensionGuard.shared must pass `fallbackAcquire:` a `processAssertion` — without it the store open in App.init runs with no assertion (0xDEAD10CC at launch, fixed in 26.9.0)")
    }

    /// `installApplication` must receive a live `UIApplication`. `App.init` runs before
    /// `UIApplicationMain` creates one, so `UIApplication.shared` captured there is nil and every
    /// later lease in the process is declined: on an early 26.10.0 build every foreground `safeSave`
    /// skipped its write, and a new subscription was gone after relaunch. Install is a no-op
    /// under XCTest, so the install site is pinned in source.
    func test_installApplication_runsFromTheAppDelegateLaunch_notFromAppInit() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let app = root.appendingPathComponent("YourPods/YourPods")
        let appInit = try String(contentsOf: app.appendingPathComponent("YourPodsApp.swift"), encoding: .utf8)
        let delegate = try String(contentsOf: app.appendingPathComponent("AppDelegate.swift"), encoding: .utf8)

        XCTAssertFalse(appInit.contains("installApplication("),
                       "App.init runs before UIApplicationMain: UIApplication.shared is nil there")
        XCTAssertTrue(delegate.contains("willFinishLaunchingWithOptions"),
                      "AppDelegate must install from its launch callback, the first point a UIApplication exists")
        XCTAssertTrue(delegate.contains("SuspensionGuard.installApplication(application)"),
                      "Install the application UIKit hands the delegate, not UIApplication.shared")
    }

    /// The scanner must reject the shape that drops the fallback, or the test above proves nothing.
    /// The rejected source still names both words outside the initializer, as the real file does.
    func test_sharedWiringScanner_rejectsAnInitializerWithoutTheFallback() {
        let dropped = """
            private let fallbackAcquire: (String) -> (() -> Void)?
            static var shared = SuspensionGuard(acquire: SuspensionGuard.productionAcquire)
            static func processAssertion(name: String) -> () -> Void { {} }
            """
        XCTAssertFalse(Self.sharedTakesTheProcessAssertionFallback(in: dropped))

        let wired = """
            static var shared = SuspensionGuard(
                acquire: SuspensionGuard.productionAcquire,
                fallbackAcquire: { SuspensionGuard.processAssertion(name: $0) }
            )
            """
        XCTAssertTrue(Self.sharedTakesTheProcessAssertionFallback(in: wired))
        XCTAssertFalse(Self.sharedTakesTheProcessAssertionFallback(in: "let unrelated = 1"))
    }

    // MARK: - safeSave Integration

    /// safeSave must run inside the suspension-protection funnel so a Core Data
    /// commit can never straddle process suspension.
    @MainActor
    func test_safeSave_runsInsideSuspensionProtection() throws {
        var events: [String] = []
        SuspensionGuard.shared = SuspensionGuard(acquire: { name in
            events.append("begin:\(name)")
            return { events.append("end:\(name)") }
        })

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        let context = container.mainContext
        context.insert(Podcast(url: "https://example.com/feed", title: "Test"))

        XCTAssertTrue(context.safeSave())

        XCTAssertEqual(events.filter { $0.hasPrefix("begin:") }.count, 1,
                       "safeSave must acquire the suspension assertion exactly once")
        XCTAssertEqual(events.filter { $0.hasPrefix("end:") }.count, 1,
                       "safeSave must release the suspension assertion exactly once")
        XCTAssertEqual(events.first?.hasPrefix("begin:"), true,
                       "Assertion must be acquired before the save runs")
        XCTAssertEqual(events.last?.hasPrefix("end:"), true,
                       "Assertion must be released after the save completes")
    }

    /// safeSave must SKIP its commit (not run it unprotected) when the system
    /// declines the suspension assertion, and leave the pending changes intact
    /// so a later save can retry them.
    @MainActor
    func test_safeSave_skipsCommitAndKeepsChangesPending_whenAssertionDeclined() throws {
        SuspensionGuard.shared = SuspensionGuard(acquire: { _ in nil }) // DECLINED

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        let context = container.mainContext
        context.insert(Podcast(url: "https://example.com/feed", title: "Test"))

        let saved = context.safeSave()

        XCTAssertFalse(saved,
                       "When the OS declines suspension protection, safeSave must skip the commit rather than risk a straddling write")
        XCTAssertTrue(context.hasChanges,
                      "Skipped changes must remain pending for a later retry — not silently committed or dropped")
    }

    // MARK: - StoreHealthProbe Integration

    /// rawWriteProbe opens its own raw SQLite connection and commits write
    /// transactions — it must be suspension-protected like any other write.
    func test_rawWriteProbe_runsInsideSuspensionProtection() throws {
        var events: [String] = []
        SuspensionGuard.shared = SuspensionGuard(acquire: { name in
            events.append("begin:\(name)")
            return { events.append("end:\(name)") }
        })

        let storeURL = try makeTemporaryWALStore()
        defer { try? FileManager.default.removeItem(at: storeURL.deletingLastPathComponent()) }

        XCTAssertTrue(StoreHealthProbe.rawWriteProbe(storeURL: storeURL))

        XCTAssertFalse(events.isEmpty,
                       "rawWriteProbe must acquire a suspension assertion around its writes")
        XCTAssertEqual(events.first?.hasPrefix("begin:"), true)
        XCTAssertEqual(events.last?.hasPrefix("end:"), true)
    }

    /// preflightCheck runs quick_check + write probe + TRUNCATE checkpoint
    /// (an ftruncate site) during App.init — including BGAppRefreshTask cold
    /// launches in the background. It must be suspension-protected.
    func test_preflightCheck_runsInsideSuspensionProtection() throws {
        var events: [String] = []
        SuspensionGuard.shared = SuspensionGuard(acquire: { name in
            events.append("begin:\(name)")
            return { events.append("end:\(name)") }
        })

        let storeURL = try makeTemporaryWALStore()
        defer { try? FileManager.default.removeItem(at: storeURL.deletingLastPathComponent()) }

        XCTAssertTrue(StoreHealthProbe.preflightCheck(storeURL: storeURL))

        XCTAssertFalse(events.isEmpty,
                       "preflightCheck must acquire a suspension assertion around its checkpoint + writes")
        XCTAssertEqual(events.first?.hasPrefix("begin:"), true)
        XCTAssertEqual(events.last?.hasPrefix("end:"), true)
    }

    /// preflightCheck performs a TRUNCATE checkpoint (an ftruncate straddle
    /// site) and its `false` return DELETES the user's store. When the OS
    /// declines the assertion, it must SKIP the checkpoint and report healthy
    /// (`true`) — a declined assertion is not evidence of corruption, and must
    /// never trigger store deletion.
    func test_preflightCheck_skipsAndReportsHealthy_whenAssertionDeclined() throws {
        let storeURL = try makeCorruptStore()
        defer { try? FileManager.default.removeItem(at: storeURL.deletingLastPathComponent()) }

        // Sanity: with a granted assertion the body runs and detects the
        // corruption (false → caller would delete the store).
        SuspensionGuard.shared = SuspensionGuard(acquire: { _ in { } })
        XCTAssertFalse(StoreHealthProbe.preflightCheck(storeURL: storeURL),
                       "Granted: the body runs quick_check and detects the corrupt store")

        // Declined: must SKIP the checkpoint and report healthy so the corrupt
        // store is NOT deleted on the basis of a missing background assertion.
        SuspensionGuard.shared = SuspensionGuard(acquire: { _ in nil })
        XCTAssertTrue(StoreHealthProbe.preflightCheck(storeURL: storeURL),
                      "Declined: skip the ftruncate checkpoint and report healthy — a declined assertion must never trigger store deletion")
    }

    /// Launch decides from `preflightVerdict`, so it must carry the same rule
    /// as `preflightCheck`: when the OS declines the assertion, skip the
    /// checkpoint and report the result as inconclusive, which never deletes
    /// the store. A declined assertion is not evidence of corruption.
    func test_preflightVerdict_skipsAndReportsIndeterminate_whenAssertionDeclined() throws {
        let storeURL = try makeCorruptStore()
        defer { try? FileManager.default.removeItem(at: storeURL.deletingLastPathComponent()) }

        SuspensionGuard.shared = SuspensionGuard(acquire: { _ in { } })
        guard case .corrupt = StoreHealthProbe.preflightVerdict(storeURL: storeURL) else {
            return XCTFail("Granted: the body runs quick_check and detects the corrupt store")
        }

        SuspensionGuard.shared = SuspensionGuard(acquire: { _ in nil })
        let declined = StoreHealthProbe.preflightVerdict(storeURL: storeURL)
        guard case .indeterminate = declined else {
            return XCTFail("Declined: skip the ftruncate checkpoint and report indeterminate, never corrupt. Got: \(declined)")
        }
    }

    // MARK: - saveContext Funnel (sweep finding: probe-then-raw-save TOCTOU)

    /// PodcastManager.saveContext was the one remaining raw modelContext.save()
    /// in production: a guarded probe followed by an UNguarded commit. The
    /// commit must route through the safeSave funnel.
    @MainActor
    func test_saveContext_commitsInsideSuspensionProtection() throws {
        var events: [String] = []
        SuspensionGuard.shared = SuspensionGuard(acquire: { name in
            events.append("begin:\(name)")
            return { events.append("end:\(name)") }
        })

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        let manager = PodcastManager(modelContext: container.mainContext)
        container.mainContext.insert(Podcast(url: "https://example.com/feed", title: "Test"))

        try manager.saveContext()

        XCTAssertTrue(events.contains("begin:safeSave"),
                      "saveContext must route its commit through the safeSave funnel — a guarded probe followed by an unguarded commit is the exact TOCTOU the funnel exists to prevent (events: \(events))")
    }

    // MARK: - Legacy Sentinel Probe (funnel-type invariant)

    /// run/runInstrumented are legacy entries on the funnel type itself —
    /// every StoreHealthProbe entry point must hold the assertion, including
    /// these, so future reuse cannot silently reintroduce unguarded writes.
    @MainActor
    func test_runInstrumented_runsInsideSuspensionProtection() throws {
        let sentinelKey = "test_suspensionGuard_sentinel"
        defer { UserDefaults.standard.removeObject(forKey: sentinelKey) }

        var events: [String] = []
        SuspensionGuard.shared = SuspensionGuard(acquire: { name in
            events.append("begin:\(name)")
            return { events.append("end:\(name)") }
        })

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)

        _ = StoreHealthProbe.runInstrumented(
            context: container.mainContext,
            sentinelKey: sentinelKey
        )

        XCTAssertFalse(events.isEmpty,
                       "runInstrumented performs ModelContext write round-trips — it must hold a suspension assertion like every other StoreHealthProbe entry")
        XCTAssertEqual(events.first?.hasPrefix("begin:"), true)
        XCTAssertEqual(events.last?.hasPrefix("end:"), true)
    }

    // MARK: - Helpers

    /// Create a minimal WAL-mode SQLite store in a fresh temp directory.
    private func makeTemporaryWALStore() throws -> URL {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let storeURL = tempDir.appendingPathComponent("default.store")

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(storeURL.path, &db), SQLITE_OK)
        sqlite3_exec(db, "PRAGMA journal_mode=WAL", nil, nil, nil)
        sqlite3_exec(db, "CREATE TABLE seed (id INTEGER PRIMARY KEY)", nil, nil, nil)
        sqlite3_exec(db, "INSERT INTO seed (id) VALUES (1)", nil, nil, nil)
        sqlite3_close(db)
        return storeURL
    }

    /// Create a file that is not a valid SQLite database, so `PRAGMA
    /// quick_check` fails and the preflight reports corruption.
    private func makeCorruptStore() throws -> URL {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let storeURL = tempDir.appendingPathComponent("default.store")
        try Data("this is definitely not a sqlite database".utf8).write(to: storeURL)
        return storeURL
    }
}
