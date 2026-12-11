// YourPods/YourPods/Mac/MacAppDelegate.swift
import AppKit
import os

/// The Mac app's delegate, attached by `@NSApplicationDelegateAdaptor` in
/// `YourPodsApp`. It logs the app-level lifecycle, which spike M1 compares with SwiftUI's
/// per-window `scenePhase`. `applicationDidBecomeActive` also runs the shared
/// foreground decision (`MacForegroundSync`, P2). It, `applicationDidResignActive` and a seed in
/// `applicationDidFinishLaunching` feed the Ultra refresh scheduler's foreground flag (`MacUltraPolling`).
/// `applicationShouldTerminate` saves on Quit (`MacQuitCoordinator`, P2), `applicationWillFinishLaunching`
/// installs the Dock badge setter, `applicationDidFinishLaunching` installs P3's other hooks, and P4 keeps the app running
/// without a window, reopens it from the Dock, and offers playback in the Dock menu.
///
/// Observers are selector-based, so no closure carries a main-actor check. The handlers are
/// `nonisolated` and hop with `performOnMainActor`: AppKit posts these on main, and if one
/// ever arrived off main, it would be logged late rather than trap.
@MainActor
final class MacAppDelegate: NSObject, NSApplicationDelegate {
    private static let logger = Logger(subsystem: "com.yourpods", category: "AppLifecycle")

    private var isAgentBackgroundLaunch: Bool {
        MacAgentFixture.launchedFixture?.isBackgroundLaunch == true
            || MacAgentConnections.launchedConnections?.isBackgroundLaunch == true
    }

    /// Installs the Dock badge setter before any scene exists: the shared launch `.task` can call
    /// `BadgeService` before `applicationDidFinishLaunching`.
    func applicationWillFinishLaunching(_ notification: Notification) {
        MacDockBadge.install()
    }

    /// AppKit can ask for an untitled window while handling its initial open event.
    /// Decline that request before SwiftUI creates any content for an agent cold launch.
    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        if MacAgentFixture.launchedFixture != nil {
            Self.logger.notice("Private agent fixture untitled window requested background=\(self.isAgentBackgroundLaunch, privacy: .public)")
        }
        return !isAgentBackgroundLaunch
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        log(.didFinishLaunching)
        let windows = NotificationCenter.default
        windows.addObserver(self, selector: #selector(windowDidBecomeMain(_:)),
                            name: NSWindow.didBecomeMainNotification, object: nil)
        windows.addObserver(self, selector: #selector(windowWillClose(_:)),
                            name: NSWindow.willCloseNotification, object: nil)
        windows.addObserver(self, selector: #selector(windowDidMiniaturize(_:)),
                            name: NSWindow.didMiniaturizeNotification, object: nil)
        windows.addObserver(self, selector: #selector(windowDidDeminiaturize(_:)),
                            name: NSWindow.didDeminiaturizeNotification, object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(screensDidSleep(_:)),
                              name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screensDidWake(_:)),
                              name: NSWorkspace.screensDidWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(sessionDidResignActive(_:)),
                              name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        workspace.addObserver(self, selector: #selector(sessionDidBecomeActive(_:)),
                              name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        // P3: the hooks shared code reaches the Mac through.
        MacNowPlaying.install()
        MacBackgroundRefresh.shared.start()
        MacAudioDeviceProbe.startIfRequested()
        // A launch in the background sends no activation change, and Ultra's scheduler starts out
        // foreground: seed it with the current state.
        MacUltraPolling.appDidFinishLaunching(isActive: NSApp.isActive)
        MacAutomaticPause.install()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        log(.didBecomeActive)
        MacAgentFixture.launchedFixture?.completeBackgroundLaunch()
        MacAgentConnections.launchedConnections?.completeBackgroundLaunch()
        // The utility panel has a bounded queue/current pull; ordinary window activation
        // keeps the shared foreground policy, including each profile's full refresh.
        if !MacMenuBarLifecycle.handlePanelActivationIfNeeded() {
            MacForegroundSync.appDidBecomeActive()
        }
        MacDockBadge.appDidBecomeActive()
        MacUltraPolling.appDidBecomeActive()
        MacForegroundUpkeep.appDidBecomeActive()
    }
    func applicationDidResignActive(_ notification: Notification) {
        log(.didResignActive)
        MacUltraPolling.appDidResignActive()
    }
    func applicationDidHide(_ notification: Notification) { log(.didHide) }
    func applicationDidUnhide(_ notification: Notification) { log(.didUnhide) }
    func applicationWillTerminate(_ notification: Notification) {
        MacAutomaticPause.shutdown()
        MacAgentFixture.launchedFixture?.stop()
        MacAgentConnections.launchedConnections?.stop()
        log(.willTerminate)
    }

