import Foundation
#if os(iOS)
import UIKit
#endif

/// Owns one lifecycle operation and the assertion protecting it.
// Concurrency-safety: expiration may arrive synchronously or on another thread; the lock protects
// the task, release closure, and terminal state. User work always runs on the main actor.
final class LifecycleBackgroundRun: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var release: (@Sendable () -> Void)?
    private var ended = false

    @MainActor
    static func start(name: String,
                      acquire: (String, @escaping @Sendable () -> Void) -> (@Sendable () -> Void)?,
                      operation: @escaping @MainActor @Sendable () async -> Void) -> LifecycleBackgroundRun {
        let run = LifecycleBackgroundRun()
        guard let release = acquire(name, { run.cancel() }) else { return run }
        run.lock.lock()
        if run.ended {
            run.lock.unlock()
            release()
            return run
        }
        run.release = release
        let task = Task { @MainActor in
            guard !Task.isCancelled else { return }
            await operation()
            run.finish()
        }
        run.task = task
        run.lock.unlock()
        return run
    }

    func cancel() {
        lock.lock()
        guard !ended else { lock.unlock(); return }
        ended = true
        let task = task
        let release = release
        self.release = nil
        lock.unlock()
        task?.cancel()
        release?()
    }

    private func finish() {
        lock.lock()
        guard !ended else { lock.unlock(); return }
        ended = true
        let release = release
        self.release = nil
        lock.unlock()
        release?()
    }

    @MainActor func wait() async { await task?.value }

    #if os(iOS)
    @MainActor static func acquireSystemAssertion(_ name: String, _ expiration: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)? {
        // Test hosts cannot reliably obtain UIKit background assertions.
        if NSClassFromString("XCTestCase") != nil { return {} }
        let application = UIApplication.shared
        return SuspensionGuard.acquireBackgroundTask(name: name, begin: { name, end in
            application.beginBackgroundTask(withName: name) {
                expiration()
                end()
            }
        }, end: { application.endBackgroundTask($0) })
    }
    #endif
}
