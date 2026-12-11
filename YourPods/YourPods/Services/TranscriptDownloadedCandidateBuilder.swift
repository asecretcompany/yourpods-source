import Foundation

enum TranscriptDownloadedCandidateBuilder {
    /// Validate only the supplied completion candidates, never discover historical downloads.
    static func match(identities: [String: DownloadSourceIdentity], episodes: [TranscriptEpisodeDescriptor]) -> [TranscriptEpisodeDescriptor] {
        episodes.filter { episode in
            guard let identity = identities[episode.id.guid] else { return false }
            return episode.id.feedURL == identity.podcastURL && episode.audioURL == identity.originalAudioURL
        }
    }
}
