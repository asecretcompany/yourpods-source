import AppIntents
import MediaPlayer
import XCTest
@testable import YourPods

@MainActor
final class NowPlayingEntityIdentifiersMacTests: XCTestCase {
    private func item(id: String = "episode-1", feed: String = "https://example.com/feed",
                      start: Int? = nil, end: Int? = nil) -> QueueItem {
        var value = QueueItem(id: id, title: "Episode", podcastTitle: "Show",
                  audioUrl: "https://example.com/audio.mp3", artworkUrl: nil,
                  durationSeconds: 600, podcastUrl: feed, pubDate: nil,
                  startSec: start, endSec: end)
        value.isPrivateFeed = false
        return value
    }

    func test_wholeEpisode_usesExistingTypedEntityIDs() {
        XCTAssertEqual(NowPlayingEntityIdentifiers.entityIdentifiers(for: item()), [
            EntityIdentifier(for: EpisodeEntity.self, identifier: "https://example.com/feed|episode-1"),
            EntityIdentifier(for: PodcastEntity.self, identifier: "https://example.com/feed"),
        ])
    }

    func test_privateOrUnresolvedFeeds_haveNoIdentifiers() {
        var unknown = item(); unknown.isPrivateFeed = nil
        var privateFeed = item(); privateFeed.isPrivateFeed = true
        var header = item(); header.authHeaders = ["Authorization": "fixture"]
        let rows: [(String, QueueItem)] = [
            ("userinfo", item(feed: "https://user@example.com/feed")),
            ("password", item(feed: "https://:password@example.com/feed")),
            ("query token", item(feed: "https://example.com/feed?token=fixture")),
            ("empty query", item(feed: "https://example.com/feed?")),
            ("path token", item(feed: "https://example.com/private/AbCdEf123.rss")),
            ("uuid path", item(feed: "https://example.com/rss/3f2504e0-4f89-11d3-9a0c-0305e82c3301")),
            ("unknown", unknown), ("private/auth required", privateFeed), ("header", header),
        ]
        for (label, value) in rows {
            XCTAssertEqual(NowPlayingEntityIdentifiers.entityIdentifiers(for: value), [], label)
        }
    }

    func test_localClassification_isBackwardCompatibleAndNonsecret() throws {
        var value = item(); value.isPrivateFeed = true
        value.authHeaders = ["Authorization": "fixture-secret"]
        let data = try JSONEncoder().encode(value)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["isPrivateFeed"] as? Bool, true)
        XCTAssertNil(json["authHeaders"])
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("fixture-secret"))
        XCTAssertEqual(try JSONDecoder().decode(QueueItem.self, from: data).isPrivateFeed, true)
        json.removeValue(forKey: "isPrivateFeed")
        let legacy = try JSONDecoder().decode(QueueItem.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(legacy.isPrivateFeed)
        XCTAssertTrue(NowPlayingEntityIdentifiers.entityIdentifiers(for: legacy).isEmpty)
    }

    func test_nonWholeOrMissingIdentity_hasNoIdentifiers() {
        let rows: [(String, QueueItem)] = [
            ("empty GUID", item(id: "")),
            ("empty feed", item(feed: "")),
            ("start only", item(start: 10)),
            ("end only", item(end: 20)),
            ("equal bounds", item(start: 10, end: 10)),
            ("reversed bounds", item(start: 20, end: 10)),
            ("valid segment", item(start: 10, end: 20)),
            ("reserved namespace without bounds", item(id: QueueItem.playlistSegmentIdPrefix + "1")),
        ]
        for (label, current) in rows {
            XCTAssertEqual(NowPlayingEntityIdentifiers.entityIdentifiers(for: current), [], label)
        }
    }

    func test_existingEntities_areRepresentableByMediaPlayer() throws {
        guard #available(macOS 27, *) else { throw XCTSkip("MediaPlayer entity bridge requires macOS 27") }
        let episode = EntityIdentifier(for: EpisodeEntity.self,
                                       identifier: "https://example.com/feed|episode-1")
        let podcast = EntityIdentifier(for: PodcastEntity.self, identifier: "https://example.com/feed")
        XCTAssertNotNil(MPAppEntityIdentifier(entityIdentifier: episode))
        XCTAssertNotNil(MPAppEntityIdentifier(entityIdentifier: podcast))
    }

    func test_mediaPlayerIdentifiers_preservesTypedOrder() throws {
        guard #available(macOS 27, *) else { throw XCTSkip("MediaPlayer entity bridge requires macOS 27") }
        let expectedEpisode = try XCTUnwrap(MPAppEntityIdentifier(entityIdentifier:
            EntityIdentifier(for: EpisodeEntity.self, identifier: "https://example.com/feed|episode-1")))
        let expectedPodcast = try XCTUnwrap(MPAppEntityIdentifier(entityIdentifier:
            EntityIdentifier(for: PodcastEntity.self, identifier: "https://example.com/feed")))
        let actual = NowPlayingEntityIdentifiers.mediaPlayerIdentifiers(for: item())
        XCTAssertEqual(actual.count, 2)
        guard actual.count == 2 else { return }
        XCTAssertTrue(actual[0].isEqual(expectedEpisode))
        XCTAssertTrue(actual[1].isEqual(expectedPodcast))
    }

    func test_conversionFailure_isAllOrNothing() throws {
        guard #available(macOS 27, *) else { throw XCTSkip("MediaPlayer entity bridge requires macOS 27") }
        let first = try XCTUnwrap(MPAppEntityIdentifier(entityIdentifier:
            EntityIdentifier(for: EpisodeEntity.self, identifier: "https://example.com/feed|episode-1")))
        var converted: [EntityIdentifier] = []
        let actual = NowPlayingEntityIdentifiers.mediaPlayerIdentifiers(for: item()) { identifier in
            converted.append(identifier)
            return converted.count == 1 ? first : nil
        }
        XCTAssertEqual(converted, [
            EntityIdentifier(for: EpisodeEntity.self, identifier: "https://example.com/feed|episode-1"),
            EntityIdentifier(for: PodcastEntity.self, identifier: "https://example.com/feed"),
        ])
        XCTAssertTrue(actual.isEmpty)
    }

    func test_suppressedItem_doesNotInvokeConverter() throws {
        guard #available(macOS 27, *) else { throw XCTSkip("MediaPlayer entity bridge requires macOS 27") }
        var calls = 0
        let actual = NowPlayingEntityIdentifiers.mediaPlayerIdentifiers(for: item(start: 10)) { _ in
            calls += 1
            return nil
        }
        XCTAssertTrue(actual.isEmpty)
        XCTAssertEqual(calls, 0)
    }
}
