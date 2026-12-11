import Foundation
import os
import SwiftData

/// What a note links back to: its episode's page, and the clip its transcript range plays there.
enum NoteEpisodeLink {

    /// The clip for a note's transcript range, or `nil` when it has no playable range.
    ///
    /// Widened to whole seconds, start down and end up, so the quoted words are never cut off.
    static func clip(transcriptStartSec: Double?, transcriptEndSec: Double?) -> PlaybackClipRange? {
        guard let start = transcriptStartSec, let end = transcriptEndSec,
              start.isFinite, end.isFinite else { return nil }
        let roundedStart = max(start.rounded(.down), 0)
        let roundedEnd = end.rounded(.up)
        guard let startSec = Int(exactly: roundedStart),
              let endSec = Int(exactly: roundedEnd),
              endSec > startSec, end > start else { return nil }
        return PlaybackClipRange(startSec: startSec, endSec: endSec)
    }

    /// The note's episode, or `nil` when it has no guid or the episode isn't in the library.
    static func episode(guid: String?, lookup: (String) -> Episode?) -> Episode? {
        guard let guid, !guid.isEmpty else { return nil }
        return lookup(guid)
    }
}

/// Values only: the store actor never hands its managed models to the editor.
struct NoteEpisodeSnapshot: Sendable {
    let episodeID: PersistentIdentifier
    let podcastID: PersistentIdentifier
    let guid: String
    let title: String
    let podcastTitle: String
    let podcastURL: String
    let podcastLogo: String?
    let podcastAuthor: String?
    let podcastWebsite: String?
    let settings: PodcastSettings
    let requiresAuth: Bool
    let feedUsername: String?
    let episodeDescription: String?
    let audioURL: String?
    let pubDate: Date?
    let imageURL: String?
    let durationSeconds: Int?
    let link: String?
    let chaptersURL: String?
    let chaptersJSON: String?
    let transcriptURL: String?
    let transcriptType: String?
    let personsJSON: String?
    let seasonNumber: Int?
    let seasonName: String?
    let episodeNumber: Double?
    let episodeDisplay: String?
    let episodeType: String?
    let explicit: Bool?
    let listenedSeconds: Int
    let isPlayed: Bool

    init(episode: Episode, podcast: Podcast) {
        episodeID = episode.persistentModelID
        podcastID = podcast.persistentModelID
        guid = episode.guid
        title = episode.title
        podcastTitle = podcast.title
        podcastURL = podcast.url
        podcastLogo = podcast.logoUrl
        podcastAuthor = podcast.author
        podcastWebsite = podcast.website
        settings = podcast.settings ?? PodcastSettings()
        requiresAuth = podcast.requiresAuth
        feedUsername = podcast.feedUsername
        episodeDescription = episode.episodeDescription
        audioURL = episode.audioUrl
        pubDate = episode.pubDate
        imageURL = episode.imageUrl
        durationSeconds = episode.durationSeconds
        link = episode.link
        chaptersURL = episode.chaptersUrl
        chaptersJSON = episode.chaptersJSON
        transcriptURL = episode.transcriptUrl
        transcriptType = episode.transcriptType
        personsJSON = episode.personsJSON
        seasonNumber = episode.seasonNumber
        seasonName = episode.seasonName
        episodeNumber = episode.episodeNumber
        episodeDisplay = episode.episodeDisplay
        episodeType = episode.episodeType
        explicit = episode.explicit
        listenedSeconds = episode.listenedSeconds
        isPlayed = episode.isPlayed
    }

    /// Transient display objects are created here, never transferred from the store actor.
    /// Settings travel separately because an unmanaged Podcast has no effectiveSettings.
    @MainActor func displayEpisode() -> Episode {
        let podcast = Podcast(url: podcastURL, title: podcastTitle, logoUrl: podcastLogo,
                              website: podcastWebsite, author: podcastAuthor, requiresAuth: requiresAuth)
        podcast.feedUsername = feedUsername
        let episode = Episode(guid: guid, title: title, episodeDescription: episodeDescription,
                              audioUrl: audioURL, pubDate: pubDate, imageUrl: imageURL,
                              durationSeconds: durationSeconds, link: link, chaptersUrl: chaptersURL,
                              transcriptUrl: transcriptURL, transcriptType: transcriptType, podcast: podcast)
        episode.chaptersJSON = chaptersJSON
        episode.personsJSON = personsJSON
        episode.seasonNumber = seasonNumber
        episode.seasonName = seasonName
        episode.episodeNumber = episodeNumber
        episode.episodeDisplay = episodeDisplay
        episode.episodeType = episodeType
        episode.explicit = explicit
        episode.listenedSeconds = listenedSeconds
        episode.isPlayed = isPlayed
        return episode
    }
}

