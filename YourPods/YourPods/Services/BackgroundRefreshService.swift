import Foundation
#if os(iOS)
import BackgroundTasks
#endif
import os

#if os(iOS)
/// The two `BGTaskScheduler` calls scheduling makes, so tests can record them. Registration stays on
/// `BGTaskScheduler.shared` directly (dual-registration rule).
protocol BackgroundTaskScheduling {
    func submit(_ taskRequest: BGTaskRequest) throws
    func cancel(taskRequestWithIdentifier identifier: String)
}

extension BGTaskScheduler: BackgroundTaskScheduling {}
#endif

/// Idempotent, thread-safe wrapper for `BGAppRefreshTask.setTaskCompleted`.
// Concurrency-safety: the lock protects the callback. Completion consumes it once, then
// invokes it outside the lock, releasing its captured system task after completion.
final class BGTaskCompleter: @unchecked Sendable {
    private var completion: ((Bool) -> Void)?
    private let lock = NSLock()

    init(completion: @escaping (Bool) -> Void) {
        self.completion = completion
    }

    func complete(success: Bool = true) {
        lock.lock()
        let completion = completion
        self.completion = nil
        lock.unlock()
        completion?(success)
    }
}

/// Background refresh service using BGTaskScheduler.
/// Runs in the same memory space as the app — can directly update the audio queue.
// Concurrency-safety: the manager references (`podcastManager` … `playerManager`) and `ultraScheduler`
// are assigned once at launch, on main, before `registerTasks()`, and only read afterwards;
// the sync dates are lock-protected. `taskScheduler` is replaced only by tests, on main.
final class BackgroundRefreshService: @unchecked Sendable {
    static let shared = BackgroundRefreshService()
    #if os(iOS)
    static let refreshTaskId = "com.asecretcompany.yourpods.refresh"
    var taskScheduler: any BackgroundTaskScheduling = BGTaskScheduler.shared
    #endif
    
    private let logger = Logger(subsystem: "com.yourpods", category: "BackgroundRefresh")
    
    var podcastManager: PodcastManager?
    var audioManager: AudioManager?
    var settingsManager: SettingsManager?
    var downloadManager: DownloadManager?
    var networkMonitor: NetworkMonitoring?
    var playerManager: PlayerManager?
    /// Ultra's polling scheduler, held so the Mac's app delegate can reach it the way it reaches the managers:
    /// it feeds the scheduler's foreground flag from `applicationDidBecomeActive` / `applicationDidResignActive`. Set once by
    /// `YourPodsApp`. Nothing Ultra runs in this service's refresh work.
    var ultraScheduler: UltraRefreshScheduler?
    
    /// On a background-refresh launch, `setSyncClient`'s launch pull (and the Up Next
    /// played-state write it can make) must not outlive the window any more than the sync
    /// task does. Cancelling it propagates into the tracked pull.
    @MainActor
    func cancelLaunchPlaybackSyncOnExpiration() {
        playerManager?.cancelInFlightPlaybackSync()
    }

    /// The sync dates are written by `performSync()` inside the BGTask's `Task`
    /// (off the main actor) and by the app's scene-phase handler, and read by the
    /// foreground policy on main — so they live behind a lock.
    private let dates = OSAllocatedUnfairLock(initialState: (foregroundSync: Date?.none,
                                                             refocusPull: Date?.none,
                                                             playedStatePull: Date?.none,
                                                             warmOpenNowPlayingPull: Date?.none))

    /// Tracks the last time a foreground sync ran, for debounce logic.
    var lastForegroundSyncDate: Date? {
        get { dates.withLock { $0.foregroundSync } }
        set { dates.withLock { $0.foregroundSync = newValue } }
    }

