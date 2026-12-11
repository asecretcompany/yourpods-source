// YourPods/YourPods/Mac/MacDockBadge.swift
import AppKit

/// Draws `BadgeService`'s unplayed count on the Dock icon.
/// `NSApp.dockTile.badgeLabel` needs no notification permission. On macOS,
/// `UNUserNotificationCenter.setBadgeCount` is unverified: whether it draws on the Dock, whether it
/// needs authorization, and whether it stalls under XCTest.
struct DockTileBadgeCenter: BadgeNotificationCenterProtocol {
    /// The Dock label for a count: none at zero.
    static func label(for count: Int) -> String? { count > 0 ? String(count) : nil }

    func setBadgeCount(_ count: Int) async throws {
        let label = Self.label(for: count)
        await MainActor.run { NSApp.dockTile.badgeLabel = label }
    }
}

/// The Mac's badge wiring.
@MainActor
enum MacDockBadge {
    /// Installs the Dock setter in every process, the test host included, so nothing there reaches
    /// the real `setBadgeCount`, which may stall when awaited inside an XCTest host (unverified, as above).
    static func install(badge: BadgeService = .shared) {
        badge.notificationCenter = DockTileBadgeCenter()
    }

    /// Coming forward recomputes the badge, as iOS does on `.active`. Never in a test host.
    static func refreshesOnActivation(isTestHost: Bool) -> Bool { !isTestHost }

    static func appDidBecomeActive(badge: BadgeService = .shared) {
        guard refreshesOnActivation(isTestHost: MacForegroundSync.isTestHost) else { return }
        Task { await badge.updateBadgeCount() }
    }
}
