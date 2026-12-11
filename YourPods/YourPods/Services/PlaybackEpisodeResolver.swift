import Foundation
import SwiftData
import os

struct PlaybackEpisodeIdentity: Hashable, Sendable {
    let feedURL: String
    let guid: String
    var entityIdentifier: String { "\(feedURL)|\(guid)" }
}

struct PlaybackEpisodeSnapshot: Sendable {
    let queueItem: QueueItem
}

/// Read-only value boundary consumed by explicit playback entry points.
protocol PlaybackEpisodeResolving: Sendable {
    func playbackSnapshot(for id: PlaybackEpisodeIdentity) async throws -> PlaybackEpisodeSnapshot?
    /// The episode's own web page (`Episode.link`), read off the main actor.
    func episodeLink(for id: PlaybackEpisodeIdentity) async throws -> String?
}

struct TranscriptDownloadContext: Equatable, Sendable {
    let episodeID: TranscriptEpisodeID
    let audioURL: String
    let privacyModeOverride: Bool?
}

/// Read-only library projection. Models never cross this actor's boundary.
actor PlaybackEpisodeResolver: PlaybackEpisodeResolving {
    private let container: ModelContainer
    private var readContext: ModelContext?
    private let logger = Logger(subsystem: "com.yourpods", category: "transcriptResolver")

    init(container: ModelContainer) { self.container = container }

    // Created on this actor's executor, even when the resolver was initialized on main.
    // Autosave is disabled: projection never changes persistent model state.
    private var context: ModelContext {
        if let readContext { return readContext }
        let context = ModelContext(container)
        context.autosaveEnabled = false
        readContext = context
        return context
    }

    /// Resolve transcript metadata using both feed URL and episode GUID.
    func descriptor(for id: TranscriptEpisodeID) async throws -> TranscriptEpisodeDescriptor? {
        try Task.checkCancellation()
        guard let episode = try episode(feedURL: id.feedURL, guid: id.guid) else { return nil }
        return projectDescriptor(episode)
    }

    /// Project episodes that match recorded original download sources.
    func descriptors(matching sources: [String: DownloadSourceIdentity]) async throws -> [TranscriptEpisodeDescriptor] {
        try Task.checkCancellation()
        guard !sources.isEmpty else { return [] }
        let guids = Array(sources.keys)
        let candidates = try context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { guids.contains($0.guid) }))
        var descriptors: [TranscriptEpisodeDescriptor] = []
        for episode in candidates {
            try Task.checkCancellation()
            guard let source = sources[episode.guid],
                  episode.podcast?.url == source.podcastURL,
                  episode.audioUrl == source.originalAudioURL,
                  let descriptor = projectDescriptor(episode) else { continue }
            descriptors.append(descriptor)
        }
        return descriptors
    }

    /// Project live playback fields without reading credentials or applying settings.
    func playbackSnapshot(for id: PlaybackEpisodeIdentity) async throws -> PlaybackEpisodeSnapshot? {
        try Task.checkCancellation()
        let guid = id.guid
        let candidates = try context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid }))
        var uniqueMatch: Episode?
        for candidate in candidates {
            try Task.checkCancellation()
            guard candidate.podcast?.url == id.feedURL else { continue }
            guard uniqueMatch == nil else {
                logger.warning("Declined ambiguous playback identity with duplicate feed and GUID")
                return nil
            }
            uniqueMatch = candidate
        }
        guard let episode = uniqueMatch,
              let descriptor = projectDescriptor(episode) else { return nil }
        var item = QueueItem(
            id: descriptor.id.guid,
            title: descriptor.episodeTitle,
            podcastTitle: descriptor.podcastTitle,
            audioUrl: descriptor.audioURL,
            artworkUrl: descriptor.artworkURL,
            durationSeconds: descriptor.durationSeconds,
            positionSeconds: episode.isPlayed ? 0 : episode.listenedSeconds,
            podcastUrl: descriptor.id.feedURL,
            pubDate: descriptor.publishedAt,
            podcastAuthor: episode.podcast?.author,
            chaptersUrl: episode.chaptersUrl,
            transcriptUrl: descriptor.transcriptURL,
            transcriptType: descriptor.transcriptType,
            episodeDescription: episode.episodeDescription,
            chaptersJSON: episode.chaptersJSON,
            fallbackArtworkUrl: episode.podcast?.logoUrl
        )
        item.isPlayed = episode.isPlayed
        if let podcast = episode.podcast, podcast.requiresAuth || podcast.feedUsername != nil {
            item.isPrivateFeed = true
        }
        return PlaybackEpisodeSnapshot(queueItem: item)
    }

    /// The episode's own web page, for a share that has no rich link. One GUID fetch on this actor's context.
    func episodeLink(for id: PlaybackEpisodeIdentity) async throws -> String? {
        try Task.checkCancellation()
        return try episode(feedURL: id.feedURL, guid: id.guid)?.link
    }

    /// Project exact download fields without returning shared SwiftData models.
    func transcriptDownloadContext(for id: PlaybackEpisodeIdentity) async throws -> TranscriptDownloadContext? {
        try Task.checkCancellation()
        guard let episode = try episode(feedURL: id.feedURL, guid: id.guid),
              let podcast = episode.podcast,
              let audioURL = episode.audioUrl, !audioURL.isEmpty else { return nil }
        return TranscriptDownloadContext(
            episodeID: TranscriptEpisodeID(feedURL: podcast.url, guid: episode.guid),
            audioURL: audioURL,
            privacyModeOverride: podcast.effectiveSettings.privacyMode
        )
    }

    private func episode(feedURL: String, guid: String) throws -> Episode? {
        let candidates = try context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid }))
        try Task.checkCancellation()
        return candidates.first { $0.podcast?.url == feedURL }
    }

    private func projectDescriptor(_ episode: Episode) -> TranscriptEpisodeDescriptor? {
        guard let podcast = episode.podcast, !podcast.url.isEmpty, !episode.guid.isEmpty,
              let audioURL = episode.audioUrl, !audioURL.isEmpty else {
            logger.debug("Skipped transcript projection without required feed, GUID, or audio metadata")
            return nil
        }
        return TranscriptEpisodeDescriptor(
            id: TranscriptEpisodeID(feedURL: podcast.url, guid: episode.guid),
            episodeTitle: episode.title,
            podcastTitle: podcast.title,
            feedLanguage: podcast.language,
            audioURL: audioURL,
            transcriptURL: episode.transcriptUrl,
            transcriptType: episode.transcriptType,
            durationSeconds: episode.durationSeconds,
            publishedAt: episode.pubDate,
            artworkURL: episode.imageUrl ?? podcast.logoUrl
        )
    }
}