    /// Whether a foreground sync should run based on the debounce interval.
    ///
    /// The interval is platform-aware (see `SyncLifecyclePolicy`): 5 minutes on a
    /// real iOS device (`.active` == app-open), 60 seconds on a Mac (`.active` ==
    /// window refocus). A Mac refocus inside that minute still pulls
    /// the other device's now-playing — see `shouldPerformNowPlayingRefocusPull`.
    ///
    /// - Parameters:
    ///   - platform: defaults to the live `SyncPlatform.current`; injected for tests.
    ///   - now: defaults to `Date()`; injected for deterministic debounce tests.
    func shouldPerformForegroundSync(
        platform: SyncPlatform = .current,
        now: Date = Date()
    ) -> Bool {
        guard let lastSync = lastForegroundSyncDate else {
            // Never synced before — should sync
            return true
        }
        let interval = SyncLifecyclePolicy.foregroundSyncDebounceInterval(platform: platform)
        return now.timeIntervalSince(lastSync) >= interval
    }
    
    /// Tracks the last Mac-refocus now-playing pull, for its coalescing window.
    var lastNowPlayingRefocusPullDate: Date? {
        get { dates.withLock { $0.refocusPull } }
        set { dates.withLock { $0.refocusPull = newValue } }
    }

    /// Whether a Mac window refocus that the full-sync debounce skipped should
    /// still pull the server's now-playing (one `GET /playback/current`).
    ///
    /// This is what keeps the iPhone → Mac handoff immediate now that the full sync
    /// waits a minute: never on iPhone or iPad (`.active` is app-open there, and the warm
    /// open has its own now-playing pull: `shouldPerformWarmOpenNowPlayingPull`), never when the
    /// full sync runs (it reconciles now-playing itself), and coalesced so a burst
    /// of duplicate focus events makes one request.
    func shouldPerformNowPlayingRefocusPull(
        platform: SyncPlatform = .current,
        now: Date = Date()
    ) -> Bool {
        guard platform != .iOS, lastForegroundSyncDate != nil,
              !shouldPerformForegroundSync(platform: platform, now: now) else {
            return false
        }
        // One request to the YourPods server: not while a 429's Retry-After is running (gap5-3).
        guard !(podcastManager?.syncBackoff.isBlocked(now: now) ?? false) else { return false }
        guard let lastPull = lastNowPlayingRefocusPullDate else { return true }
        return now.timeIntervalSince(lastPull) >= SyncLifecyclePolicy.macNowPlayingRefocusCoalesce
    }

    /// When the last warm-open played-state pull started — stamped at the start, so a
    /// burst of opens makes one request.
    var lastPlayedStatePullStartedAt: Date? {
        get { dates.withLock { $0.playedStatePull } }
        set { dates.withLock { $0.playedStatePull = newValue } }
    }

    /// Whether this warm open should pull played state. See
    /// `SyncLifecyclePolicy.shouldPerformPlayedStatePull`.
    @MainActor
    func shouldPerformPlayedStatePull(
        platform: SyncPlatform = .current,
        now: Date = Date()
    ) -> Bool {
        // One request to the YourPods server: not while a 429's Retry-After is running (gap5-3).
        guard !(podcastManager?.syncBackoff.isBlocked(now: now) ?? false) else { return false }
        return SyncLifecyclePolicy.shouldPerformPlayedStatePull(
            platform: platform,
            fullSyncDue: shouldPerformForegroundSync(platform: platform, now: now),
            hasSyncClient: podcastManager?.currentSyncClient != nil,
            pipelineInFlight: podcastManager?.hasSyncPipelineInFlight ?? false,
            launchPullInFlight: playerManager?.isLaunchPullInFlight ?? false,
            lastStartedAt: lastPlayedStatePullStartedAt,
            now: now
        )
    }

    /// When the last warm-open now-playing pull started — stamped at the start, so a
    /// burst of opens makes one read.
    var lastWarmOpenNowPlayingPullStartedAt: Date? {
        get { dates.withLock { $0.warmOpenNowPlayingPull } }
        set { dates.withLock { $0.warmOpenNowPlayingPull = newValue } }
    }

