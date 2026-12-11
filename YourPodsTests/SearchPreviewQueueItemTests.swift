import XCTest
@testable import YourPods

// MARK: - Episode identity for search-preview queue items

/// `QueueItem.id` is documented as "Episode GUID", and the whole app reads it that way:
/// downloaded-file lookup (`localFileResolver?(item)`), played state
/// (`isEpisodePlayed(guid: currentItem.id)`), queue de-duplication (`queue.removeAll { $0.id == item.id }`),
/// and the `episodeGuid` sent to Pro.
///
/// The search preview built it from `PreviewEpisode.id` instead — a `UUID()` minted fresh on
/// every feed parse. Every one of those lookups therefore missed, and the identity was not
/// even stable across two views of the same episode.
final class SearchPreviewQueueItemTests: XCTestCase {

    // MARK: - Fixtures

    private let feedUrl = "https://example.com/unsubscribed/feed.xml"
    private let audioUrl = "https://cdn.example.com/search-episode.mp3"

    private func podcast() -> PodcastSearchResult {
        PodcastSearchResult(
            title: "Unsubscribed Podcast",
            feedUrl: feedUrl,
            artworkUrl: "https://example.com/art.jpg",
            author: "An Author",
            genre: nil,
            description: nil,
            websiteUrl: nil
        )
    }

    private func previewEpisode(guid: String = "episode-guid-42") -> PreviewEpisode {
        PreviewEpisode(
            guid: guid,
            title: "Episode From Search",
            pubDate: Date(timeIntervalSince1970: 1_700_000_000),
            description: "A description",
            audioUrl: audioUrl,
            imageUrl: nil,
            durationSeconds: 1800,
            chaptersUrl: "https://example.com/chapters.json",
            transcriptUrl: "https://example.com/transcript.vtt"
        )
    }

    // MARK: - Identity

    func test_queueItemIdIsTheFeedGuid() {
        let item = previewEpisode().makeQueueItem(audioUrl: audioUrl, podcast: podcast())

        XCTAssertEqual(
            item.id,
            "episode-guid-42",
            "QueueItem.id is the episode GUID — a per-parse UUID makes every guid-keyed lookup (downloads, played state, queue dedupe, Pro's episodeGuid) miss"
        )
    }

    /// The same episode seen twice — reopening the sheet, a second search — must produce the
    /// same identity, or the queue can hold two copies of one episode and neither matches the
    /// downloaded file on disk.
    func test_sameEpisodeParsedTwiceKeepsOneIdentity() {
        let first = previewEpisode().makeQueueItem(audioUrl: audioUrl, podcast: podcast())
        let second = previewEpisode().makeQueueItem(audioUrl: audioUrl, podcast: podcast())

        XCTAssertEqual(first.id, second.id, "one episode produced two identities across parses")
    }

    /// EDGE: a feed with no `<guid>`. `RSSService` already substitutes the audio URL (and only
    /// then a UUID) before the episode reaches this mapping, so the substitute is what must
    /// come through — this pins that the mapping adds no fallback of its own on top.
    func test_EDGE_guidSubstitutedByTheFeedParserIsCarriedThrough() {
        let item = previewEpisode(guid: audioUrl).makeQueueItem(audioUrl: audioUrl, podcast: podcast())

        XCTAssertEqual(item.id, audioUrl)
    }

    // MARK: - The rest of the mapping

    /// Guards the fields the detail sheet and player read for an episode whose podcast is not
    /// in the library — there is no SwiftData row to fall back on, so anything dropped here is
    /// gone.
    func test_carriesPreviewMetadataThrough() {
        let episode = previewEpisode()
        let item = episode.makeQueueItem(audioUrl: audioUrl, podcast: podcast())

        XCTAssertEqual(item.title, episode.title)
        XCTAssertEqual(item.podcastTitle, "Unsubscribed Podcast")
        XCTAssertEqual(item.audioUrl, audioUrl)
        XCTAssertEqual(item.podcastUrl, feedUrl)
        XCTAssertEqual(item.durationSeconds, 1800)
        XCTAssertEqual(item.positionSeconds, 0)
        XCTAssertEqual(item.pubDate, episode.pubDate)
        XCTAssertEqual(item.podcastAuthor, "An Author")
        XCTAssertEqual(item.chaptersUrl, episode.chaptersUrl)
        XCTAssertEqual(item.transcriptUrl, episode.transcriptUrl)
        XCTAssertEqual(item.episodeDescription, episode.description)
    }

    /// Episode artwork wins over podcast artwork; podcast artwork fills in when the episode
    /// has none.
    func test_artworkFallsBackToThePodcastImage() {
        let withEpisodeArt = PreviewEpisode(
            guid: "g", title: "t", pubDate: nil, description: nil, audioUrl: audioUrl,
            imageUrl: "https://example.com/episode-art.jpg",
            durationSeconds: nil, chaptersUrl: nil, transcriptUrl: nil
        )

        XCTAssertEqual(
            withEpisodeArt.makeQueueItem(audioUrl: audioUrl, podcast: podcast()).artworkUrl,
            "https://example.com/episode-art.jpg"
        )
        XCTAssertEqual(
            previewEpisode().makeQueueItem(audioUrl: audioUrl, podcast: podcast()).artworkUrl,
            "https://example.com/art.jpg"
        )
    }

    // MARK: - P3 (audit 11.1)

    /// A file under YourPods/YourPods, read from disk.
    private func appSource(_ relative: String) throws -> String {
        try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/\(relative)"),
                   encoding: .utf8)
    }

    func test_previewSheets_prepareEveryItemTheyBuild() throws {
        for path in ["Views/PodcastSearchView.swift", "Views/SharedEpisodePreviewSheet.swift"] {
            for line in try appSource(path).components(separatedBy: "\n")
            where line.contains("makeQueueItem(") || line.contains("toQueueItem(") {
                // The factory declaration, and the drag source: acceptEpisodeDrop prepares a drop itself.
                if line.contains("func ") || line.contains(".preview(") { continue }
                XCTAssertTrue(line.contains("preparedExternalItem("), "\(path): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
    }
}
