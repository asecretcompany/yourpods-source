import Foundation
import AVFoundation
import os

/// Ensures the playback audio-session configuration, then attempts activation (`activate()`), or only the
/// configuration (`configure()`, at launch). Injected activators replace the whole operation, including category setup.
protocol AudioSessionActivating: Sendable {
    /// Failures are logged; they do not unwind a playback request.
    nonisolated func activate() async
    /// Applies the playback configuration without activating the session. Failures are logged.
    nonisolated func configure() async
}

extension AudioSessionActivating {
    /// Test doubles that only observe activation need not configure.
    nonisolated func configure() async {}
}

/// Serializes process-wide session work on an explicit non-main queue. Merely
/// declaring an async method nonisolated does not guarantee its execution thread
/// under every Swift concurrency setting. The synchronous SDK calls stay here
/// because the asynchronous activation API requires iOS 27; our floor is iOS 18.
struct AVAudioSessionActivator: AudioSessionActivating {
    private static let logger = Logger(subsystem: "com.yourpods", category: "audio")
    #if os(iOS)
    private static let queue = DispatchQueue(label: "com.yourpods.audio-session", qos: .userInitiated)
    private let session: any AudioSessionBackend

    init(session: any AudioSessionBackend = SystemAudioSessionBackend()) {
        self.session = session
    }
    #endif

    nonisolated func activate() async {
        #if os(iOS)
        await onSessionQueue {
            guard applyPlaybackConfiguration() else { return }
            do {
                try session.activate()
            } catch {
                Self.logger.warning("Failed to activate audio session: \(error.localizedDescription)")
            }
        }
        #endif
    }

    /// Configures without activating. Setting a category interrupts no other app's audio; activating a `.playback`
    /// session does, so launch configures and only a play request activates.
    nonisolated func configure() async {
        #if os(iOS)
        await onSessionQueue { _ = applyPlaybackConfiguration() }
        #endif
    }

    #if os(iOS)
    private nonisolated func onSessionQueue(_ body: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Self.queue.async {
                // A cancelled caller still receives completion: these synchronous
                // framework calls cannot be interrupted. Callers own late-result guards.
                defer { continuation.resume() }
                body()
            }
        }
    }

    /// False when configuration failed, so activation must not follow.
    private nonisolated func applyPlaybackConfiguration() -> Bool {
        do {
            // Read system state each time. Media-services reset can discard
            // the configuration, so an app-cached ready flag is insufficient.
            let current = session.configuration
            if current != .playback {
                // Reconfiguring tears down the live route state (AirPlay
                // included), so a drift mid-session must be visible in logs.
                Self.logger.info("Audio session configuration drifted (category \(current.category.rawValue), mode \(current.mode.rawValue), policy \(String(describing: current.policy)), options \(current.options.rawValue)) — reapplying playback configuration")
                try session.configure(.playback)
            }
            return true
        } catch {
            Self.logger.warning("Failed to configure audio session: \(error.localizedDescription)")
            return false
        }
    }
    #endif
}

#if os(iOS)
struct AudioSessionConfiguration: Equatable, Sendable {
    var category: AVAudioSession.Category
    var mode: AVAudioSession.Mode
    var policy: AVAudioSession.RouteSharingPolicy
    var options: AVAudioSession.CategoryOptions

    static let playback = Self(category: .playback, mode: .spokenAudio, policy: .longFormAudio, options: [])
}

/// Synchronous SDK boundary; the activator runs every member on its shared queue.
protocol AudioSessionBackend: Sendable {
    var configuration: AudioSessionConfiguration { get }
    func configure(_ configuration: AudioSessionConfiguration) throws
    func activate() throws
}

struct SystemAudioSessionBackend: AudioSessionBackend {
    var configuration: AudioSessionConfiguration {
        let session = AVAudioSession.sharedInstance()
        return .init(category: session.category, mode: session.mode,
                     policy: session.routeSharingPolicy, options: session.categoryOptions)
    }

    func configure(_ configuration: AudioSessionConfiguration) throws {
        try AVAudioSession.sharedInstance().setCategory(configuration.category, mode: configuration.mode,
                                                       policy: configuration.policy, options: configuration.options)
    }

    func activate() throws { try AVAudioSession.sharedInstance().setActive(true) }
}
#endif
