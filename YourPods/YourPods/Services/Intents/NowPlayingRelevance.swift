import Foundation
import AppIntents
import os

/// The complete, deliberately small payload allowed into AudioContext.nowPlaying.
/// Construct it only from the current, public, whole QueueItem.
struct NowPlayingRelevanceSnapshot: Equatable, Sendable {
    let feedURL: String
    let guid: String
    let episodeID: String
    let episodeTitle: String
    let showTitle: String
    let releaseDate: Date?
    let durationSeconds: Int?

    init?(item: QueueItem) {
        guard item.canPublishSystemFeedIdentity else { return nil }
        feedURL = item.podcastUrl
        guid = item.id
        episodeID = "\(item.podcastUrl)|\(item.id)"
        episodeTitle = item.title
        showTitle = item.podcastTitle
        releaseDate = item.pubDate
        durationSeconds = item.durationSeconds.flatMap { $0 > 0 ? $0 : nil }
    }
}

protocol NowPlayingRelevanceSink: Sendable {
    func update(_ snapshot: NowPlayingRelevanceSnapshot) async throws
    func clear() async throws
}

/// Owns one serialized relevance channel. A synchronous selection change invalidates
/// the old item before any asynchronous system call can finish.
@MainActor
final class NowPlayingRelevanceLifecycle {
    private let relevanceSink: any NowPlayingRelevanceSink
    private let logger = Logger(subsystem: "com.yourpods", category: "NowPlayingRelevance")
    private(set) var selected: NowPlayingRelevanceSnapshot?
    private var revision: UInt64 = 0
    private var processedRevision: UInt64 = 0
    private var worker: Task<Void, Never>?

    init(sink: any NowPlayingRelevanceSink) {
        self.relevanceSink = sink
    }

    func setCurrent(_ item: QueueItem?) {
        let next = item.flatMap(NowPlayingRelevanceSnapshot.init(item:))
        guard next != selected || revision == 0 else { return }
        selected = next
        revision &+= 1
        schedule()
    }

    func clear() {
        // A profile clear must issue a system clear even if this instance has not
        // selected an episode: another process lifetime may have left relevance.
        selected = nil
        revision &+= 1
        schedule()
    }

    private func schedule() {
        guard worker == nil else { return }
        worker = Task { [weak self] in
            guard let self else { return }
            await self.drain()
        }
    }

    private func drain() async {
        defer { worker = nil }
        while processedRevision != revision {
            let targetRevision = revision
            do {
                // One worker owns every system call. An older update already in
                // flight finishes before this clear, never after it.
                try await relevanceSink.clear()
                if targetRevision == revision, let selected {
                    try await relevanceSink.update(selected)
                }
                processedRevision = targetRevision
            } catch {
                // Fail closed: after a failed clear, do not publish another item.
                // A newer selection still needs its own clear. Retry only when
                // the revision changed, so a persistent system error cannot spin.
                logger.error("Now Playing relevance operation failed")
                if targetRevision != revision { continue }
                return
            }
        }
    }
}

/// The OS 27 App Intents relevance API is separate from MediaPlayer metadata.
@available(iOS 27, macOS 27, *)
struct SystemNowPlayingRelevanceSink: NowPlayingRelevanceSink {
    func update(_ snapshot: NowPlayingRelevanceSnapshot) async throws {
        let show = SchemaShow(snapshot: PodcastSnapshot(
            feedUrl: snapshot.feedURL, title: snapshot.showTitle,
            author: nil, artworkUrl: nil))
        let episode = SchemaEpisode(snapshot: EpisodeSnapshot(
            guid: snapshot.guid, podcastUrl: snapshot.feedURL,
            title: snapshot.episodeTitle, podcastTitle: snapshot.showTitle,
            audioUrl: "", artworkUrl: nil,
            durationSeconds: snapshot.durationSeconds ?? 0,
            positionSeconds: 0, isPlayed: false,
            pubDate: snapshot.releaseDate), show: show)
        let entities: [any AppEntity] = [episode, show]
        try await RelevantEntities.shared.updateEntities(entities, for: .audio(.nowPlaying))
    }

    func clear() async throws {
        try await RelevantEntities.shared.removeAllEntities(for: .audio(.nowPlaying))
    }
}
