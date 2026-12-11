import Foundation

/// One completed, verified audio transaction; startup repair and deletion never create this event.
struct VerifiedDownloadCompletion: Sendable {
    let episodeID: TranscriptEpisodeID
    let inputSource: DownloadSourceIdentity
}
