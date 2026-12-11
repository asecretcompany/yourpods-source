import Foundation

/// Where this binary is running, for the sync lifecycle decisions in `SyncLifecyclePolicy`.
/// The behavior for each value is a shared pure function, so the iOS suite tests all
/// three, including `.mac`, whose app code the iOS gate never compiles.
enum SyncPlatform: Sendable, Equatable, CaseIterable {
    /// iPhone or iPad: `.background` precedes suspension, and `.active` is an app open.
    case iOS
    /// The iPad app on an Apple silicon Mac: `.active` and `.background` follow window focus.
    case iOSAppOnMac
    /// The native Mac app. Never suspended (`SuspensionGuard` is a no-op there); it comes
    /// forward on `NSApplication` activation.
    case mac

    static var current: SyncPlatform {
        // A value, not a feature: every .mac behavior is a shared function.
        #if os(macOS)
        .mac
        #else
        ProcessInfo.processInfo.isiOSAppOnMac ? .iOSAppOnMac : .iOS
        #endif
    }
}

/// What coming forward does. Decided once, by
/// `BackgroundRefreshService.foregroundAction(platform:now:)`, and carried out by the iOS
/// `.active` handler and the Mac app delegate.
enum ForegroundSyncAction: Sendable, Equatable {
    /// Refresh feeds and run the whole sync, through `refreshAndSync()`.
    case fullSync
    /// A Mac refocus inside the full-sync debounce: pull only the server's now-playing.
    case nowPlayingPull
    /// An iPhone or iPad warm open inside the debounce: the played-state pull, then the now-playing reconcile
    /// (`BackgroundRefreshService.startWarmOpenPull`). Each is decided on its own interval, so either can be off, never both
    /// (that is `.none`).
    case warmOpenPull(playedState: Bool, nowPlaying: Bool)
    case none
}

/// Decides which iOS suspension-defense behaviors apply at runtime.
///
/// The 0xDEAD10CC / 0x8BADF00D defenses — most importantly *cancelling in-flight
/// sync* on `scenePhase == .background` — exist because on a real iOS device,
/// `.background` is the last beat before the process is suspended:
///   - a SQLite write that straddles suspension is killed with `0xDEAD10CC`
///     (the store lives in the app-group container), and
///   - a heavy save that blocks the 5-second termination watchdog is killed
///     with `0x8BADF00D`.
///
/// The same binary also runs as a "Designed for iPad" app on Apple Silicon Macs
/// (`ProcessInfo.processInfo.isiOSAppOnMac == true`). There, `scenePhase` flips
/// to `.background` whenever the window merely loses key focus — e.g. the user
/// switching to a browser to confirm a sync landed. macOS never suspension-kills
/// a process for holding a SQLite lock (it App-Naps / petrifies and resumes), so
/// cancelling sync there is all cost and no benefit: the playback reconcile is a
/// LATE sync step, so an early cancel means the Mac never adopts the server's
/// now-playing / queue. That is the "Mac stays stale" handoff bug.
///
/// This type isolates that runtime decision behind a pure function so it is unit
/// testable without actually running on a Mac (the `.background` scenePhase
/// handler that consumes it lives in a SwiftUI `Scene` and cannot be exercised
/// directly).
enum SyncLifecyclePolicy {

    /// Whether a `scenePhase == .background` transition should cancel in-flight sync.
    ///
    /// - Returns: `true` on iPhone and iPad, where suspension is imminent and the
    ///   in-flight sync must be cancelled. `false` on both Macs: the iOS app on a Mac,
    ///   where `.background` is only focus loss, and the native Mac app, which is never
    ///   suspended.
    static func cancelsInFlightSyncOnBackground(platform: SyncPlatform) -> Bool {
        platform == .iOS
    }

    /// Whether launch attaches the active profile's sync client: everywhere except a Mac
    /// test host. Mac tests run inside the developer's real Mac app, with its real profiles,
    /// so attaching would run the launch pull (flush the outbox, pull episode actions,
    /// restore now-playing) against their real account on every test run. With no client,
    /// nothing in a test run can reach a server. The iOS test host is a simulator with no
    /// real profile, and its tests attach their own clients, so it's unaffected.
    static func attachesSyncProfileAtLaunch(platform: SyncPlatform, isTestHost: Bool) -> Bool {
        !(platform == .mac && isTestHost)
    }

