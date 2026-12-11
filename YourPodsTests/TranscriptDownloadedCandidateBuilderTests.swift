import XCTest
@testable import YourPods

final class TranscriptDownloadedCandidateBuilderTests: XCTestCase {
    func test_matchRequiresExactKeyFeedAndOriginalAudio() {
        let source = DownloadSourceIdentity(podcastURL: "https://feed.example/rss", originalAudioURL: "https://audio.example/1.mp3", fileSizeBytes: 100, fileModificationTimeMilliseconds: 1)
        let cases: [(String, String, String, String, Int)] = [
            ("g", "g", source.podcastURL, source.originalAudioURL, 1),
            ("other", "g", source.podcastURL, source.originalAudioURL, 0),
            ("g", "other", source.podcastURL, source.originalAudioURL, 0),
            ("g", "g", "https://other.example/rss", source.originalAudioURL, 0),
            ("g", "g", source.podcastURL, "https://audio.example/new.mp3", 0)
        ]
        for (key, guid, feed, audio, expected) in cases {
            let episode = TranscriptEpisodeDescriptor(id: .init(feedURL: feed, guid: guid), episodeTitle: "Episode", podcastTitle: "Podcast", feedLanguage: nil, audioURL: audio, transcriptURL: nil, transcriptType: nil, durationSeconds: nil, publishedAt: nil, artworkURL: nil)
            let matches = TranscriptDownloadedCandidateBuilder.match(identities: [key: source], episodes: [episode])
            XCTAssertEqual(matches.count, expected, "\(key)/\(guid)/\(feed)/\(audio)")
            if expected == 1 { XCTAssertEqual(matches.first?.id, episode.id) }
        }
    }
}
