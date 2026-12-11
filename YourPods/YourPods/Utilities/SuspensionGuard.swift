import Foundation
import os
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

/// Wraps a synchronous SQLite write window (Core Data save or raw probe) in a
/// UIKit background-task assertion so the write can never straddle process
/// suspension.
///
/// Why: the store lives in the app-group container. iOS kills a suspended app
/// that holds a SQLite file lock (`0xDEAD10CC`), and the crash stack lands
/// wherever the write happened to be — `ftruncate` in `walLimitSize`, `pwrite`,
/// `fsync`. Apple's system SQLite ships `journal_size_limit=32768`, so the
/// ftruncate-bearing commit window exists on EVERY connection, including
/// Core Data's own (which cannot be pragma-protected). The only durable fix
/// is to keep the process running until the transaction commits.
///
/// All saves route through `ModelContext.safeSave()` and all probes through
/// `StoreHealthProbe`, so those two funnels acquire the assertion — individual
/// call sites need no changes.
// Concurrency-safety: immutable after init; the stored properties are `let acquire` and `let fallbackAcquire`.
// Production keeps the acquire's per-call state (`ended`, `taskId`) behind one OSAllocatedUnfairLock and the
// fallback's in a DispatchSemaphore. A test closure passed to `init` must itself be safe to call from any thread.
final class SuspensionGuard: @unchecked Sendable {

    private static let logger = Logger(subsystem: "com.yourpods", category: "suspensionGuard")

    /// Acquire a named assertion. Returns the release closure, or `nil` if the
    /// system DECLINED the assertion (no background budget — typically at the
    /// moment of suspension).
    private let acquire: (String) -> (() -> Void)?
    private let fallbackAcquire: (String) -> (() -> Void)?

    /// Shared production instance. Mutable so tests can inject a recorder.
    // Concurrency-safety: production code only reads `shared`; it is assigned only by tests, which
    // swap in a recorder and restore the original. The swap is not synchronized with readers on
    // other threads, so a test must have no write in flight when it swaps.
    nonisolated(unsafe) static var shared = SuspensionGuard(
        acquire: SuspensionGuard.productionAcquire,
        fallbackAcquire: { SuspensionGuard.processAssertion(name: $0) }
    )

    init(acquire: @escaping (String) -> (() -> Void)?,
         fallbackAcquire: @escaping (String) -> (() -> Void)? = { _ in nil }) {
        self.acquire = acquire
        self.fallbackAcquire = fallbackAcquire
    }

