import Foundation

enum MacOutputKind: Equatable, Sendable { case headphones, bluetooth, builtInSpeakers, other, unknown }
struct MacPausePlaybackSnapshot: Equatable, Sendable {
    var podcastUrl: String?
    var guid: String?
    var intendsPlayback: Bool
    var commandRevision: UInt64
}
struct MacPauseOutputSnapshot: Equatable, Sendable {
    var deviceID: UInt32?
    var dataSourceIDs: [UInt32]?
    var kind: MacOutputKind
    var monitoringHealthy: Bool
}
struct MacPauseInputSnapshot: Equatable, Sendable {
    var deviceID: UInt32?
    var generation: UInt64
    var running: Bool?
    var monitoringHealthy: Bool
}
enum MacPauseAction: Equatable, Sendable { case none, pauseForRoute, pauseForInput, resume }
/// Owns a single microphone pause; unknown samples never imply microphone deactivation.
struct MacAutomaticPausePolicy {
    static let callsPreferenceKey = "macPauseDuringCalls"
    private var enabled = true
    private var lastInput: MacPauseInputSnapshot?
    private var candidate: MacPausePlaybackSnapshot?
    private var owner: MacPausePlaybackSnapshot?

    static func callsEnabled(persisted: Bool?) -> Bool { persisted ?? true }
    static func shouldPause(old: MacOutputKind, new: MacOutputKind) -> Bool {
        (old == .headphones || old == .bluetooth) && new == .builtInSpeakers
    }
    mutating func outputChanged(old: MacOutputKind, new: MacOutputKind) -> MacPauseAction {
        cancelResume()
        return Self.shouldPause(old: old, new: new) ? .pauseForRoute : .none
    }
    mutating func inputChanged(_ input: MacPauseInputSnapshot, playback: MacPausePlaybackSnapshot) -> MacPauseAction {
        let previous = lastInput
        lastInput = input
        guard input.monitoringHealthy, input.deviceID != nil, let running = input.running else {
            cancelResume(); return .none
        }
        if let previous, previous.deviceID != input.deviceID || previous.generation != input.generation {
            cancelResume()
            // A replacement microphone is never the old microphone ending its use.
            if input.generation < previous.generation { return .none }
        }
        if let owner, owner != playback { cancelResume() }
        guard enabled else { cancelResume(); return .none }
        if running {
            guard previous != input, playback.intendsPlayback,
                  playback.podcastUrl != nil, playback.guid != nil else { return .none }
            candidate = playback
            return .pauseForInput
        }
        guard owner != nil else { return .none }
        cancelResume() // Consume before issuing play, including synchronous callbacks.
        return .resume
    }
    mutating func didPauseForInput(playback: MacPausePlaybackSnapshot) {
        guard let candidate, candidate.podcastUrl == playback.podcastUrl, candidate.guid == playback.guid,
              !playback.intendsPlayback, enabled else { cancelResume(); return }
        owner = playback
        self.candidate = nil
    }
    mutating func setCallsEnabled(_ enabled: Bool) {
        self.enabled = enabled
        if !enabled { cancelResume() }
    }
    mutating func cancelResume() { owner = nil; candidate = nil }
}
