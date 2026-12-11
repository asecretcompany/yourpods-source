import AVFoundation
import Foundation
import os

// MARK: - The topic jump cue

/// What plays the topic jump's chime: `AudioManager`, which owns the one audio session. A topic run
/// plays it between two parts and waits for it, so the next part starts after the chime and never over it.
///
/// The cue is not playback. It plays on its own player, on the session the episode already holds, at 1×,
/// outside the episode's effects chain, and it writes nothing to Now Playing. It does not change
/// `isPlaying`, `wantsPlayback`, the current item, the engine's rate or the recovery state, and it never
/// touches the audio session's category or activation. It writes no sync data.
@MainActor
protocol UltraCuePlaying: AnyObject {
    /// Plays the chime once at 1×, outside the episode's effects, and returns when it ends, is stopped,
    /// or cannot play. A second call while one plays stops the first.
    func playCue() async
    /// Ends a playing cue at once; its `playCue()` returns.
    func stopCue()
}

/// The cue's sound source: a seam so tests never touch `AVAudioPlayer`.
@MainActor
protocol UltraCueBackend: AnyObject {
    /// Starts playing; calls `onFinish` exactly once when it ends or fails. Returns false when it cannot
    /// start, and then `onFinish` is not called. `stop()` ends a cue that has not finished without calling
    /// `onFinish`.
    func start(onFinish: @escaping @MainActor () -> Void) -> Bool
    func stop()
}

/// The chime asset. It comes from the server, and the same
/// bytes play on the web and on the phone. The file is `Resources/Sounds/topic-jump.mp3`, a resource of
/// both the iOS and the Mac app, and `sha256` pins it to the server's published value. `UltraChimeProjectTests`
/// checks the constant, the file and both targets; `UltraChimeAssetTests` checks the built bundle.
enum UltraChime {
    static let resourceName = "topic-jump"     // .mp3, bundled flat (no subdirectory) in YourPods and YourPodsMac
    /// The server's published SHA-256 of the chime, lowercase hex.
    static let sha256 = "b3e24c08fe65f56ee4d4d8d66e7ad1ce320896dbd889198372f154d8da34efbc"
    static var bundledURL: URL? { Bundle.main.url(forResource: resourceName, withExtension: "mp3") }
}

extension UltraChime {
    /// The Ultra log. Ids and state words are `.public`; nothing the listener's library holds is logged.
    static let logger = Logger(subsystem: "com.yourpods", category: "ultra")
}

// MARK: - The AVAudioPlayer backend

/// Plays the chime on its own `AVAudioPlayer`, on the audio session the episode already holds.
///
/// It never sets the session's category or activates it, and it never goes near the episode's player, its
/// effects chain (`AudioEffectsTap`) or Now Playing. `enableRate = false` and `volume = 1` pin it to 1×
/// whatever the listener's playback speed is.
///
/// One instance plays one cue. The delegate callbacks are `nonisolated` and hop to the main actor with
/// `performOnMainActor`; `finish(_:)` is the only exit, so the
/// finish callback fires at most once however many of the end, a decode error and the watchdog arrive.
@MainActor
final class UltraAVCueBackend: NSObject, UltraCueBackend, AVAudioPlayerDelegate {
    /// How long past the chime's own length the backend waits before it reports the end itself. An
    /// interrupted player (a call, Siri) pauses and never finishes, and a run waiting on it would hold
    /// the listener in silence. The chime is about a second.
    private static let watchdogSlackSeconds = 2.0

    private let player: AVAudioPlayer
    private var onFinish: (@MainActor () -> Void)?
    private var watchdog: Task<Void, Never>?

    /// Nil when the file cannot be opened as audio.
    init?(url: URL) {
        do {
            player = try AVAudioPlayer(contentsOf: url)
        } catch {
            UltraChime.logger.error("⟦ULTRA⟧ cue: cannot open the chime: \(error.localizedDescription, privacy: .private)")
            return nil
        }
        super.init()
        player.delegate = self
        player.enableRate = false
        player.volume = 1
    }

    func start(onFinish: @escaping @MainActor () -> Void) -> Bool {
        self.onFinish = onFinish
        guard player.prepareToPlay(), player.play() else {
            self.onFinish = nil
            UltraChime.logger.error("⟦ULTRA⟧ cue: the chime did not start")
            return false
        }
        let limit = player.duration + Self.watchdogSlackSeconds
        watchdog = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(limit)) } catch { return }
            self?.finish("watchdog")
        }
        return true
    }

    func stop() {
        onFinish = nil
        watchdog?.cancel()
        watchdog = nil
        player.stop()
    }

    private func finish(_ reason: String) {
        guard let callback = onFinish else { return }
        onFinish = nil
        watchdog?.cancel()
        watchdog = nil
        player.stop()   // a no-op after a natural end; it releases a player the watchdog found interrupted
        UltraChime.logger.debug("⟦ULTRA⟧ cue: finished (\(reason, privacy: .public))")
        callback()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        performOnMainActor { [weak self] in self?.finish(flag ? "ended" : "ended unsuccessfully") }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        performOnMainActor { [weak self] in self?.finish("decode error") }
    }
}
