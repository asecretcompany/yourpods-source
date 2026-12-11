import XCTest
import SwiftData
@testable import YourPods

@MainActor
final class PlaybackEpisodeResolverTests: XCTestCase {
    func test_descriptorAndPlaybackSnapshotResolveExactFeedAndGUID() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let first = insertEpisode(context: context, feed: "https://first.example/feed", title: "First", audio: "https://first.example/audio.mp3")
        let second = insertEpisode(context: context, feed: "https://second.example/feed", title: "Second", audio: "https://second.example/audio.mp3")
        second.podcast?.language = "nl"
        second.podcast?.logoUrl = "https://second.example/logo.png"
        second.podcast?.requiresAuth = true
        second.transcriptUrl = "https://second.example/transcript.vtt"
        second.transcriptType = "text/vtt"
        second.listenedSeconds = 37
        second.isPlayed = true
        first.listenedSeconds = 11
        XCTAssertTrue(context.safeSave())

        let resolver = PlaybackEpisodeResolver(container: container)
        let id = TranscriptEpisodeID(feedURL: "https://second.example/feed", guid: "shared")
        let descriptor = try await resolver.descriptor(for: id)
        XCTAssertEqual(descriptor?.id, id)
        XCTAssertEqual(descriptor?.episodeTitle, "Second")
        XCTAssertEqual(descriptor?.podcastTitle, "Second podcast")
        XCTAssertEqual(descriptor?.feedLanguage, "nl")
        XCTAssertEqual(descriptor?.audioURL, "https://second.example/audio.mp3")
        XCTAssertEqual(descriptor?.transcriptURL, "https://second.example/transcript.vtt")
        XCTAssertEqual(descriptor?.transcriptType, "text/vtt")
        XCTAssertEqual(descriptor?.artworkURL, "https://second.example/logo.png")
        let playbackID = PlaybackEpisodeIdentity(feedURL: id.feedURL, guid: id.guid)
        XCTAssertEqual(playbackID.entityIdentifier, id.entityIdentifier)
        let snapshot = try await resolver.playbackSnapshot(for: playbackID)
        XCTAssertEqual(snapshot?.queueItem.title, "Second")
        XCTAssertEqual(snapshot?.queueItem.podcastUrl, id.feedURL)
        XCTAssertEqual(snapshot?.queueItem.positionSeconds, 0, "A played episode starts from the beginning")
        XCTAssertEqual(snapshot?.queueItem.isPlayed, true)
        XCTAssertNil(snapshot?.queueItem.authHeaders, "Read-only projection must never resolve Keychain credentials")
        XCTAssertEqual(snapshot?.queueItem.isPrivateFeed, true)
        let firstSnapshot = try await resolver.playbackSnapshot(for: PlaybackEpisodeIdentity(feedURL: "https://first.example/feed", guid: "shared"))
        XCTAssertEqual(firstSnapshot?.queueItem.positionSeconds, 11)
        let absent = try await resolver.descriptor(for: TranscriptEpisodeID(feedURL: "https://missing.example/feed", guid: "shared"))
        XCTAssertNil(absent)
    }

    func test_downloadBatchRequiresExactOriginalFeedAndAudioSource() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        _ = insertEpisode(context: context, feed: "https://first.example/feed", title: "First", audio: "https://first.example/audio.mp3")
        _ = insertEpisode(context: context, feed: "https://second.example/feed", title: "Second", audio: "https://second.example/audio.mp3")
        XCTAssertTrue(context.safeSave())
        let resolver = PlaybackEpisodeResolver(container: container)
        let cases: [(String, String, String?)] = [
            ("https://second.example/feed", "https://second.example/audio.mp3", "Second"),
            ("https://second.example/feed", "https://second.example/old.mp3", nil),
            ("https://missing.example/feed", "https://second.example/audio.mp3", nil)
        ]
        for (feed, audio, title) in cases {
            let source = DownloadSourceIdentity(podcastURL: feed, originalAudioURL: audio, fileSizeBytes: 20,
                                                fileModificationTimeMilliseconds: 30)
            let descriptors = try await resolver.descriptors(matching: ["shared": source])
            XCTAssertEqual(descriptors.map(\.episodeTitle), title.map { [$0] } ?? [])
        }
        let empty = try await resolver.descriptors(matching: [:])
        XCTAssertTrue(empty.isEmpty)
    }

    func test_missingRequiredModelMetadataCannotProduceDescriptorOrPlaybackSnapshot() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let cases: [(String, String, String?)] = [("https://one.example/feed", "no-audio", nil),
                                                ("https://two.example/feed", "empty-audio", ""),
                                                ("", "no-feed", "https://one.example/audio.mp3"),
                                                ("https://three.example/feed", "", "https://one.example/audio.mp3")]
        for (feed, guid, audio) in cases {
            _ = insertEpisode(context: context, feed: feed, title: guid, audio: audio, guid: guid)
        }
        context.insert(Episode(guid: "orphan", title: "Orphan", audioUrl: "https://one.example/audio.mp3"))
        XCTAssertTrue(context.safeSave())
        let resolver = PlaybackEpisodeResolver(container: container)
        for (feed, guid, _) in cases + [("https://one.example/feed", "orphan", nil)] {
            let descriptor = try await resolver.descriptor(for: TranscriptEpisodeID(feedURL: feed, guid: guid))
            let snapshot = try await resolver.playbackSnapshot(for: PlaybackEpisodeIdentity(feedURL: feed, guid: guid))
            XCTAssertNil(descriptor)
            XCTAssertNil(snapshot)
        }
    }

    func test_repeatedResolutionReflectsCommittedChangesFromAnotherContext() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let feed = "https://one.example/feed"
        let oldAudio = "https://one.example/old.mp3"
        let newAudio = "https://one.example/new.mp3"
        let episode = insertEpisode(context: context, feed: feed, title: "Episode", audio: oldAudio)
        episode.podcast?.language = "en"
        episode.listenedSeconds = 17
        XCTAssertTrue(context.safeSave())

        let resolver = PlaybackEpisodeResolver(container: container)
        let id = TranscriptEpisodeID(feedURL: feed, guid: "shared")
        let playbackID = PlaybackEpisodeIdentity(feedURL: feed, guid: "shared")
        let initialDescriptor = try await resolver.descriptor(for: id)
        let initialSnapshot = try await resolver.playbackSnapshot(for: playbackID)
        XCTAssertEqual(initialDescriptor?.audioURL, oldAudio)
        XCTAssertEqual(initialDescriptor?.feedLanguage, "en")
        XCTAssertEqual(initialSnapshot?.queueItem.positionSeconds, 17)
        XCTAssertEqual(initialSnapshot?.queueItem.isPlayed, false)

        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        let guid = "shared"
        let updated = try XCTUnwrap(writer.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })).first)
        updated.audioUrl = newAudio
        updated.podcast?.language = "nl"
        updated.listenedSeconds = 59
        updated.isPlayed = true
        XCTAssertTrue(writer.safeSave())

        let currentDescriptor = try await resolver.descriptor(for: id)
        let currentSnapshot = try await resolver.playbackSnapshot(for: playbackID)
        XCTAssertEqual(currentDescriptor?.audioURL, newAudio)
        XCTAssertEqual(currentDescriptor?.feedLanguage, "nl")
        XCTAssertEqual(currentSnapshot?.queueItem.audioUrl, newAudio)
        XCTAssertEqual(currentSnapshot?.queueItem.isPlayed, true)
        XCTAssertEqual(currentSnapshot?.queueItem.positionSeconds, 0)
        let currentSource = DownloadSourceIdentity(podcastURL: feed, originalAudioURL: newAudio,
                                                   fileSizeBytes: 20, fileModificationTimeMilliseconds: 30)
        let currentBatch = try await resolver.descriptors(matching: [guid: currentSource])
        XCTAssertEqual(currentBatch.map(\.audioURL), [newAudio])
        XCTAssertEqual(currentBatch.map(\.feedLanguage), ["nl"])
        let oldSource = DownloadSourceIdentity(podcastURL: feed, originalAudioURL: oldAudio,
                                               fileSizeBytes: 20, fileModificationTimeMilliseconds: 30)
        let staleBatch = try await resolver.descriptors(matching: [guid: oldSource])
        XCTAssertTrue(staleBatch.isEmpty)
    }

    func test_transcriptDownloadProjectionUsesExactFeedGUIDAudioAndP3Override() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let first = insertEpisode(context: context, feed: "https://first.example/feed", title: "First",
                                  audio: "https://first.example/first.mp3")
        let second = insertEpisode(context: context, feed: "https://second.example/feed", title: "Second",
                                   audio: "https://second.example/second.mp3")
        var settings = PodcastSettings()
        settings.privacyMode = true
        second.podcast?.settings = settings
        XCTAssertTrue(context.safeSave())

        let resolver = PlaybackEpisodeResolver(container: container)
        let projection = try await resolver.transcriptDownloadContext(
            for: PlaybackEpisodeIdentity(feedURL: "https://second.example/feed", guid: "shared"))

        XCTAssertEqual(projection?.episodeID,
                       TranscriptEpisodeID(feedURL: "https://second.example/feed", guid: "shared"))
        XCTAssertEqual(projection?.audioURL, "https://second.example/second.mp3")
        XCTAssertEqual(projection?.privacyModeOverride, true)
        XCTAssertNotEqual(projection?.audioURL, first.audioUrl,
                          "same GUID from another feed must never supply the download URL")
    }

    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(for: Podcast.self, Episode.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    @discardableResult
    private func insertEpisode(context: ModelContext, feed: String, title: String, audio: String?, guid: String = "shared") -> Episode {
        let podcast = Podcast(url: feed, title: "\(title) podcast")
        let episode = Episode(guid: guid, title: title, audioUrl: audio, durationSeconds: 60, podcast: podcast)
        context.insert(podcast)
        context.insert(episode)
        return episode
    }
}
