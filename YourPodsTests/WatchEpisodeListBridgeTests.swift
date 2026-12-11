// YourPodsTests/WatchEpisodeListBridgeTests.swift
import XCTest
import SwiftData
@testable import YourPods

/// Locks the request_episodes payload to the shared wire format.
/// Regression: iOS sent "id"/"artUri" while the watch parsed "guid"/"imageUrl",
/// so watch library browsing silently returned zero episodes.
@MainActor
final class WatchEpisodeListBridgeTests: XCTestCase {

    func test_requestEpisodesPayload_decodesWithSharedParser() {
        let payload = WatchWireFormat.encodeEpisodeListItem(.init(
            guid: "g-1", title: "Ep", duration: 120,
            audioUrl: "https://example.com/e.mp3", imageUrl: "https://example.com/e.jpg"))
        let decoded = WatchWireFormat.decodeEpisodeListItem(payload)
        XCTAssertEqual(decoded?.guid, "g-1")
        XCTAssertEqual(decoded?.imageUrl, "https://example.com/e.jpg")
    }

    // MARK: - Artwork fallback

    /// Most feeds carry no per-episode `<itunes:image>`, so the episode row's
    /// `imageUrl` is nil and the podcast logo is the artwork everywhere else in
    /// the app. The watch's library episode list sent the bare `imageUrl`, so
    /// those episodes opened on the watch with the placeholder note.
    func test_episodeListItem_resolvesArtwork_episodeImageThenPodcastLogo() throws {
        let container = try ModelContainer(
            for: Podcast.self, Episode.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let podcast = Podcast(url: "https://example.com/feed", title: "Show",
                              logoUrl: "https://example.com/logo.jpg")
        context.insert(podcast)

        let cases: [(episodeImage: String?, expected: String?)] = [
            ("https://example.com/ep.jpg", "https://example.com/ep.jpg"),
            (nil, "https://example.com/logo.jpg"),
        ]
        for (i, c) in cases.enumerated() {
            let episode = Episode(guid: "g-\(i)", title: "Ep \(i)",
                                  audioUrl: "https://example.com/\(i).mp3",
                                  imageUrl: c.episodeImage, podcast: podcast)
            context.insert(episode)

            let item = WatchService.episodeListItem(for: episode)
            XCTAssertEqual(item.imageUrl, c.expected, "episode image \(c.episodeImage ?? "nil")")
            XCTAssertEqual(item.podcastImageUrl, "https://example.com/logo.jpg",
                           "the watch needs the logo to fall back to if the episode image won't load")

            // `episodes_for_feed` sends a whole feed in one uncapped `sendMessage`
            // — some feeds run to 1,000+ episodes — and the watch already holds
            // this podcast's logo from its library entry, so the row carries
            // NEITHER the logo fallback nor `podcastArtUri`: a ~100-byte URL on
            // every row of a big feed is what pushes the message over
            // WatchConnectivity's size limit, and an oversized message is not
            // delivered at all.
            let feedRow = WatchService.episodeListItem(for: episode, includingPodcastArt: false)
            XCTAssertEqual(feedRow.imageUrl, c.episodeImage,
                           "feed rows send only the episode's own image — the watch supplies the logo")
            XCTAssertNil(WatchWireFormat.encodeEpisodeListItem(feedRow)["podcastArtUri"])
        }
    }

    /// Both producers already hold the `Podcast` every row belongs to
    /// (`podcast.subscriptions.first(where:)` / `episode.podcast` bound once
    /// per row for the title), so the logo must come from the caller's object,
    /// not from a fresh `episode.podcast` inverse-relationship fault per row on
    /// the main actor. An episode with NO relationship set proves the argument
    /// is what's read.
    func test_episodeListItem_readsTheLogoFromTheCallersPodcast_notTheRelationship() throws {
        let container = try ModelContainer(
            for: Podcast.self, Episode.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcast = Podcast(url: "https://example.com/feed", title: "Show",
                              logoUrl: "https://example.com/logo.jpg")
        container.mainContext.insert(podcast)
        let orphan = Episode(guid: "g-orphan", title: "Ep",
                             audioUrl: "https://example.com/o.mp3", imageUrl: nil, podcast: nil)
        container.mainContext.insert(orphan)

        let item = WatchService.episodeListItem(for: orphan, podcast: podcast)

        XCTAssertEqual(item.imageUrl, "https://example.com/logo.jpg")
        XCTAssertEqual(item.podcastImageUrl, "https://example.com/logo.jpg")
    }

    /// Queue rows rebuilt from the server (Pro sync, web-added episodes) often
    /// arrive with a nil `artworkUrl` and only the merged-in podcast logo in
    /// `fallbackArtworkUrl`. The watch queue payload sent `artworkUrl` alone.
    func test_queueItemPayload_fallsBackToPodcastLogo_whenEpisodeArtworkIsNil() {
        // The podcast logo rides along only when it adds a second choice: the
        // queue context carries up to 50 rows, and an oversized context fails
        // to deliver at all — the watch's whole queue stops updating.
        let cases: [(artwork: String?, fallback: String?, expected: String, podcastArt: String?)] = [
            ("https://example.com/ep.jpg", "https://example.com/logo.jpg", "https://example.com/ep.jpg",
             "https://example.com/logo.jpg"),
            (nil, "https://example.com/logo.jpg", "https://example.com/logo.jpg", nil),
            ("https://example.com/logo.jpg", "https://example.com/logo.jpg", "https://example.com/logo.jpg", nil),
            // EDGE: the server can hand a row `artUrl: ""`; `""` is not artwork
            // and must not beat the logo (an old watch shows `""` as blank).
            ("", "https://example.com/logo.jpg", "https://example.com/logo.jpg", nil),
            (nil, nil, "", nil),
        ]
        for c in cases {
            let item = QueueItem(
                id: "g-1", title: "Ep", podcastTitle: "Show",
                audioUrl: "https://example.com/e.mp3", artworkUrl: c.artwork,
                durationSeconds: 60, podcastUrl: "https://example.com/feed", pubDate: nil,
                fallbackArtworkUrl: c.fallback)

            let payload = WatchService.queueItemPayload(item, autoDownload: false)
            XCTAssertEqual(payload["artUri"] as? String, c.expected,
                           "artwork \(c.artwork ?? "nil"), fallback \(c.fallback ?? "nil")")
            XCTAssertEqual(WatchWireFormat.decodeQueueItem(payload)?.podcastArtUri, c.podcastArt,
                           "artwork \(c.artwork ?? "nil"), fallback \(c.fallback ?? "nil")")
            if c.podcastArt == nil {
                XCTAssertNil(payload["podcastArtUri"], "no key at all when it would repeat artUri or be empty")
            }
        }
    }
}