    /// Quit waits for the saves and up to two seconds of pushes. A test host
    /// quits at once: its process is the developer's real Mac app, and a test run must
    /// not save or push their account.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        log(.shouldTerminate)
        if MacForegroundSync.isTestHost { return terminateNow(.testHost) }
        MacAgentConnections.launchedConnections?.stop()
        MacAutomaticPause.shutdown()
        guard let quit = MacQuitCoordinator.live() else { return terminateNow(.notWired) }
        quit.run { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    /// Closing the last window keeps the app running and playing, like Music.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// A Dock click with no window open brings the main window back. Returning true
    /// lets SwiftUI reopen the window scene.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Self.logger.info("⟦mac-reopen⟧ hasVisibleWindows=\(flag, privacy: .public)")
        // Another helper may encounter this app during its cold launch. Only
        // an active app follows the usual Dock/Finder reopen path.
        guard sender.isActive || !isAgentBackgroundLaunch else { return false }
        return true
    }

    /// The Dock menu, rebuilt each time it opens so it shows the current state.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard let player = BackgroundRefreshService.shared.playerManager else {
            Self.logger.debug("⟦mac-dock⟧ menu unavailable reason=notWired")
            return nil
        }
        return MacDockMenu.make(state: PlaybackMenuCommand.state(of: player), isPlaying: player.isPlaying,
                                target: self, action: #selector(dockMenuItemChosen(_:)))
    }

    /// Runs the Dock menu item the user chose, through the same `PlaybackMenuCommand` the Controls
    /// menu uses. The item's `tag` is its index in `MacDockMenu.commands`. Does nothing, and logs
    /// why, if the tag is unknown or the player is not wired yet.
    @objc private func dockMenuItemChosen(_ sender: NSMenuItem) {
        let service = BackgroundRefreshService.shared
        guard MacDockMenu.commands.indices.contains(sender.tag) else {
            Self.logger.debug("⟦mac-dock⟧ item ignored reason=badTag tag=\(sender.tag, privacy: .public)")
            return
        }
        guard let player = service.playerManager, let settings = service.settingsManager else {
            Self.logger.debug("⟦mac-dock⟧ item ignored reason=notWired")
            return
        }
        MacDockMenu.commands[sender.tag].perform(player: player, settings: settings)
    }

    private func terminateNow(_ reason: MacTerminateNowReason) -> NSApplication.TerminateReply {
        Self.logger.info("\(MacLifecycleLog.terminateNowLine(reason), privacy: .public)")
        return .terminateNow
    }

    @objc nonisolated private func windowDidBecomeMain(_ n: Notification) { hop(.windowDidBecomeMain) }
    @objc nonisolated private func windowWillClose(_ n: Notification) { hop(.windowWillClose) }
    @objc nonisolated private func windowDidMiniaturize(_ n: Notification) { hop(.windowDidMiniaturize) }
    @objc nonisolated private func windowDidDeminiaturize(_ n: Notification) { hop(.windowDidDeminiaturize) }
    @objc nonisolated private func screensDidSleep(_ n: Notification) { hop(.screensDidSleep) }
    @objc nonisolated private func screensDidWake(_ n: Notification) { hop(.screensDidWake) }
    @objc nonisolated private func sessionDidResignActive(_ n: Notification) { hop(.sessionDidResignActive) }
    @objc nonisolated private func sessionDidBecomeActive(_ n: Notification) { hop(.sessionDidBecomeActive) }

    nonisolated private func hop(_ event: MacLifecycleEvent) {
        performOnMainActor { [weak self] in self?.log(event) }
    }

    private func log(_ event: MacLifecycleEvent) {
        let visible = NSApp.windows.filter(\.isVisible).count
        Self.logger.info("\(MacLifecycleLog.line(event, visibleWindows: visible), privacy: .public)")
    }
}
