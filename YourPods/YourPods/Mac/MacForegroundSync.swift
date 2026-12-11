// YourPods/YourPods/Mac/MacForegroundSync.swift
import Foundation
import os

/// What the Mac app does when it comes forward.
///
/// The decision is the shared `BackgroundRefreshService.foregroundAction(platform:now:)`, the
/// one the iOS `.active` handler carries out too. This type carries it out on the Mac, from
/// the app delegate's `applicationDidBecomeActive`, the preferred direction, as measured
/// on a running Mac.
///
/// It never runs inside an XCTest host. Mac tests run inside the real Mac app, with the
/// developer's real profile and store, so a sync there would write their real account.
@MainActor
enum MacForegroundSync {
    private static let logger = Logger(subsystem: "com.yourpods", category: "AppLifecycle")

    /// Whether XCTest is loaded into this process, which makes it the Mac test host.
    static var isTestHost: Bool { NSClassFromString("XCTestCase") != nil }

    /// The action to run: the decided one, except in a test host, which runs none.
    static func action(_ decided: ForegroundSyncAction, isTestHost: Bool) -> ForegroundSyncAction {
        isTestHost ? .none : decided
    }

    /// Carries out the shared foreground decision when the Mac app becomes active.
    static func appDidBecomeActive(service: BackgroundRefreshService = .shared) {
        let decided = service.foregroundAction(platform: .mac)
        let run = action(decided, isTestHost: isTestHost)
        logger.info("⟦mac-sync⟧ trigger=didBecomeActive decided=\(String(describing: decided), privacy: .public) action=\(String(describing: run), privacy: .public)")
        switch run {
        case .fullSync:
            Task { await service.performForegroundSync() }
        case .nowPlayingPull:
            service.lastNowPlayingRefocusPullDate = Date()
            Task { await service.playerManager?.reconcileNowPlayingWithServer() }
        case .warmOpenPull, .none:
            // The policy never decides .warmOpenPull for .mac: that's an iPhone or iPad warm open.
            break
        }
    }
}
