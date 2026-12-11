import Foundation

/// Immutable saved-passage identity shared by library search and canonical playback consumers.
struct TranscriptSearchResult: Identifiable, Sendable {
    let episode: TranscriptEpisodeDescriptor
    let cue: TranscriptCue
    let cueIndex: Int
    let source: TranscriptRecordSource
    let inputSource: DownloadSourceIdentity?
    var id: String { "\(source.rawValue)|\(episode.id.entityIdentifier)|\(cueIndex)" }
    var episodeID: TranscriptEpisodeID { episode.id }
    var publishedAt: Date? { episode.publishedAt }
    var seekPosition: TimeInterval? {
        guard cue.start.isFinite, cue.start >= 0,
              cue.duration.isFinite, cue.duration > 0,
              cue.end.isFinite, cue.end > cue.start else { return nil }
        return cue.start
    }
}
