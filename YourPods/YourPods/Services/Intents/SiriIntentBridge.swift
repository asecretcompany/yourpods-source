import Foundation
import OSLog

// MARK: - Snapshots (Sendable value types — never live SwiftData models)

struct EpisodeSnapshot: Sendable, Equatable {
    let guid: String
    let podcastUrl: String
    let title: String
    let podcastTitle: String
    let audioUrl: String
    let artworkUrl: String?
    let durationSeconds: Int
    let positionSeconds: Int
    let isPlayed: Bool
    let pubDate: Date?
    /// True when the OS 27 schema queries must not return this episode: its feed is private (credentials, or a
    /// secret in the URL) or its privacy verdict is not resolved yet. Defaults to false for a snapshot built
    /// directly; `init(item:)`, the only producer of queue and current-episode snapshots, always sets it.
    var withholdFromSystem: Bool = false
    /// True for an Up Next clip row, whose `guid` is the clip's id and so names no episode. The Shortcuts episode
    /// pickers leave such a snapshot out.
    var isClipRow: Bool = false
}

extension EpisodeSnapshot {
    /// What Siri and Shortcuts call a queue row: an episode row keeps its title, a clip row says its kind first ("Topic: …" or
    /// "Moment: …"), as the Up Next pill does.
    private static func queueTitle(of item: QueueItem) -> String {
        guard let clip = item.queueClip else { return item.title }
        switch clip.kind {
        case .topic:
            return String(localized: "siri.queue.topicName",
                          defaultValue: "Topic: \(item.upNextTitle)",
                          comment: "The name Siri and Shortcuts give a topic row in the Up Next queue, for example when listing the queue. A topic is one subject an episode tells, in one to six stretches. Argument 1 is the topic's title, user content never translated.")
        case .moment:
            return String(localized: "siri.queue.momentName",
                          defaultValue: "Moment: \(item.upNextTitle)",
                          comment: "The name Siri and Shortcuts give a moment row in the Up Next queue, for example when listing the queue. A moment is one short highlight of an episode. Argument 1 is the moment's title, user content never translated.")
        }
    }

    init(item: QueueItem, livePositionSeconds: Int? = nil) {
        self.init(
            guid: item.id,
            podcastUrl: item.podcastUrl,
            title: Self.queueTitle(of: item),
            podcastTitle: item.podcastTitle,
            audioUrl: item.audioUrl,
            artworkUrl: item.artworkUrl,
            durationSeconds: item.durationSeconds ?? 0,
            positionSeconds: livePositionSeconds ?? item.positionSeconds,
            isPlayed: item.isPlayed,
            pubDate: item.pubDate,
            withholdFromSystem: !item.canPublishSystemFeedIdentity,
            isClipRow: item.isClipRow)
    }
}

struct PodcastSnapshot: Sendable, Equatable {
    let feedUrl: String
    let title: String
    let author: String?
    let artworkUrl: String?
    /// True when the OS 27 schema queries must not return this show: the library marks it credentialed or
    /// private. Independent of that, a feed URL that is itself a secret is withheld (`isPublishableToSystem`).
    var withholdFromSystem: Bool = false
}

// The OS 27 schema queries (`SchemaShowQuery`, `SchemaEpisodeQuery`) hand their results to Siri, so they answer to
// the same rule as Now Playing entity IDs, relevance and media-intent donations (`QueueItem
// .canPublishSystemFeedIdentity`): private feeds are withheld. The older Shortcuts pickers (`PodcastEntityQuery`,
// `EpisodeEntityQuery`) are deliberately not filtered; they only list what the user chooses from.
extension EpisodeSnapshot {
    var isPublishableToSystem: Bool { !withholdFromSystem && !FeedURLPrivacy.carriesSecret(podcastUrl) }
}
extension PodcastSnapshot {
    var isPublishableToSystem: Bool { !withholdFromSystem && !FeedURLPrivacy.carriesSecret(feedUrl) }
}

struct ListeningStatsSnapshot: Sendable, Equatable {
    let minutesToday: Int
    let minutesThisWeek: Int
    let episodesCompleted: Int
    let currentStreakDays: Int
}

// MARK: - Commands

