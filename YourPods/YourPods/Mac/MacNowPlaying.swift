// YourPods/YourPods/Mac/MacNowPlaying.swift
import MediaPlayer
import os

/// Reports Now Playing state on the Mac. The macOS header says
/// `MPNowPlayingInfoCenter.playbackState` "must be set every time the app begins or halts
/// playback, otherwise remote control functionality may not work as expected", and only the Mac
/// reads it. So the shared engine reports changes through a hook, and this installs it.
@MainActor
enum MacNowPlaying {
    private static let logger = Logger(subsystem: "com.yourpods", category: "AppLifecycle")

    /// A test host never reports: its process is the developer's real Mac app, and a test run
    /// must not take the system's Now Playing slot from whatever they're listening to.
    static func reportsPlaybackState(isTestHost: Bool) -> Bool { !isTestHost }

    /// One log line per reported change, for the hands-on check (spike M2).
    static func line(_ state: MPNowPlayingPlaybackState) -> String {
        "⟦mac-nowplaying⟧ playbackState=\(name(state))"
    }

    private static func name(_ state: MPNowPlayingPlaybackState) -> String {
        switch state {
        case .playing: "playing"
        case .paused: "paused"
        case .stopped: "stopped"
        case .interrupted: "interrupted"
        case .unknown: "unknown"
        @unknown default: "unknown"
        }
    }

    /// Installs the hook at launch. `YourPodsApp.init` wires the managers before
    /// `applicationDidFinishLaunching` runs.
    static func install(service: BackgroundRefreshService = .shared) {
        guard reportsPlaybackState(isTestHost: MacForegroundSync.isTestHost) else {
            logger.info("⟦mac-nowplaying⟧ install=skipped reason=testHost")
            return
        }
        guard let audio = service.audioManager else {
            logger.error("⟦mac-nowplaying⟧ install=skipped reason=notWired")
            return
        }
        audio.onNowPlayingPlaybackStateChanged = { state in
            MPNowPlayingInfoCenter.default().playbackState = state
            logger.info("\(line(state), privacy: .public)")
        }
        logger.info("⟦mac-nowplaying⟧ install=ok")
    }
}
