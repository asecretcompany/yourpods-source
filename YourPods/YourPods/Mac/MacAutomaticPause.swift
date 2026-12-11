import Foundation
import os

@MainActor
protocol MacAudioDeviceObserving: AnyObject {
    func start(onOutput: @escaping @MainActor (MacPauseOutputSnapshot) -> Void,
               onInput: @escaping @MainActor (MacPauseInputSnapshot) -> Void,
               onInvalidation: @escaping @MainActor () -> Void)
    func stop()
}
@MainActor
final class MacAutomaticPause {
    private static let logger = Logger(subsystem: "com.yourpods", category: "MacAutomaticPause")
    private let observer: any MacAudioDeviceObserving
    private let snapshot: () -> MacPausePlaybackSnapshot
    private let pause: () -> Void
    private let play: () -> Void
    private let onOutputSample: () -> Void
    private var policy = MacAutomaticPausePolicy()
    private var output: MacPauseOutputSnapshot?
    private var active = false

    init(observer: any MacAudioDeviceObserving, snapshot: @escaping () -> MacPausePlaybackSnapshot,
         pause: @escaping () -> Void, play: @escaping () -> Void, callsEnabled: Bool,
         onOutputSample: @escaping () -> Void = {}) {
        self.observer = observer; self.snapshot = snapshot; self.pause = pause; self.play = play
        self.onOutputSample = onOutputSample
        policy.setCallsEnabled(callsEnabled)
    }
    func start() {
        guard !active else { return }
        active = true
        observer.start(onOutput: { [weak self] in self?.outputChanged($0) },
                       onInput: { [weak self] in self?.inputChanged($0) },
                       onInvalidation: { [weak self] in self?.invalidate() })
    }
    func stop() {
        guard active else { return }
        active = false; policy.cancelResume(); output = nil
        observer.stop()
        Self.logger.debug("⟦mac-auto-pause⟧ stop")
    }
    func setCallsEnabled(_ enabled: Bool) {
        policy.setCallsEnabled(enabled)
        if !enabled { Self.logger.debug("⟦mac-auto-pause⟧ cancel reason=preferenceDisabled") }
    }
    static func shouldInstall(isTestHost: Bool) -> Bool { !isTestHost }
    private static var running: MacAutomaticPause?
    static var isRunning: Bool { running != nil }

    /// Installs after the app has wired its managers; hosted tests never construct HAL observers.
    static func install(service: BackgroundRefreshService = .shared) {
        guard shouldInstall(isTestHost: MacForegroundSync.isTestHost) else { return }
        guard running == nil, let player = service.playerManager, let settings = service.settingsManager else { return }
        let audio = player.audioManager
        let controller = MacAutomaticPause(observer: MacAudioDeviceObserver(), snapshot: {
            MacPausePlaybackSnapshot(podcastUrl: audio.currentItem?.podcastUrl, guid: audio.currentItem?.id,
                intendsPlayback: audio.intendsPlayback, commandRevision: audio.macPlaybackCommandRevision)
        }, pause: { player.pause() }, play: { player.play() }, callsEnabled: settings.macPauseDuringCalls,
           onOutputSample: { audio.refreshOutputRouteIsAirPlay() })
        running = controller
        Self.logger.info("⟦mac-auto-pause⟧ install")
        controller.start()
        audio.refreshOutputRouteIsAirPlay()
    }

    /// The preference setter calls this synchronously after persisting its local value.
    static func updateCallsEnabled(_ enabled: Bool) { running?.setCallsEnabled(enabled) }

    /// Ends observation before app termination can save or push playback state.
    static func shutdown() { running?.stop(); running = nil }

    private func invalidate() {
        guard active else { return }
        policy.cancelResume()
        Self.logger.debug("⟦mac-auto-pause⟧ cancel reason=deviceReplacement")
    }
    private func outputChanged(_ sample: MacPauseOutputSnapshot) {
        guard active else { return }
        onOutputSample()
        guard sample.monitoringHealthy, sample.deviceID != nil, sample.kind != .unknown else {
            output = nil; policy.cancelResume()
            Self.logger.debug("⟦mac-auto-pause⟧ cancel reason=outputUnknown")
            return
        }
        guard sample != output else { return }
        let previous = output
        output = sample
        guard let previous else { return }
        Self.logger.debug("⟦mac-auto-pause⟧ cancel reason=routeChanged")
        if policy.outputChanged(old: previous.kind, new: sample.kind) == .pauseForRoute,
           snapshot().intendsPlayback {
            Self.logger.debug("⟦mac-auto-pause⟧ pause reason=route")
            pause()
        }
    }
    private func inputChanged(_ sample: MacPauseInputSnapshot) {
        guard active else { return }
        switch policy.inputChanged(sample, playback: snapshot()) {
        case .pauseForInput:
            Self.logger.debug("⟦mac-auto-pause⟧ pause reason=input")
            pause()
            if let output, output.monitoringHealthy, output.kind != .unknown {
                policy.didPauseForInput(playback: snapshot())
            } else { policy.cancelResume() }
        case .resume:
            guard let output, output.monitoringHealthy, output.kind != .unknown else {
                policy.cancelResume(); return
            }
            Self.logger.debug("⟦mac-auto-pause⟧ resume reason=inputEnded")
            play()
        default: break
        }
    }
}