/// What `NoteEpisodeLookup.newestEpisode` found: a plain value, so no model crosses actors.
enum NewestLibraryEpisode: Sendable, Equatable {
    /// The newest library episode of the podcast among the guids asked about.
    case episode(guid: String)
    /// None of those guids is one of the podcast's library episodes.
    case noneInLibrary
}

actor NoteEpisodeLookup {
    private let container: ModelContainer
    private let onFetch: @Sendable (Bool) -> Void
    private let beforeReturn: (@Sendable () async -> Void)?
    init(container: ModelContainer, onFetch: @escaping @Sendable (Bool) -> Void = { _ in },
         beforeReturn: (@Sendable () async -> Void)? = nil) {
        self.container = container
        self.onFetch = onFetch
        self.beforeReturn = beforeReturn
    }

    func resolve(guid: String?, subscriptionIDs: [PersistentIdentifier]) async throws -> NoteEpisodeSnapshot? {
        // Cancelling the caller does not remove a call already queued on this actor, so every superseded request
        // used to leave a full-table guid scan behind. Skip it for a caller that has been cancelled.
        try Task.checkCancellation()
        let snapshot = try readSnapshot(guid: guid, subscriptionIDs: subscriptionIDs)
        if let beforeReturn { await beforeReturn() }
        return snapshot
    }

    private func readSnapshot(guid: String?, subscriptionIDs: [PersistentIdentifier]) throws -> NoteEpisodeSnapshot? {
        guard let guid, !guid.isEmpty, !subscriptionIDs.isEmpty else { return nil }
        // Construct on this actor, never on the caller's main actor. A fresh read
        // context also avoids carrying deleted/stale rows between editor openings.
        let context = ModelContext(container)
        context.autosaveEnabled = false
        var descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })
        descriptor.fetchLimit = PodcastManager.guidLookupCandidateLimit
        onFetch(Thread.isMainThread)
        let candidates = try context.fetch(descriptor)
        var rank: [PersistentIdentifier: Int] = [:]
        for (position, id) in subscriptionIDs.enumerated() where rank[id] == nil { rank[id] = position }
        var best: (episode: Episode, podcast: Podcast, rank: Int)?
        for episode in candidates {
            guard episode.modelContext != nil, !episode.isDeleted,
                  let podcast = episode.podcast, !podcast.isDeleted,
                  let position = rank[podcast.persistentModelID] else { continue }
            if let best, position >= best.rank { continue }
            best = (episode, podcast, position)
        }
        return best.map { NoteEpisodeSnapshot(episode: $0.episode, podcast: $0.podcast) }
    }

    /// Guids per `IN` list, as `BadgeService` batches: one SQL `IN` list of thousands is fragile.
    static let guidBatchSize = 500
    private static let logger = Logger(subsystem: "com.yourpods", category: "getStarted")

    /// The newest episode of the podcast `podcastID` in the library whose guid is in `guids` (the Get started card's Ultra example:
    /// the newest ready episode of the showcase podcast). Newest by publish date, a missing date oldest, a tie to the smallest guid
    /// (`GetStartedExample.newestReadyGuid`). Guids the library lacks are ignored. A guid another podcast in the library also holds
    /// (a mirrored or premium copy of the feed) is not a candidate: the card opens the episode by guid, and the episode sheet
    /// resolves a guid to the earliest-ranked followed show holding it, which could be the other show. Reads off the main actor in
    /// its own context, `batchSize` guids per fetch, and nothing at all for an empty set.
    func newestEpisode(inPodcast podcastID: PersistentIdentifier, amongGuids guids: Set<String>,
                       batchSize: Int = NoteEpisodeLookup.guidBatchSize) async throws -> NewestLibraryEpisode {
        try Task.checkCancellation()
        guard !guids.isEmpty else { return .noneInLibrary }
        let answer = try readNewest(inPodcast: podcastID, amongGuids: guids, batchSize: batchSize)
        if let beforeReturn { await beforeReturn() }
        return answer
    }

    private func readNewest(inPodcast podcastID: PersistentIdentifier, amongGuids guids: Set<String>,
                            batchSize: Int) throws -> NewestLibraryEpisode {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let ordered = guids.sorted()
        var rows: [(guid: String, published: Date?)] = []
        var heldElsewhere: Set<String> = []
        for start in stride(from: 0, to: ordered.count, by: max(batchSize, 1)) {
            try Task.checkCancellation()
            let batch = Array(ordered[start..<min(start + max(batchSize, 1), ordered.count)])
            onFetch(Thread.isMainThread)
            for episode in try context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { batch.contains($0.guid) })) {
                guard episode.modelContext != nil, !episode.isDeleted,
                      let podcast = episode.podcast, !podcast.isDeleted else { continue }
                if podcast.persistentModelID == podcastID {
                    rows.append((episode.guid, episode.pubDate))
                } else {
                    heldElsewhere.insert(episode.guid)
                }
            }
        }
        let candidates = rows.filter { !heldElsewhere.contains($0.guid) }
        if candidates.count < rows.count {
            let skipped = rows.count - candidates.count
            Self.logger.notice(
                "⟦GETSTARTED⟧ example lookup skipped \(skipped, privacy: .public) ready episode(s) another podcast also holds")
        }
        return GetStartedExample.newestReadyGuid(candidates, ready: guids).map { NewestLibraryEpisode.episode(guid: $0) }
            ?? .noneInLibrary
    }
}