    /// Run `body` inside a background-task assertion. The body ALWAYS runs —
    /// even if the assertion is declined — so use this only for writes that
    /// cannot be skipped (e.g. `containerInit`, which has no fallback path). For
    /// recoverable writes, prefer `withProtectionOrSkip`.
    ///
    /// A declined assertion falls back to `fallbackAcquire` (a process
    /// assertion in production) before the body runs bare. Only here: a
    /// skippable write keeps skipping when the primary is declined.
    func withProtection<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        let release = acquire(name) ?? fallbackAcquire(name)
        defer { release?() }
        return try instrumented(name, body)
    }

    /// Run `body` inside a background-task assertion, but SKIP it entirely if
    /// the system declines the assertion, returning `declined` instead.
    ///
    /// Why skip: a declined assertion means iOS granted no background time, so
    /// a write started now can be suspended mid-commit and killed holding the
    /// SQLite write lock (0xDEAD10CC) — corrupting the app-group store. A
    /// dropped save (progress tick, queue, sync persist) is recoverable on the
    /// next cycle; a corrupt store requires a reinstall. Skipping is strictly
    /// safer for any write whose loss the app can absorb.
    func withProtectionOrSkip<T>(_ name: String, declined: T, _ body: () throws -> T) rethrows -> T {
        guard let release = acquire(name) else {
            Self.logger.fault("Suspension assertion '\(name)' DECLINED — skipping write to avoid a suspension-straddling commit")
            return declined
        }
        defer { release() }
        return try instrumented(name, body)
    }

    /// Diagnostic accounting (zero-overhead when the flag is off): time the
    /// write window and flag any overlap with another concurrent writer.
    private func instrumented<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        let inst = WriteInstrumentation.shared
        guard inst.isEnabled else { return try body() }
        inst.beginWriteWindow(source: name)
        let start = DispatchTime.now()
        defer {
            inst.endWriteWindow(source: name)
            let ms = Double(DispatchTime.now().uptimeNanoseconds &- start.uptimeNanoseconds) / 1_000_000
            inst.recordSave(source: name, durationMs: ms)
        }
        return try body()
    }

    /// Fallback acquire: a process assertion from
    /// `ProcessInfo.performExpiringActivity`, which needs no `UIApplication`.
    ///
    /// Why: `App.init` opens the store before `UIApplicationMain` creates the
    /// application, so `beginBackgroundTask` is always declined there and
    /// `containerInit` (WAL recovery, and after an update a migration) ran bare.
    /// A 26.9.0 TestFlight build was killed 0xDEAD10CC 10.8 s into such a launch.
    ///
    /// The activity's block holds the assertion by waiting until the returned
    /// release runs. The main thread never waits for the grant: the body runs
    /// either way, so whether the system granted it is only logged. If the
    /// system expires the activity mid-body, its second call frees the holder.
    /// `onStart` receives each call's `expired` flag, for tests.
    static func processAssertion(name: String, onStart: @escaping @Sendable (Bool) -> Void = { _ in }) -> () -> Void {
        #if canImport(UIKit) && !os(watchOS)
        let held = DispatchSemaphore(value: 0)
        ProcessInfo.processInfo.performExpiringActivity(withReason: name) { expired in
            onStart(expired)
            guard !expired else {
                // Refused up front, or expiring now: free the holder, if any.
                Self.logger.warning("⟦suspension⟧ \(name, privacy: .public) process assertion refused or expired")
                held.signal()
                return
            }
            Self.logger.notice("⟦suspension⟧ \(name, privacy: .public) process assertion granted")
            held.wait()
        }
        return {
            Self.logger.notice("⟦suspension⟧ \(name, privacy: .public) process assertion released")
            held.signal()
        }
        #else
        return {}
        #endif
    }

    /// Production acquire: a UIApplication background task that ends exactly
    /// once — when the write completes or when the system expires the
    /// assertion (an expired-but-never-ended task is itself a termination).
    private static func productionAcquire(name: String) -> (() -> Void)? {
        #if canImport(UIKit) && !os(watchOS)
        // UIApplication assertions are meaningless under unit tests.
        guard NSClassFromString("XCTestCase") == nil else { return {} }

        return backgroundTasks.acquire(name: name)
        #else
        // macOS has no comparable suspension semantics — no-op.
        return {}
        #endif
    }
    #if canImport(UIKit) && !os(watchOS)
    private static let backgroundTasks = SuspensionBackgroundTaskProvider()

    /// Capture UIKit on its actor, from the app delegate's launch callback (never `App.init`, where
    /// no application exists yet). Writers only use its nonisolated task APIs.
    @MainActor
    static func installApplication(_ application: UIApplication) {
        guard NSClassFromString("XCTestCase") == nil else { return }
        backgroundTasks.install(UIKitSuspensionBackgroundTasks(application: application))
    }

    /// Synchronous lease coordination, with the system boundary supplied by the caller.
    static func acquireBackgroundTask(
        name: String,
        begin: (String, @escaping @Sendable () -> Void) -> UIBackgroundTaskIdentifier,
        end: @escaping @Sendable (UIBackgroundTaskIdentifier) -> Void
    ) -> (@Sendable () -> Void)? {
        // `ended` / `taskId` are shared by the expiration handler (main actor), the
        // returned end closure (whichever thread finished the write) and the store
        // below — one lock, and a @Sendable end closure, so Swift 6 can check it.
        let state = OSAllocatedUnfairLock(initialState: (ended: false, taskId: UIBackgroundTaskIdentifier.invalid))
        let endOnce: @Sendable () -> Void = {
            let toEnd: UIBackgroundTaskIdentifier? = state.withLock { s in
                let shouldEnd = !s.ended && s.taskId != .invalid
                let id = s.taskId
                s.ended = true
                s.taskId = .invalid
                return shouldEnd ? id : nil
            }
            if let toEnd {
                end(toEnd)
            }
        }

        let id = begin(name) {
            Self.logger.warning("Suspension assertion '\(name)' expired mid-write — releasing")
            endOnce()
        }

        if id == .invalid {
            // The system granted no background time (budget exhausted). Return
            // nil so the caller can SKIP the write rather than run it
            // unprotected — a write started here can straddle suspension and be
            // killed mid-commit (0xDEAD10CC). Log at fault level so crash triage
            // can correlate any suspension kill with this state.
            WriteInstrumentation.shared.recordAssertion(name: name, granted: false)
            Self.logger.fault("Suspension assertion '\(name)' DECLINED by system — no background budget granted")
            return nil
        }
        // Store the id under the lock. If the expiration handler already
        // fired (microsecond window between begin and this store), it saw
        // taskId == .invalid and ended nothing — end the real id here so an
        // expired-but-never-ended task (itself a termination) cannot leak.
        let expiredAlready: Bool = state.withLock { s in
            if s.ended { return true }
            s.taskId = id
            return false
        }
        if expiredAlready {
            end(id)
            WriteInstrumentation.shared.recordAssertion(name: name, granted: false)
            Self.logger.warning("Suspension assertion '\(name)' expired before handoff — declining write")
            return nil
        }
        WriteInstrumentation.shared.recordAssertion(name: name, granted: true)
        return endOnce
    }
    #endif

}

#if canImport(UIKit) && !os(watchOS)
/// The only UIKit operations a synchronous write lease needs; both are documented nonisolated.
protocol SuspensionBackgroundTaskClient: Sendable {
    func begin(name: String, expiration: @escaping @Sendable () -> Void) -> UIBackgroundTaskIdentifier
    func end(_ identifier: UIBackgroundTaskIdentifier)
}

private struct UIKitSuspensionBackgroundTasks: SuspensionBackgroundTaskClient {
    private let application: UIApplication

    @MainActor init(application: UIApplication) { self.application = application }

    nonisolated func begin(name: String, expiration: @escaping @Sendable () -> Void) -> UIBackgroundTaskIdentifier {
        application.beginBackgroundTask(withName: name, expirationHandler: expiration)
    }

    nonisolated func end(_ identifier: UIBackgroundTaskIdentifier) {
        application.endBackgroundTask(identifier)
    }
}

/// Publishes the bootstrap adapter without changing the shared guard or waiting for the main actor.
final class SuspensionBackgroundTaskProvider: Sendable {
    private let client = OSAllocatedUnfairLock<(any SuspensionBackgroundTaskClient)?>(initialState: nil)
    private static let logger = Logger(subsystem: "com.yourpods", category: "suspensionGuard")

    func install(_ value: any SuspensionBackgroundTaskClient) {
        client.withLock { $0 = value }
    }

    func acquire(name: String) -> (@Sendable () -> Void)? {
        guard let snapshot = client.withLock({ $0 }) else {
            WriteInstrumentation.shared.recordAssertion(name: name, granted: false)
            Self.logger.warning("Suspension assertion '\(name)' unavailable before application bootstrap")
            return nil
        }
        return SuspensionGuard.acquireBackgroundTask(name: name, begin: snapshot.begin, end: snapshot.end)
    }
}
#endif