    /// The minimum interval between automatic `scenePhase == .active` foreground
    /// syncs (the debounce that `BackgroundRefreshService.shouldPerformForegroundSync`
    /// enforces).
    ///
    /// On a real iOS device, `.active` fires when the user *opens the app* — a
    /// naturally-spaced event — so a 5-minute debounce avoids redundant syncs on
    /// rapid foreground/background flaps (e.g. answering a notification) without
    /// hurting freshness.
    ///
    /// On a Mac (the iOS app on a Mac, or the native Mac app), `.active` fires every time the window regains key
    /// focus (clicking back from the browser, Cmd-Tab) — potentially many times a
    /// minute. The iOS 5-minute debounce there meant switching from the iPhone to the
    /// Mac window did NOT pull the iPhone's just-changed now-playing ("Mac stays
    /// stale"). The fix for that was a 2-second debounce, which made every refocus a
    /// FULL sync cycle — subscriptions, feeds, actions, stats, queue — and server logs
    /// showed Macs doing exactly that every few seconds.
    ///
    /// The two needs are now split: the full sync waits a minute, and a refocus it
    /// skips pulls only the server's now-playing (`BackgroundRefreshService.
    /// shouldPerformNowPlayingRefocusPull`), coalesced at 2 seconds. The handoff
    /// stays immediate; the rest can wait a minute.
    static func foregroundSyncDebounceInterval(platform: SyncPlatform) -> TimeInterval {
        platform == .iOS ? iOSForegroundSyncDebounce : macForegroundSyncDebounce
    }

    /// Real-iOS debounce: app-open cadence, generous.
    static let iOSForegroundSyncDebounce: TimeInterval = 5 * 60

    /// iOS-app-on-Mac full-sync debounce: at most one full cycle a minute from
    /// window refocus.
    static let macForegroundSyncDebounce: TimeInterval = 60

    /// Coalescing window for the Mac-refocus now-playing pull: only swallows a
    /// burst of duplicate focus events.
    static let macNowPlayingRefocusCoalesce: TimeInterval = 2

    /// iPhone and iPad: the least time between two warm-open played-state pulls.
    static let playedStatePullMinInterval: TimeInterval = 60

    /// Whether an iPhone or iPad warm open that the full-sync debounce skipped should
    /// still make one incremental played-state pull.
    ///
    /// Reopening the app inside the debounce pulled nothing, so an episode finished on
    /// another device or in another app stayed in Up Next until the next full sync. The
    /// pull is the launch pull's (`PlayerManager.refreshPlayedStateFromServer`). Never on
    /// a Mac, whose refocus has its own now-playing pull; never when the full
    /// sync is due, since it pulls itself; never alongside a full sync or the launch pull,
    /// which would race it for the pending cursor; at most once a minute.
    static func shouldPerformPlayedStatePull(platform: SyncPlatform, fullSyncDue: Bool, hasSyncClient: Bool,
                                             pipelineInFlight: Bool, launchPullInFlight: Bool,
                                             lastStartedAt: Date?, now: Date) -> Bool {
        guard platform == .iOS, !fullSyncDue, hasSyncClient, !pipelineInFlight, !launchPullInFlight else { return false }
        guard let lastStartedAt else { return true }
        return now.timeIntervalSince(lastStartedAt) >= playedStatePullMinInterval
    }

    /// iPhone and iPad: the coalescing window for the warm-open now-playing pull. Only swallows a burst of opens.
    static let warmOpenNowPlayingPullCoalesce: TimeInterval = 2

    /// How long a bounded now-playing reconcile waits for its reads, in all: the iPhone and iPad warm open, and the Mac
    /// refocus and menu-bar pull. Then it abandons the one still out and keeps the
    /// local state (a slow or unreachable server never stalls the app). The reads are `GET /playback/current`
    /// and, when that answers with a `nowPlaying: false` row for another episode, a second read of the loaded episode's own row.
    /// A few seconds, not URLSession's 60-second default. The next warm open or full sync tries again.
    static let warmOpenNowPlayingReadTimeout: Duration = .seconds(4)

    /// Whether an iPhone or iPad warm open that the full-sync debounce skipped should also reconcile now-playing: one
    /// `GET /playback/current` (`PlayerManager.reconcileNowPlayingOnWarmOpen`).
    ///
    /// Reopening the app inside the debounce pulled played state only, so a place or an episode another device moved to
    /// (phone, then the web, then the phone) stayed stale here until the next full sync. Never on a Mac, whose refocus has its
    /// own now-playing pull; never when the full sync is due, since it reconciles itself; never alongside a full sync, the
    /// launch pull or a warm-open read already out, each of which reads now-playing; coalesced so a burst of opens makes one
    /// read. Apart from the played-state pull's minute: a reopen inside that minute still reconciles.
    static func shouldPerformWarmOpenNowPlayingPull(platform: SyncPlatform, fullSyncDue: Bool, hasSyncClient: Bool,
                                                    pipelineInFlight: Bool, launchPullInFlight: Bool,
                                                    reconcileInFlight: Bool, lastStartedAt: Date?, now: Date) -> Bool {
        guard platform == .iOS, !fullSyncDue, hasSyncClient, !pipelineInFlight, !launchPullInFlight,
              !reconcileInFlight else { return false }
        guard let lastStartedAt else { return true }
        return now.timeIntervalSince(lastStartedAt) >= warmOpenNowPlayingPullCoalesce
    }
}
