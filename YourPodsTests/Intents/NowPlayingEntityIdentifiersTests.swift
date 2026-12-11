import AppIntents
import XCTest
@testable import YourPods

@MainActor
final class NowPlayingEntityIdentifiersTests: XCTestCase {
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
        let current = item()
        let episode = EpisodeEntity(snapshot: EpisodeSnapshot(item: current))
        let podcast = PodcastEntity(snapshot: PodcastSnapshot(
            feedUrl: current.podcastUrl, title: current.podcastTitle, author: nil, artworkUrl: nil))
        let expected = [
            EntityIdentifier(for: EpisodeEntity.self, identifier: "https://example.com/feed|episode-1"),
            EntityIdentifier(for: PodcastEntity.self, identifier: "https://example.com/feed"),
        ]
        XCTAssertEqual(expected, [EntityIdentifier(for: episode), EntityIdentifier(for: podcast)])
        XCTAssertEqual(NowPlayingEntityIdentifiers.entityIdentifiers(for: current), expected)
    }

    func test_sameGUIDInDifferentFeeds_remainsDistinct() throws {
        let first = try XCTUnwrap(NowPlayingEntityIdentifiers.entityIdentifiers(
            for: item(feed: "https://example.com/a")).first)
        let second = try XCTUnwrap(NowPlayingEntityIdentifiers.entityIdentifiers(
            for: item(feed: "https://example.com/b")).first)
        XCTAssertNotEqual(first, second)
    }

    func test_unrelatedMetadata_doesNotChangeIdentity() {
        let original = item()
        var changed = QueueItem(
            id: original.id, title: "Changed episode", podcastTitle: "Changed show",
            audioUrl: "https://other.example/audio.mp3", artworkUrl: "https://other.example/art.jpg",
            durationSeconds: 900, positionSeconds: 45, podcastUrl: original.podcastUrl,
            pubDate: Date(timeIntervalSince1970: 123), podcastAuthor: "Changed author",
            chaptersUrl: "https://other.example/chapters.json",
            transcriptUrl: "https://other.example/transcript.vtt", transcriptType: "text/vtt",
            episodeDescription: "Changed description", chaptersJSON: "[]",
            skipIntroSeconds: 10, skipOutroSeconds: 20, playbackSpeed: 1.5, privacyMode: true,
            fallbackArtworkUrl: "https://other.example/logo.jpg")
        changed.isPlayed = true
        changed.isPrivateFeed = false
        XCTAssertEqual(NowPlayingEntityIdentifiers.entityIdentifiers(for: changed),
                       NowPlayingEntityIdentifiers.entityIdentifiers(for: original))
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

    // MARK: - Feed URLs that are themselves credentials (gap7-1)

    /// Real public feed shapes that must stay publishable (a false "private" costs Siri reachability,
    /// a false "public" leaks a secret, so this table is the other half of the private one below).
    private static let publicFeeds = [
        "https://feeds.acast.com/public/shows/5e7b777ba085cbe7192b0607",
        "https://feeds.megaphone.fm/NPR4285932937",
        "https://feeds.simplecast.com/54nAGcIl",
        "https://rss.art19.com/the-daily",
        "https://feeds.npr.org/510289/podcast.xml",
        "https://anchor.fm/s/1234abcd/podcast/rss",
        "https://feeds.buzzsprout.com/12345.rss",
        "https://feeds.libsyn.com/123456/rss",
        "https://podcasts.files.bbci.co.uk/p02nq0gn.rss",
        "https://feeds.feedburner.com/TheDailyShow",
        "https://example.com/feed",
        "https://example.com",
        // Near misses for the joined-token rules: short digit runs and readable slugs stay public.
        "https://feeds.example.com/shows/my-show-1234567890123456/feed.xml",
        "https://feeds.example.com/the-daily-show/feed.xml",
        "https://feeds.example.com/rss/12345_abcdef",
    ]

    /// The accepted trade-off of the 20+ mixed-case-plus-digit rule: it counts `_` and `-` as part of the token, so a
    /// long readable slug that happens to mix cases and contain a digit reads as private. A false "private" only costs
    /// Siri reachability; a false "public" leaks a secret.
    private static let acceptedFalsePrivate = [
        "https://feeds.example.com/shows/The-Joe-Rogan-Experience-2020-Edition",
        "https://feeds.example.com/shows/My_Weekly_Show_Episodes_Feed_v2",
    ]

    /// Path-token shapes: the secret is a path segment, so nothing (userinfo, query, flag) marks them.
    private static let secretFeeds = [
        "https://host.example/private/abc123.rss",
        "https://host.example/PRIVATE/abc123.rss",
        "https://host.example/p%72ivate/abc123.rss",
        "https://host.example/premium/feed.xml",
        "https://host.example/member/abc",
        "https://host.example/members/abc",
        "https://host.example/subscriber/abc",
        "https://host.example/subscribers/abc",
        "https://host.example/patron/abc",
        "https://host.example/patrons/abc",
        "https://host.example/supporter/abc",
        "https://host.example/supporters/abc",
        "https://host.example/token/abc",
        "https://host.example/secret/abc",
        "https://host.example/feeds/members-only/rss",
        "https://host.example/rss/3f2504e0-4f89-11d3-9a0c-0305e82c3301",
        "https://host.example/rss/3F2504E0-4F89-11D3-9A0C-0305E82C3301.rss",
        "https://host.example/rss/9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08.rss",
        "https://host.example/rss/9f86d081884c7d659a2feaa0c55ad015",
        "https://host.example/rss/aB3dE5gH7jK9mN1pQ3sT5vW7yZ",
        "https://host.example/rss/aB3dE5gH7jK9mN1pQ3sT.xml",
        // rev-a1: the secret is joined to other characters, so the whole segment is not one alphanumeric run.
        "https://feeds.example.com/content/eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkpvaG4gRG9lIn0.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c.rss",
        "https://feeds.example.com/p/Xk3_9aQ-LmZ8vT2bWc7yRn4sDf6gHj1kPq0Zx9Yw8Vu.rss",
        "https://feeds.example.com/shows/my-show-9f86d081884c7d659a2feaa0c55ad015a3bf4f1b/feed.xml",
        "https://feeds.example.com/rss/12345_9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
        "https://feeds.example.com/t/aB3dE5gH7jK%2FmN1pQ3sT5vW7yZ",
        "https://user@host.example/feed",
        "https://user:pw@host.example/feed",
        "https://host.example/feed?token=abc",
        "https://host.example/feed?",
        "",
        "not a url",
    ]

    func test_feedURLPrivacy_publicShapesStayPublic_andPathTokensArePrivate() {
        for url in Self.publicFeeds {
            XCTAssertFalse(FeedURLPrivacy.carriesSecret(url), "public shape classified private: \(url)")
        }
        for url in Self.secretFeeds {
            XCTAssertTrue(FeedURLPrivacy.carriesSecret(url), "secret shape classified public: \(url)")
        }
        for url in Self.acceptedFalsePrivate {
            XCTAssertTrue(FeedURLPrivacy.carriesSecret(url), "accepted false-private slug read as public: \(url)")
        }
    }

    /// An earlier change split the ENCODED path so a token joined by `%2F` is judged whole; the UUID test still ran on
    /// the whole segment, so `show%2F<uuid>` (private before that change, when the decoded path split at the slash)
    /// read public. Everything that was private before the joined-token rules stays private.
    func test_shapesThatWerePrivateBeforeTheJoinedTokenRules_stillArePrivate() {
        let uuid = "3f2504e0-4f89-11d3-9a0c-0305e82c3301"
        let rows: [(String, String)] = [
            ("whole-segment 32+ hex", "https://host.example/rss/9f86d081884c7d659a2feaa0c55ad015"),
            ("whole-segment 20+ mixed-case alphanumeric", "https://host.example/rss/aB3dE5gH7jK9mN1pQ3sT5vW7yZ"),
            ("membership word", "https://host.example/members/abc"),
            ("membership word, encoded", "https://host.example/p%72emium/abc"),
            ("uuid, plain", "https://host.example/rss/\(uuid)"),
            ("uuid, with extension", "https://feeds.example.com/feeds/\(uuid).rss"),
            ("uuid in a middle segment", "https://feeds.example.com/d/playlist/\(uuid)/feed.rss"),
            ("uuid behind an encoded slash", "https://feeds.example.com/feeds/show%2F\(uuid).rss"),
            ("uppercase uuid behind an encoded slash", "https://feeds.example.com/feeds/show%2F\(uuid.uppercased())"),
            ("uuid behind a lowercase encoded slash", "https://feeds.example.com/feeds/show%2f\(uuid)"),
            // rev-a1c: the UUID rule must not depend on the delimiter a server might read differently from Foundation.
            ("uuid behind an encoded backslash", "https://feeds.example.com/feeds/show%5C\(uuid).rss"),
            ("uuid behind a raw backslash", "https://feeds.example.com/feeds/show\\\(uuid).rss"),
            ("uuid before a path parameter", "https://feeds.example.com/feeds/\(uuid);x.rss"),
            ("uuid after a path parameter", "https://feeds.example.com/;\(uuid)/feed.rss"),
            ("uuid behind an ideographic space", "https://feeds.example.com/feeds/%E3%80%80\(uuid).rss"),
        ]
        for (label, url) in rows {
            XCTAssertTrue(FeedURLPrivacy.carriesSecret(url), "\(label) classified public: \(url)")
        }
    }

    func test_publishability_followsTheSharedFeedURLVerdict() {
        for url in Self.publicFeeds {
            XCTAssertTrue(item(feed: url).canPublishSystemFeedIdentity, "public shape withheld: \(url)")
        }
        for url in Self.secretFeeds where !url.isEmpty {
            // Even with a resolved "public" verdict and no credential on the item, the URL is the credential.
            let value = item(feed: url)
            XCTAssertFalse(value.canPublishSystemFeedIdentity, "secret URL publishable: \(url)")
            XCTAssertEqual(NowPlayingEntityIdentifiers.entityIdentifiers(for: value), [], url)
            XCTAssertNil(NowPlayingRelevanceSnapshot(item: value), url)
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
    func test_localPrivacyMarkerAndHeadersNeverEnterWatchPayload() throws {
        var value = item()
        value.isPrivateFeed = true
        value.authHeaders = ["Authorization": "fixture-secret"]
        let privatePayload = WatchService.queueItemPayload(value, autoDownload: false)
        value.isPrivateFeed = false
        value.authHeaders = nil
        let publicPayload = WatchService.queueItemPayload(value, autoDownload: false)
        XCTAssertTrue(NSDictionary(dictionary: privatePayload).isEqual(to: publicPayload))
        XCTAssertEqual(Set(privatePayload.keys), ["id", "title", "album", "artist", "duration", "position", "url", "artUri", "autoDownload", "isAvailableOnPhone", "podcastUrl"])
        let data = try JSONSerialization.data(withJSONObject: privatePayload)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("fixture-secret"))
        XCTAssertNil(privatePayload["isPrivateFeed"])
    }

}
