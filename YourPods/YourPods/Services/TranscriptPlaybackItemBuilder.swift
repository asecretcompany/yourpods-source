import Foundation

enum TranscriptPlaybackItemBuilder {
    /// - Parameter localAudioPolicy: how the engine finds a downloaded copy. `.verifiedSource`, the
    ///   default, is for passage playback: the transcribed bytes must be the ones played, so only
    ///   a checked provenance row may stand in for the download. A whole-episode play has no such
    ///   need and passes `.legacyGUID`, the lookup an ordinary play uses.
    static func build(_ snapshot: PlaybackEpisodeSnapshot, position: TimeInterval,
                      localAudioPolicy: LocalAudioResolutionPolicy = .verifiedSource) -> QueueItem? {
        var item = snapshot.queueItem
        guard !item.id.isEmpty, !item.podcastUrl.isEmpty, !item.audioUrl.isEmpty,
              position.isFinite, position >= 0, position < Double(Int.max) else { return nil }
        item.positionSeconds = Int(position)
        item.localAudioResolutionPolicy = localAudioPolicy
        return item
    }
}
