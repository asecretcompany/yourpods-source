import Foundation
import os

/// A completion handler that can be set from any thread and taken exactly once.
///
/// The Watch's background URLSession gives the app a system completion handler that
/// must be called once, after `urlSessionDidFinishEvents`, or watchOS kills the
/// extension (the CAROUSEL watchdog). It's set from the `.backgroundTask(.urlSession)`
/// action, which runs off the main actor, and taken on the main queue — two threads —
/// so it lives behind a lock, and `take()` clears it atomically.
final class TakeOnceHandler: Sendable {
    private let state = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    func set(_ handler: (@Sendable () -> Void)?) {
        state.withLock { $0 = handler }
    }

    /// Returns the handler and clears it in one step. Any later call returns nil.
    func take() -> (@Sendable () -> Void)? {
        state.withLock { handler in
            let taken = handler
            handler = nil
            return taken
        }
    }
}

// MARK: - Waiting for WCSession activation

/// Time limits for a background app refresh on the watch.
enum WatchRefreshTiming {
    /// How long a cold launch waits for `WCSession`'s activation callback before it gives up on the iPhone.
    static let activationWait: TimeInterval = 3
    /// The whole refresh, activation wait and iPhone round trip together. Under the 15 s background budget
    /// (`WatchBackgroundSessionConfig`), which is what the CAROUSEL watchdog enforces.
    static let deadline: TimeInterval = 10
}

/// Holds callers until `WCSession`'s activation callback arrives, and releases each exactly once.
///
/// `WCSession.activate()` is asynchronous: `activationState` stays `.notActivated` until the delegate's
/// `activationDidCompleteWith` runs. A cold `.appRefresh` launch calls `activate()` and then needs to know
/// whether the session came up, so it registers here instead of reading the state in the same turn. A waiter
/// is released either by `markCompleted()` (the callback, on WatchConnectivity's queue) or by `timeOut(_:)`
/// (a deadline timer), whichever comes first, so an unreachable or unpaired iPhone can never stall it.
final class WatchActivationGate: Sendable {
    private struct State {
        var completed = false
        var nextID = 0
        var waiters: [Int: @Sendable (Bool) -> Void] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Runs `handler` once: with `true` when activation completes (at once if it already has), or with `false`
    /// if `timeOut(_:)` is called with the returned id first. The handler runs on the caller's or the
    /// releasing thread, outside the lock.
    @discardableResult
    func whenCompleted(_ handler: @escaping @Sendable (Bool) -> Void) -> Int {
        let (id, completed) = state.withLock { state -> (Int, Bool) in
            let id = state.nextID
            state.nextID += 1
            if !state.completed { state.waiters[id] = handler }
            return (id, state.completed)
        }
        if completed { handler(true) }
        return id
    }

    /// Activation finished (whatever its outcome: callers read `activationState` afterwards). Releases every
    /// waiter with `true`; later waiters run at once.
    func markCompleted() {
        let released = state.withLock { state -> [@Sendable (Bool) -> Void] in
            state.completed = true
            let all = Array(state.waiters.values)
            state.waiters.removeAll()
            return all
        }
        for handler in released { handler(true) }
    }

    /// The deadline passed: releases that waiter with `false` unless activation already released it.
    func timeOut(_ id: Int) {
        let handler = state.withLock { $0.waiters.removeValue(forKey: id) }
        handler?(false)
    }
}