    /// Whether this warm open should also reconcile now-playing. See
    /// `SyncLifecyclePolicy.shouldPerformWarmOpenNowPlayingPull`.
    @MainActor
    func shouldPerformWarmOpenNowPlayingPull(
        platform: SyncPlatform = .current,
        now: Date = Date()
    ) -> Bool {
        // One request to the YourPods server: not while a 429's Retry-After is running (gap5-3).
        guard !(podcastManager?.syncBackoff.isBlocked(now: now) ?? false) else { return false }
        return SyncLifecyclePolicy.shouldPerformWarmOpenNowPlayingPull(
            platform: platform,
            fullSyncDue: shouldPerformForegroundSync(platform: platform, now: now),
            hasSyncClient: podcastManager?.currentSyncClient != nil,
            pipelineInFlight: podcastManager?.hasSyncPipelineInFlight ?? false,
            launchPullInFlight: playerManager?.isLaunchPullInFlight ?? false,
            reconcileInFlight: playerManager?.isWarmOpenReconcileInFlight ?? false,
            lastStartedAt: lastWarmOpenNowPlayingPullStartedAt,
            now: now
        )
    }

    /// What coming forward does: the full sync when its debounce allows,
    /// else a Mac's now-playing pull, else an iPhone or iPad's warm-open pulls: played
    /// state and the now-playing reconcile, each on its own interval. The iOS `.active`
    /// handler and the Mac app delegate both carry out this one decision. A Mac's now-playing
    /// pull is never decided while a full sync or the launch pull is in flight.
    @MainActor
    func foregroundAction(platform: SyncPlatform = .current, now: Date = Date()) -> ForegroundSyncAction {
        if shouldPerformForegroundSync(platform: platform, now: now) { return .fullSync }
        if shouldPerformNowPlayingRefocusPull(platform: platform, now: now) {
            // Like the warm open (`shouldPerformWarmOpenNowPlayingPull`), never alongside a full sync or the launch pull: each
            // reads now-playing itself, and a second read would race it. Nothing is stamped, so the next refocus is eligible at once.
            guard !(podcastManager?.hasSyncPipelineInFlight ?? false), !(playerManager?.isLaunchPullInFlight ?? false) else {
                logger.info("foregroundAction: Mac refocus pull skipped — a full sync or the launch pull is reading now-playing")
                return .none
            }
            return .nowPlayingPull
        }
        let playedState = shouldPerformPlayedStatePull(platform: platform, now: now)
        let nowPlaying = shouldPerformWarmOpenNowPlayingPull(platform: platform, now: now)
        guard playedState || nowPlaying else { return .none }
        return .warmOpenPull(playedState: playedState, nowPlaying: nowPlaying)
    }

    /// Carries out an iPhone or iPad warm open (`.warmOpenPull`). Each pull it starts is
    /// stamped before this returns, so a burst of `.active` events, decided one after
    /// another on the main actor, makes one request of each kind. The pulls run in the
    /// returned task: the played-state pull first, so an episode finished elsewhere is
    /// applied before the reconcile looks at what is loaded, then the now-playing
    /// reconcile (`PlayerManager.reconcileNowPlayingOnWarmOpen`), whose reads (the now-playing read and the fallback read of the
    /// loaded episode's own row) share one bounded budget.
    ///
    /// A warm open never stalls the app. This returns at once and
    /// nothing the listener does waits on the task (no UI, launch step, Play or Up Next).
    /// The `.active` handler keeps it in `foregroundSyncTask`, so `.background` cancels
    /// it. Pull only, beside the Mac refocus pull: no push, no orchestrator
    /// step, so it does not go through `refreshAndSync()`.
    @MainActor
    func startWarmOpenPull(playedState: Bool, nowPlaying: Bool, now: Date = Date()) -> Task<Void, Never> {
        if playedState { lastPlayedStatePullStartedAt = now }
        if nowPlaying { lastWarmOpenNowPlayingPullStartedAt = now }
        let playerManager = self.playerManager
        return Task { @MainActor in
            guard let playerManager else { return }
            if playedState { await playerManager.refreshPlayedStateFromServer() }
            guard nowPlaying, !Task.isCancelled else { return }
            await playerManager.reconcileNowPlayingOnWarmOpen()
        }
    }

