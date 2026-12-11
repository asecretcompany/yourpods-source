import XCTest
import SwiftData
@testable import YourPods

/// The download record and its conversions.
final class DownloadRecordTests: XCTestCase {

    // MARK: - Conversions

    func test_queueItemRoundTrip_keepsTheFieldsARowAndPlaybackNeed() {
        let pub = Date(timeIntervalSince1970: 1_700_000_000)
        let item = QueueItem(id: "g1", title: "Ep", podcastTitle: "Show", audioUrl: "https://a.example/1.mp3",
                             artworkUrl: "https://a.example/art.jpg", durationSeconds: 1800,
                             podcastUrl: "https://a.example/feed", pubDate: pub,
                             episodeDescription: "About it", privacyMode: true)
        let record = DownloadRecord(queueItem: item, createdAt: pub)

        XCTAssertEqual(record.guid, "g1")
        XCTAssertEqual(record.title, "Ep")
        XCTAssertEqual(record.podcastTitle, "Show")
        XCTAssertEqual(record.podcastUrl, "https://a.example/feed")
        XCTAssertEqual(record.audioUrl, "https://a.example/1.mp3")
        XCTAssertEqual(record.artworkUrl, "https://a.example/art.jpg")
        XCTAssertEqual(record.durationSeconds, 1800)
        XCTAssertEqual(record.pubDate, pub)
        XCTAssertEqual(record.episodeDescription, "About it")
        XCTAssertTrue(record.privacyMode)
        XCTAssertTrue(record.cellularAllowed)
        XCTAssertNil(record.capturedCleanupPolicy)
        XCTAssertNil(record.failure)
        XCTAssertFalse(record.isPaused)

        let back = record.queueItem()
        XCTAssertEqual(back.id, "g1")
        XCTAssertEqual(back.title, "Ep")
        XCTAssertEqual(back.podcastTitle, "Show")
        XCTAssertEqual(back.audioUrl, "https://a.example/1.mp3")
        XCTAssertEqual(back.podcastUrl, "https://a.example/feed")
        XCTAssertEqual(back.durationSeconds, 1800)
        XCTAssertEqual(back.privacyMode, true)
    }

    func test_queueItemConversion_fallsBackToTheShowArtwork() {
        var item = DownloadRecordFixtures.queueItem("g1")
        item.fallbackArtworkUrl = "https://a.example/logo.jpg"

        XCTAssertEqual(DownloadRecord(queueItem: item).artworkUrl, "https://a.example/logo.jpg",
                       "a queue item with no artwork of its own keeps its show's logo, as Now Playing does")
    }

    @MainActor
    func test_episodeConversion_fallsBackToTheShowArtwork() throws {
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcast = Podcast(url: "https://b.example/feed", title: "B Show", logoUrl: "https://b.example/logo.jpg")
        container.mainContext.insert(podcast)
        let episode = Episode(guid: "g2", title: "B Ep", episodeDescription: nil, audioUrl: "https://b.example/2.mp3",
                              pubDate: nil, imageUrl: nil, durationSeconds: 60, podcast: podcast)
        container.mainContext.insert(episode)

        let record = DownloadRecord(episode: episode)

        XCTAssertEqual(record.podcastTitle, "B Show")
        XCTAssertEqual(record.podcastUrl, "https://b.example/feed")
        XCTAssertEqual(record.artworkUrl, "https://b.example/logo.jpg",
                       "an episode with no artwork of its own shows its show's logo, as EpisodeRow does")
        XCTAssertEqual(record.audioUrl, "https://b.example/2.mp3")
    }

    // MARK: - Decoding older and newer files

    func test_decode_missingLaterFields_usesDefaults() throws {
        let json = #"{"guid":"g3","title":"T","podcastTitle":"P","podcastUrl":"","audioUrl":"https://c.example/3.mp3","createdAt":"2026-10-06T10:00:00Z"}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let record = try XCTUnwrap(try? decoder.decode(DownloadRecord.self, from: Data(json.utf8)),
                                   "a record written before the later fields existed must still decode")

        XCTAssertEqual(record.guid, "g3")
        XCTAssertTrue(record.cellularAllowed)
        XCTAssertFalse(record.isPaused)
        XCTAssertFalse(record.privacyMode)
        XCTAssertNil(record.failure)
        XCTAssertNil(record.capturedCleanupPolicy)
        XCTAssertFalse(record.playedBeforeLanding, "a file written before the field existed says the episode was not played")
    }

    func test_decode_aFailureOrPolicyThisBuildDoesNotKnow_isDroppedNotFatal() throws {
        let json = #"{"guid":"g4","title":"T","podcastTitle":"P","podcastUrl":"","audioUrl":"https://c.example/4.mp3","createdAt":"2026-10-06T10:00:00Z","failure":{"someFutureCase":{}},"capturedCleanupPolicy":"afterTenYears"}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let record = try XCTUnwrap(try? decoder.decode(DownloadRecord.self, from: Data(json.utf8)),
                                   "a newer build's enum case must not cost the whole record")

        XCTAssertNil(record.failure)
        XCTAssertNil(record.capturedCleanupPolicy)
    }

    func test_codableRoundTrip_keepsEveryField() throws {
        var record = DownloadRecordFixtures.record("g5", title: "Full")
        record.artworkUrl = "https://c.example/5.jpg"
        record.durationSeconds = 321
        record.pubDate = DownloadRecordFixtures.created
        record.episodeDescription = "Notes"
        record.privacyMode = true
        record.cellularAllowed = false
        record.capturedCleanupPolicy = .afterOneWeek
        record.failure = .serverRefused(statusCode: 404)
        record.isPaused = true
        record.playedBeforeLanding = true
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let back = try decoder.decode(DownloadRecord.self, from: try encoder.encode(record))

        XCTAssertEqual(back, record)
    }
}
