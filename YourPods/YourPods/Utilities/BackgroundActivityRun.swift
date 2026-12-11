// YourPods/YourPods/Utilities/BackgroundActivityRun.swift
import Foundation

/// How one scheduled background refresh ended.
enum BackgroundActivityOutcome: String, Sendable, Equatable {
    case finished
    /// The run was cancelled, by a defer request or by cancelling the call, so the sync stopped or never started.
    case deferred
    /// A sync was already in flight, so the run started nothing; that sync covers it.
    case skipped
}

/// Runs one scheduled background refresh, and honours a polled "defer" request: the shape of
/// `NSBackgroundActivityScheduler.shouldDefer`, which has no callback. Shared, so the iOS suite
/// tests the Mac's cancellation.
enum BackgroundActivityRun {
    /// Runs `sync`, polling `shouldDefer` with `poll` between checks. A defer cancels the sync.
    /// `skip` is asked first: when it says a sync is already in flight, nothing starts and the outcome is `.skipped`.
    /// Cancelling this call cancels the sync too, because awaiting a Task's value doesn't. The outcome comes from
    /// the sync task, so a defer that arrives after the sync finished can't relabel it.
    @MainActor
    static func run(
        skip: @escaping @MainActor () -> Bool = { false },
        shouldDefer: @escaping @Sendable () -> Bool,
        poll: @escaping @Sendable () async -> Void,
        sync: @escaping @MainActor () async -> Void
    ) async -> BackgroundActivityOutcome {
        if skip() { return .skipped }
        if shouldDefer() { return .deferred }
        // The sync reports whether it was cancelled, in its own turn: the one source of truth for the outcome.
        let syncTask = Task { @MainActor () -> Bool in
            await sync()
            return Task.isCancelled
        }
        let watcher = Task { @MainActor in
            while !Task.isCancelled {
                await poll()
                if Task.isCancelled { return }
                if shouldDefer() {
                    syncTask.cancel()
                    return
                }
            }
        }
        let wasCancelled = await withTaskCancellationHandler {
            await syncTask.value
        } onCancel: {
            syncTask.cancel()
        }
        watcher.cancel()
        return wasCancelled ? .deferred : .finished
    }
}