    /// Compute the refresh interval in seconds from the user's setting.
    /// Returns the `backgroundRefreshInterval` (in minutes) converted to seconds.
    /// Falls back to 60 minutes if `settingsManager` is nil.
    @MainActor
    func computeRefreshInterval() -> TimeInterval {
        let intervalMinutes = settingsManager?.backgroundRefreshInterval ?? 60
        return TimeInterval(intervalMinutes) * 60
    }
    
    /// Whether the background task should run a sync.
    /// Checks the user's `backgroundRefreshEnabled` setting.
    /// Returns `false` when `settingsManager` is nil (safety guard).
    @MainActor
    func shouldPerformBackgroundSync() -> Bool {
        guard let settingsManager else {
            logger.warning("shouldPerformBackgroundSync: settingsManager not available")
            return false
        }
        return settingsManager.backgroundRefreshEnabled
    }
    
    /// Perform a foreground sync cycle.
    /// Always runs regardless of `backgroundRefreshEnabled` — the user explicitly
    /// opened the app, so they expect fresh data.
    func performForegroundSync() async {
        logger.info("performForegroundSync: starting foreground sync cycle")
        guard let outcome = await runRefreshAndSync(isBackground: false, caller: "performForegroundSync") else { return }

        // refreshAndSync returns normally after cooperative cancellation (it
        // never throws) — a cancelled sync did essentially nothing, so it must
        // not stamp the debounce, or the next real foreground sync gets
        // silently suppressed for 5 minutes. The pipeline's own outcome is the
        // test: it can be cancelled (lifecycle, displacement) while this caller is not.
        guard outcome.completed, !Task.isCancelled else {
            logger.info("performForegroundSync: \(Self.notStampedReason(outcome), privacy: .public) — not stamping lastForegroundSyncDate")
            return
        }
        lastForegroundSyncDate = Date()
        logger.info("performForegroundSync: complete")
    }
    
    /// Perform a background sync cycle (subscription sync + feed refresh + episode actions).
    /// Only runs if the user has background refresh enabled.
    /// Called by `handleRefresh()` (the `BGAppRefreshTask` handler).
    @MainActor
    @discardableResult
    func performSync() async -> BackgroundRefreshOutcome {
        guard !Task.isCancelled else { return .cancelled }
        guard podcastManager != nil, playerManager != nil, downloadManager != nil, settingsManager != nil else {
            logger.warning("performSync: required manager not available")
            return .incomplete
        }
        // Gate: respect the user's background refresh toggle
        guard shouldPerformBackgroundSync() else {
            logger.info("performSync: skipped — backgroundRefreshEnabled is false")
            return .disabled
        }
        
        logger.info("performSync: starting background sync cycle")
        guard let outcome = await runRefreshAndSync(isBackground: true, caller: "performSync") else { return .incomplete }

        // refreshAndSync returns normally after cooperative cancellation (it
        // never throws) — a BGTask that expired mid-sync did essentially
        // nothing (RSS refresh may never have run), so it must not stamp the
        // debounce, or the next real foreground sync gets silently suppressed
        // for 5 minutes. A foreground refresh displacing this sync cancels the
        // pipeline, not this task, so the outcome is checked too.
        guard outcome.completed, !Task.isCancelled else {
            logger.info("performSync: \(Self.notStampedReason(outcome), privacy: .public) — not stamping lastForegroundSyncDate")
            return Task.isCancelled ? .cancelled : .incomplete
        }
        lastForegroundSyncDate = Date()
        logger.info("performSync: background sync cycle complete")
        return .completed
    }

    /// What to say when a cycle does not stamp the debounce: its server half failed (a refused subscription pull, or a
    /// 429's Retry-After still running; the local half ran), or it was cancelled.
    private static func notStampedReason(_ outcome: PodcastManager.SyncRunOutcome) -> String {
        outcome.serverHalfFailed ? "server half did not run to the end, local half ran" : "cancelled"
    }