extension NoteEpisodeLink {
    /// Revalidate the value after suspension against main-actor subscription and
    /// pending-deletion bookkeeping. Neither list requires a store fetch/fault.
    static func isCurrent(_ value: NoteEpisodeSnapshot, expected: [PersistentIdentifier],
                          current: [PersistentIdentifier], deleted: Set<PersistentIdentifier>) -> Bool {
        expected == current && current.contains(value.podcastID)
            && !deleted.contains(value.episodeID) && !deleted.contains(value.podcastID)
    }
}

struct NoteEpisodeLookupRequest: Hashable {
    let guid: String?
    let subscriptions: [PersistentIdentifier]
    let revision: Int
}

@MainActor
struct NoteEpisodeDisplay: Identifiable {
    let id = UUID()
    let episode: Episode
    let settings: PodcastSettings
    init(_ snapshot: NoteEpisodeSnapshot) {
        episode = snapshot.displayEpisode()
        settings = snapshot.settings
    }
}

extension NoteEpisodeLink {
    /// Runs `lookup` until it answers, up to `attempts` times.
    ///
    /// `PodcastManager.noteEpisodeSnapshot` gives up (nil) whenever ANY save lands while it is suspended, even an
    /// unrelated one, and a feed refresh or sync saves every few hundred milliseconds. A lookup someone is waiting
    /// on (opening the episode from a note, a Play or Queue tap) tries again instead of failing silently.
    /// A cancelled request stops at once.
    @MainActor
    static func resolving(attempts: Int = 3, _ lookup: () async -> NoteEpisodeSnapshot?) async -> NoteEpisodeSnapshot? {
        await resolving(attempts: attempts, reducing: lookup)
    }

    /// The same retry for a caller that reduces each snapshot to a value of its own (the Get started card's example).
    @MainActor
    static func resolving<Value>(attempts: Int = 3, reducing lookup: () async -> Value?) async -> Value? {
        for _ in 0..<max(attempts, 1) {
            if Task.isCancelled { return nil }
            if let value = await lookup() { return value }
            await Task.yield()
        }
        return nil
    }

    /// What a `ModelContext.didSave` carried, reduced to values that can cross threads: the notification is
    /// delivered on whichever thread saved.
    struct SaveSummary: Sendable {
        /// `false` when the notification carried none of the identifier lists, so nothing can be ruled out.
        let isReadable: Bool
        let invalidatedAll: Bool
        let inserted: [PersistentIdentifier]
        let deleted: [PersistentIdentifier]

        init(userInfo: [AnyHashable: Any]?) {
            let keys: [ModelContext.NotificationKey] = [.insertedIdentifiers, .updatedIdentifiers, .deletedIdentifiers]
            guard let userInfo, keys.contains(where: { userInfo[$0.rawValue] != nil }) else {
                isReadable = false
                invalidatedAll = false
                inserted = []
                deleted = []
                return
            }
            isReadable = true
            invalidatedAll = userInfo[ModelContext.NotificationKey.invalidatedAllIdentifiers.rawValue] != nil
            inserted = userInfo[ModelContext.NotificationKey.insertedIdentifiers.rawValue] as? [PersistentIdentifier] ?? []
            deleted = userInfo[ModelContext.NotificationKey.deletedIdentifiers.rawValue] as? [PersistentIdentifier] ?? []
        }
    }

    /// Whether a save can change what a note's episode link shows.
    ///
    /// Every `didSave` in the process used to restart the lookup: progress ticks, downloads, sync batches. A link
    /// that resolved only goes stale when its episode or show is deleted (a subscription change is tracked
    /// separately); one that did not resolve may now, when episodes arrive. A save that cannot be read counts.
    static func saveAffects(linked: (episode: PersistentIdentifier, podcast: PersistentIdentifier)?,
                            summary: SaveSummary) -> Bool {
        guard summary.isReadable, !summary.invalidatedAll else { return true }
        guard let linked else { return summary.inserted.contains { $0.entityName == "Episode" } }
        return summary.deleted.contains(linked.episode) || summary.deleted.contains(linked.podcast)
    }
}
