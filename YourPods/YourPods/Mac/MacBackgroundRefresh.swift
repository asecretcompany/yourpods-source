// YourPods/YourPods/Mac/MacBackgroundRefresh.swift
import Foundation
import Observation
import os

/// Background refresh on the Mac. An `NSBackgroundActivityScheduler` runs
/// `BackgroundRefreshService.performSync()` at the user's interval while the app is running.
/// There's no launch agent. It follows the Background Refresh toggle and interval as they
/// change. The iOS `BGTaskScheduler` stubs in `BackgroundRefreshService` stay no-ops here.
///
/// It never schedules in an XCTest host: that process is the developer's real Mac app.
@MainActor
final class MacBackgroundRefresh {
    static let shared = MacBackgroundRefresh()
    /// The iOS task's identifier (`BackgroundRefreshService.refreshTaskId`).
    static let identifier = "com.asecretcompany.yourpods.refresh"
    private static let logger = Logger(subsystem: "com.yourpods", category: "AppLifecycle")

    /// What `reconcile` does to the scheduler.
    enum Change: Equatable {
        case start(TimeInterval)
        case restart(TimeInterval)
        case stop
        case none
    }

    /// Compares the settings with what's scheduled. A test host never schedules.
    static func change(enabled: Bool, interval: TimeInterval, scheduled: TimeInterval?,
                       isTestHost: Bool) -> Change {
        guard enabled, !isTestHost else { return scheduled == nil ? .none : .stop }
        guard let scheduled else { return .start(interval) }
        return scheduled == interval ? .none : .restart(interval)
    }

    /// One log line per run, for the hands-on check.
    static func runLine(_ outcome: BackgroundActivityOutcome) -> String {
        "⟦mac-refresh⟧ run outcome=\(outcome.rawValue)"
    }

    private var scheduler: NSBackgroundActivityScheduler?
    private var scheduledInterval: TimeInterval?

    /// Whether a scheduler exists. The test host must never have one.
    var isScheduled: Bool { scheduler != nil }

    /// Schedules from the current settings, then follows them. Called once, at launch.
    func start(service: BackgroundRefreshService = .shared) {
        reconcile(service: service)
        followSettings(service: service)
    }

    private func reconcile(service: BackgroundRefreshService) {
        let change = Self.change(enabled: service.shouldPerformBackgroundSync(),
                                 interval: service.computeRefreshInterval(),
                                 scheduled: scheduledInterval,
                                 isTestHost: MacForegroundSync.isTestHost)
        Self.logger.info("⟦mac-refresh⟧ reconcile change=\(String(describing: change), privacy: .public)")
        switch change {
        case .none:
            return
        case .stop:
            invalidate()
        case .start(let interval), .restart(let interval):
            invalidate()
            schedule(every: interval, service: service)
        }
    }

    private func invalidate() {
        scheduler?.invalidate()
        scheduler = nil
        scheduledInterval = nil
    }

    private func schedule(every interval: TimeInterval, service: BackgroundRefreshService) {
        let activity = NSBackgroundActivityScheduler(identifier: Self.identifier)
        activity.repeats = true
        activity.interval = interval
        // Concurrency-safety: the activity isn't Sendable. It is captured only so the run can poll
        // `shouldDefer`, which Apple documents for exactly this; the reads happen on the main actor.
        nonisolated(unsafe) let deferral = activity
        activity.schedule { completion in
            Task { @MainActor in
                // A scheduled run never joins a sync that is already running: a later defer would cancel the
                // user's own sync. Known gap: a sync can still start between this check and the funnel,
                // because `performSync` hops actors. The complete fix is in the shared funnel (a follow-up).
                let outcome = await BackgroundActivityRun.run(
                    skip: { service.podcastManager?.hasSyncPipelineInFlight == true },
                    shouldDefer: { deferral.shouldDefer },
                    poll: { try? await Task.sleep(for: .seconds(5)) },
                    sync: { _ = await service.performSync() })
                Self.logger.info("\(Self.runLine(outcome), privacy: .public)")
                completion(outcome == .deferred ? .deferred : .finished)
            }
        }
        scheduler = activity
        scheduledInterval = interval
    }

    /// Reconciles again whenever the toggle or the interval changes.
    private func followSettings(service: BackgroundRefreshService) {
        guard let settings = service.settingsManager else {
            Self.logger.error("⟦mac-refresh⟧ follow=skipped reason=notWired")
            return
        }
        withObservationTracking {
            _ = settings.backgroundRefreshEnabled
            _ = settings.backgroundRefreshInterval
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.reconcile(service: service)
                self?.followSettings(service: service)
            }
        }
    }
}