    /// Runs the shared sync on the main actor, where the managers live. Reading
    /// `settingsManager` on the BG task's executor and sending it to the main actor was
    /// a data race (Swift 6: `sending 'settingsManager'`). Returns nil when a manager
    /// isn't wired yet; the caller then skips its timestamp.
    @MainActor
    private func runRefreshAndSync(isBackground: Bool, caller: String) async -> PodcastManager.SyncRunOutcome? {
        guard let podcastManager else { logger.warning("\(caller, privacy: .public): podcastManager not available"); return nil }
        guard let playerManager else { logger.warning("\(caller, privacy: .public): playerManager not available"); return nil }
        guard let downloadManager else { logger.warning("\(caller, privacy: .public): downloadManager not available"); return nil }
        guard let settingsManager else { logger.warning("\(caller, privacy: .public): settingsManager not available"); return nil }
        let userStrategy = settingsManager.syncConflictStrategy
        // In background context, .ask can't show UI — fall back to .deviceWins
        // (preserves local positions; conflicts surface on next foreground sync).
        let strategy: SyncStrategy = (isBackground && userStrategy == .ask) ? .deviceWins : userStrategy
        return await podcastManager.refreshAndSyncReportingOutcome(
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            strategy: strategy,
            isBackground: isBackground
        )
    }
    
    func registerTasks() {
        #if os(iOS)
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.refreshTaskId,
            using: nil
        ) { [weak self] task in
            guard let refresh = task as? BGAppRefreshTask else {
                // The system hands an app-refresh identifier an app-refresh task; if that ever changes, end it rather than trap.
                self?.logger.error("registerTasks: expected a BGAppRefreshTask, got \(String(describing: type(of: task)), privacy: .public)")
                task.setTaskCompleted(success: false)
                return
            }
            self?.handleRefresh(task: refresh)
        }
        #endif
    }
    
    @MainActor
    func scheduleRefresh() {
        #if os(iOS)
        // Don't schedule if the user has disabled background refresh
        guard shouldPerformBackgroundSync() else {
            logger.info("scheduleRefresh: skipped — backgroundRefreshEnabled is false")
            // A request submitted while it was on would still wake the app once. Only when the user turned it
            // off: before launch wires the settings, a pending request is left alone.
            if settingsManager != nil { cancelScheduledRefresh() }
            return
        }
        
        let interval = computeRefreshInterval()
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshTaskId)
        request.earliestBeginDate = Date(timeIntervalSinceNow: interval)
        
        do {
            try taskScheduler.submit(request)
            logger.info("Background refresh scheduled with interval: \(Int(interval / 60)) minutes")
        } catch {
            logger.error("Failed to schedule refresh: \(error.localizedDescription)")
        }
        #endif
    }
    
    /// Cancel all pending background refresh tasks.
    /// Called by `scheduleRefresh()` while the user has background refresh turned off.
    func cancelScheduledRefresh() {
        #if os(iOS)
        taskScheduler.cancel(taskRequestWithIdentifier: Self.refreshTaskId)
        logger.info("Background refresh cancelled")
        #endif
    }
    
    #if os(iOS)
    private func handleRefresh(task: BGAppRefreshTask) {
        let completer = BGTaskCompleter { [logger] success in
            task.setTaskCompleted(success: success)
            logger.info("Background refresh: setTaskCompleted(success: \(success))")
        }
        let run = BackgroundRefreshRun(completer: completer)
        task.expirationHandler = { [logger, weak self] in
            logger.info("Background refresh: expiration fired — cancelling sync task and launch pull")
            run.expire()
            Task { @MainActor in self?.cancelLaunchPlaybackSyncOnExpiration() }
        }
        run.start { [self] in
            guard !Task.isCancelled else { return .cancelled }
            await MainActor.run { scheduleRefresh() }
            return await performSync()
        }

    }
    #endif
}
