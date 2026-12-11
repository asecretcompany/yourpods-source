import Foundation
import WatchKit
import WatchConnectivity
import Combine
import os

/// Manages watchOS background app refresh tasks.
///
/// Schedules periodic `WKApplicationRefreshBackgroundTask` to keep the
/// watch app's queue data fresh by reading the latest application context
/// from WatchConnectivity.
// Concurrency-safety: `isProcessing`, the only mutable property, is accessed only on the main actor.
class BackgroundRefreshManager: ObservableObject, @unchecked Sendable {
    static let shared = BackgroundRefreshManager()
    
    /// The background refresh task identifier.
    static let refreshTaskId = "com.asecretcompany.yourpods.watch.refresh"
    
    /// Minimum interval between refreshes (15 minutes).
    private let refreshInterval: TimeInterval = 15 * 60
    
    private let logger = Logger(subsystem: "com.yourpods", category: "WatchBackgroundRefresh")
    
    /// CAROUSEL FIX: Guard against overlapping refresh handlers.
    /// If the system delivers multiple background wakes before the previous one
    /// completes, processing both would double the main-thread work.
    private var isProcessing = false
    
    private init() {}
    
    // MARK: - Scheduling
    
    /// Schedule the next background refresh.
    /// Call on app launch and after each completed refresh.
    /// `WKApplication` is main-actor isolated, so this is too.
    @MainActor func scheduleNextRefresh() {
        let preferredDate = Date(timeIntervalSinceNow: refreshInterval)
        
        WKApplication.shared().scheduleBackgroundRefresh(
            withPreferredDate: preferredDate,
            // .backgroundTask(.appRefresh(id)) matches on userInfo — with nil
            // userInfo the handler never runs and the task expires unhandled.
            userInfo: Self.refreshTaskId as NSString
        ) { @Sendable [self] error in
            // `@Sendable`: WatchKit may call this from any queue, so it must not inherit
            // the main-actor isolation (and its runtime check) from this method.
            if let error = error {
                logger.error("Failed to schedule: \(error.localizedDescription)")
            } else {
                logger.debug("Scheduled next refresh for \(preferredDate)")
            }
        }
    }
    
    // MARK: - Handling
    
    /// Handle a background refresh task.
    /// Reads the latest application context from WatchConnectivity.
    ///
    /// IMPORTANT: completion() must be called exactly once, AFTER all processing
    /// is done. Calling it too early causes queue updates to arrive during
    /// app suspension → CAROUSEL watchdog kill.
    @MainActor @discardableResult
    func handleRefresh(latch: WatchRefreshCancellationLatch, completion: @escaping @Sendable () -> Void) -> WatchRefreshRun? {
        guard !isProcessing else {
            logger.warning("Refresh already in progress — skipping")
            completion()
            return nil
        }
        isProcessing = true
        logger.info("Handling background refresh")
        WatchDiagnosticLog.shared.log("BG_REFRESH_START")

        let coordinator = WatchRefreshCoordinator(
            waitForActivation: { callback in
                WatchSessionManager.shared.whenActivated(timeout: WatchRefreshTiming.activationWait) { activated in
                    callback(activated)
                }
            },
            scheduleDeadline: { callback in
                let deadline = DispatchWorkItem {
                    Task { @MainActor in callback() }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + WatchRefreshTiming.deadline, execute: deadline)
                return { deadline.cancel() }
            },
            isActivated: { [self] in
                guard WCSession.default.activationState == .activated else {
                    logger.warning("WCSession not activated, skipping")
                    return false
                }
                return true
            },
            readContext: { [self] in
                let context = WCSession.default.receivedApplicationContext
                guard let queue = context["queue"] as? [[String: Any]] else {
                    logger.debug("No queue data in application context")
                    return nil
                }
                logger.info("Refreshed queue with \(queue.count) items from application context")
                return queue
            },
            isReachable: { WCSession.default.isReachable },
            send: { [self] reply, failure in
                WCSession.default.sendMessage(
                    ["command": "refresh_queue"],
                    replyHandler: { @Sendable [self] data in
                        logger.info("Received fresh queue from iPhone")
                        // Concurrency-safety: WCSession's property-list reply is immutable after receipt
                        // and is read only by the main-actor callback below.
                        nonisolated(unsafe) let data = data
                        DispatchQueue.main.async { reply(data["queue"] as? [[String: Any]]) }
                    },
                    errorHandler: { @Sendable [self] error in
                        logger.error("Failed to reach iPhone: \(error.localizedDescription)")
                        DispatchQueue.main.async { failure() }
                    }
                )
            },
            apply: { WatchSessionManager.shared.applyQueueData($0) },
            isCancelled: { !latch.begin() }
        )
        return coordinator.start { [self] in finishRefresh(completion) }
    }

    /// Ends a refresh: schedules the next one, then signals completion, in that order.
    @MainActor private func finishRefresh(_ completion: @Sendable () -> Void) {
        isProcessing = false
        scheduleNextRefresh()
        WatchDiagnosticLog.shared.log("BG_REFRESH_DONE")
        completion()
    }
}
