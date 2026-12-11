import Foundation

enum BackgroundRefreshOutcome: Sendable, Equatable {
    case completed, disabled, incomplete, cancelled
}

/// Owns one background refresh until its work has cooperatively unwound.
// Concurrency-safety: the lock protects the owned task and terminal state. Expiration and
// finishing arbitrate under that lock; the completion callback runs after it is released.
final class BackgroundRefreshRun: @unchecked Sendable {
    private let lock = NSLock()
    private let completer: BGTaskCompleter
    private var task: Task<Void, Never>?
    private var expired = false
    private var finished = false

    init(completer: BGTaskCompleter) { self.completer = completer }

    func start(operation: @escaping @Sendable () async -> BackgroundRefreshOutcome) {
        lock.lock()
        let alreadyExpired = expired
        let task = Task {
            let outcome: BackgroundRefreshOutcome
            if alreadyExpired || Task.isCancelled {
                outcome = .cancelled
            } else {
                outcome = await operation()
            }
            self.finish(outcome)
        }
        self.task = task
        if alreadyExpired { task.cancel() }
        lock.unlock()
    }

    func expire() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        expired = true
        let task = task
        lock.unlock()
        task?.cancel()
    }

    private func finish(_ outcome: BackgroundRefreshOutcome) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let success = !expired && (outcome == .completed || outcome == .disabled)
        lock.unlock()
        completer.complete(success: success)
    }

    func wait() async {
        let task = getTask()
        await task?.value
    }

    private func getTask() -> Task<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        return task
    }
}
