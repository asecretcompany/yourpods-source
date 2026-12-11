import Foundation
import os

@MainActor
final class WatchRefreshRun {
    private var active = true
    private var completion: (@MainActor () -> Void)?
    private var cancelDeadline: (@MainActor () -> Void)?

    init(completion: @escaping @MainActor () -> Void) {
        self.completion = completion
    }

    var isActive: Bool { active }

    @discardableResult
    func finish(_ apply: @MainActor () -> Void = {}) -> Bool {
        guard active else { return false }
        active = false
        let completion = self.completion
        self.completion = nil
        let cancelDeadline = self.cancelDeadline
        self.cancelDeadline = nil
        cancelDeadline?()
        apply()
        completion?()
        return true
    }

    func cancel() { finish() }

    func installDeadlineCancellation(_ cancel: @escaping @MainActor () -> Void) {
        if active {
            cancelDeadline = cancel
        } else {
            cancel()
        }
    }
}

/// Coordinates one Watch refresh across the activation and phone reply boundaries.
@MainActor
final class WatchRefreshCoordinator {
    typealias Queue = [[String: Any]]
    typealias CancelDeadline = @MainActor () -> Void
    private let waitForActivation: (@escaping @MainActor (Bool) -> Void) -> Void
    private let scheduleDeadline: (@escaping @MainActor () -> Void) -> CancelDeadline
    private let isActivated: () -> Bool
    private let readContext: () -> Queue?
    private let isReachable: () -> Bool
    private let send: (@escaping @MainActor (Queue?) -> Void, @escaping @MainActor () -> Void) -> Void
    private let apply: (Queue) -> Void
    private let isCancelled: () -> Bool

    init(waitForActivation: @escaping (@escaping @MainActor (Bool) -> Void) -> Void,
         scheduleDeadline: @escaping (@escaping @MainActor () -> Void) -> CancelDeadline,
         isActivated: @escaping () -> Bool,
         readContext: @escaping () -> Queue?,
         isReachable: @escaping () -> Bool,
         send: @escaping (@escaping @MainActor (Queue?) -> Void, @escaping @MainActor () -> Void) -> Void,
         apply: @escaping (Queue) -> Void,
         isCancelled: @escaping () -> Bool = { false }) {
        self.waitForActivation = waitForActivation
        self.scheduleDeadline = scheduleDeadline
        self.isActivated = isActivated
        self.readContext = readContext
        self.isReachable = isReachable
        self.send = send
        self.apply = apply
        self.isCancelled = isCancelled
    }

    func start(completion: @escaping @MainActor () -> Void) -> WatchRefreshRun {
        let run = WatchRefreshRun(completion: completion)
        run.installDeadlineCancellation(scheduleDeadline { run.cancel() })
        func mayContinue() -> Bool {
            guard run.isActive else { return false }
            guard !isCancelled() else { run.cancel(); return false }
            return true
        }
        guard mayContinue() else { return run }
        waitForActivation { [self] _ in
            guard mayContinue() else { return }
            guard isActivated() else { run.cancel(); return }
            guard mayContinue() else { return }
            if let queue = readContext(), mayContinue() { apply(queue) }
            guard mayContinue() else { return }
            guard isReachable() else { run.cancel(); return }
            guard mayContinue() else { return }
            send({ queue in
                guard mayContinue() else { return }
                run.finish { if let queue { self.apply(queue) } }
            }, { run.cancel() })
        }
        return run
    }
}

/// Bridges cancellation that may arrive before a refresh has been installed.
@MainActor
final class WatchRefreshCancellation {
    private var cancelled = false
    private var run: WatchRefreshRun?

    func install(_ run: WatchRefreshRun?) {
        if cancelled {
            run?.cancel()
        } else if run?.isActive == true {
            self.run = run
        }
    }

    func cancel() {
        cancelled = true
        run?.cancel()
        run = nil
    }

    var isCancelled: Bool { cancelled }
}

/// Records cancellation synchronously, before a main-actor start can be queued.
final class WatchRefreshCancellationLatch: Sendable {
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    func cancel() { cancelled.withLock { $0 = true } }
    func begin() -> Bool { cancelled.withLock { !$0 } }
}

/// Starts the actual Watch entry only if cancellation has not already won.
@MainActor
enum WatchRefreshEntry {
    static func start(
        latch: WatchRefreshCancellationLatch,
        cancelled: () -> Void,
        operation: () -> Void
    ) {
        guard latch.begin() else { cancelled(); return }
        operation()
    }
}