enum SiriIntentCommand: Sendable, Equatable {
    // Playback
    case playQueue
    case pause
    case stop
    case skipForward
    case skipBackward
    case nextEpisode
    case restartEpisode
    case setSpeed(Float)
    case playPodcast(feedUrl: String)
    case playEpisode(feedUrl: String, guid: String)
    case nextChapter
    case previousChapter
    // Sleep timer
    case setSleepTimer(minutes: Int)
    case cancelSleepTimer
    case extendSleepTimer(minutes: Int)
    // Queue & library
    case checkForNewEpisodes
    case downloadQueue
    case downloadLatest(feedUrl: String)
    case markPlayedAndPlayNext
    case clearQueue
    // Getters
    case getCurrentEpisode
    case getQueue
    case getPodcasts
    case getListeningStats
    case getShareLink
    case whatsNext
    // Differentiators & open
    case bookmarkCurrentMoment(note: String?)
    case openPodcast(feedUrl: String)
    case openQueue
    case importPodcasts(links: [String])

    /// Case name WITHOUT associated values — safe for privacy-.public os_log
    /// markers. Associated values can carry user data (note text, feed URLs)
    /// and must never reach public log output.
    var caseName: String {
        String(describing: self).split(separator: "(").first.map(String.init) ?? String(describing: self)
    }
}

// MARK: - Outcomes

enum IntentOutcome: Sendable {
    case success(dialog: String)
    case failure(message: String)
    case episode(EpisodeSnapshot, dialog: String)
    case episodes([EpisodeSnapshot], dialog: String)
    case podcasts([PodcastSnapshot], dialog: String)
    case stats(ListeningStatsSnapshot, dialog: String)
    case url(URL, dialog: String)

    var spokenDialog: String {
        switch self {
        case .success(let d), .episode(_, let d), .episodes(_, let d),
             .podcasts(_, let d), .stats(_, let d), .url(_, let d):
            return d
        case .failure(let m):
            return m
        }
    }

    var isFailure: Bool {
        if case .failure = self { return true }
        return false
    }
}

// MARK: - Bridge
//
// Mirrors WidgetPlaybackBridge (YourPodsWidgets/WidgetPlaybackBridge.swift): a pure
// in-process singleton whose handler YourPodsApp installs at launch. The await is
// load-bearing — perform() must not return until the action completed, so a
// background-launched intent process establishes real state before returning.

/// Authorization for one explicit playback or queue command. Native follow-up work
/// does not inherit this value unless the original caller passes it.
nonisolated struct AgentCommandAuthorization: Sendable {
    private let check: @MainActor @Sendable () -> Bool
    private let validateEpisode: (@MainActor @Sendable (QueueItem) async -> Bool)?

    init(validateEpisode: (@MainActor @Sendable (QueueItem) async -> Bool)? = nil,
         _ check: @escaping @MainActor @Sendable () -> Bool) {
        self.check = check
        self.validateEpisode = validateEpisode
    }

    @MainActor var isCurrent: Bool { !Task.isCancelled && check() }

    @MainActor func permitsEpisode(_ item: QueueItem) async -> Bool {
        guard isCurrent else { return false }
        if let validateEpisode, !(await validateEpisode(item)) { return false }
        return isCurrent
    }
}

@MainActor
final class SiriIntentBridge {
    static let shared = SiriIntentBridge()
    private init() {}

    var handler: (@MainActor (SiriIntentCommand) async -> IntentOutcome)?
    var authorizedHandler: (@MainActor (SiriIntentCommand, AgentCommandAuthorization) async -> IntentOutcome)?

    func perform(_ command: SiriIntentCommand, authorization: AgentCommandAuthorization? = nil) async -> IntentOutcome {
        if let authorization {
            guard authorization.isCurrent, let authorizedHandler else {
                return .failure(message: "YourPods isn't ready yet. Try again in a moment.")
            }
            return await authorizedHandler(command, authorization)
        }
        guard let handler else {
            Logger(subsystem: "com.yourpods", category: "audio")
                .error("⟦siri-bridge⟧ no handler wired for \(command.caseName, privacy: .public)")
            return .failure(message: "YourPods isn't ready yet. Try again in a moment.")
        }
        return await handler(command)
    }
}
