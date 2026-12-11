import Foundation
import OSLog
import SwiftData

enum TimestampFormatter {
    /// 2537 → "42:17"; 3725 → "1:02:05".
    static func mmss(_ seconds: Int) -> String {
        DurationFormatting.timestamp(TimeInterval(seconds))
    }
}

/// The Siri handler's reads of the library, each one bounded query instead of a walk of
/// `Podcast.episodes`. An intent can be launched in the background to run these on the main actor,
/// and faulting a to-many relationship for every feed there is the crash class behind the 0x8BADF00D
/// scene-create kills (`MainActorLibraryTraversalGuardTests`).
enum SiriLibraryReads {
    private static let log = Logger(subsystem: "com.yourpods", category: "audio")

    /// How many episode rows the store holds: one COUNT, nothing materialized. Taken before and after
    /// a refresh, the difference is how many it found. (The refresh only inserts into the active
    /// profile's feeds, and marks vanished episodes stale rather than deleting them, so the difference
    /// is the new-episode count unless a subscription is removed mid-refresh.)
    @MainActor static func episodeCount(in context: ModelContext) -> Int {
        do {
            return try context.fetchCount(FetchDescriptor<Episode>())
        } catch {
            log.error("⟦siri-handler⟧ episode count failed: \(error.localizedDescription, privacy: .public)")
            return 0
        }
    }

    /// The newest episode of `podcast` that has audio, an undated one counting as the oldest: a single
    /// query sorted and limited by the store, instead of loading every episode of the feed to take a max.
    @MainActor static func latestPlayableEpisode(of podcast: Podcast) -> Episode? {
        guard let context = podcast.modelContext else { return nil }
        let feedUrl = podcast.url
        var descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.audioUrl != nil && $0.podcast?.url == feedUrl },
            sortBy: [SortDescriptor(\.pubDate, order: .reverse)])
        descriptor.fetchLimit = 1
        do {
            return try context.fetch(descriptor).first
        } catch {
            log.error("⟦siri-handler⟧ latest-episode lookup failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}

/// App-side executor for SiriIntentCommand. Installed on SiriIntentBridge by
/// YourPodsApp at launch. Holds weak manager references (the managers are
/// environment-injected @State instances owned by YourPodsApp, same lifetime
/// as the app — weak avoids retain cycles without practical nil risk).
@MainActor
final class SiriIntentHandler {
    private weak var audio: AudioManager?
    private weak var player: PlayerManager?
    private weak var settings: SettingsManager?
    private weak var sleepTimer: SleepTimerManager?
    private weak var podcastManager: PodcastManager?
    private weak var downloadManager: DownloadManager?
    private weak var navigationState: NavigationState?
    private weak var chapterCoordinator: ChapterCoordinator?
    private weak var importer: PodcastImporter?
    private let playbackResolver: (any PlaybackEpisodeResolving)?
    private let shareLinkBuilder: ShareLinkBuilder
    private var episodeRequestGeneration: UInt64 = 0

    private let log = Logger(subsystem: "com.yourpods", category: "audio")

    init(audio: AudioManager?, player: PlayerManager?, settings: SettingsManager?,
         sleepTimer: SleepTimerManager?, podcastManager: PodcastManager?,
         downloadManager: DownloadManager?, navigationState: NavigationState?,
         chapterCoordinator: ChapterCoordinator?, playbackResolver: (any PlaybackEpisodeResolving)? = nil,
         importer: PodcastImporter? = nil, shareLinkBuilder: ShareLinkBuilder = .shared) {
        self.audio = audio
        self.player = player
        self.settings = settings
        self.sleepTimer = sleepTimer
        self.podcastManager = podcastManager
        self.downloadManager = downloadManager
        self.navigationState = navigationState
        self.chapterCoordinator = chapterCoordinator
        self.playbackResolver = playbackResolver
        self.importer = importer
        self.shareLinkBuilder = shareLinkBuilder
    }

    private static let notReady =
        String(localized: "siri.error.notReady",
               defaultValue: "YourPods isn't ready yet. Try again in a moment.",
               comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when any Siri request arrives before the app's playback managers exist. No arguments.")
    private static let nothingPlaying =
        String(localized: "siri.error.nothingPlaying",
               defaultValue: "Nothing is playing right now.",
               comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks Siri to act on the current episode (pause, skip, restart, jump chapter, bookmark, share, 'what's playing') and nothing is playing. No arguments.")
    /// Said when a share of the current episode is refused: a private or paid feed with no public web page to share
    /// instead.
    static let privateFeedNotShared =
        String(localized: "siri.share.privateFeed",
               defaultValue: "YourPods doesn't share private or paid feeds.",
               comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks Siri to share the current episode and it comes from a private or paid feed (one that needs a password or a personal address, or comes with a paid membership) that has no public web page to share instead, so nothing is shared. Keep YourPods untranslated. No arguments.")
    private static let episodeUnavailable =
        String(localized: "siri.audioSchema.episodeUnavailable",
               defaultValue: "That episode isn't available to play.",
               comment: "Spoken by Siri when an OS 27 audio request cannot resolve its exact episode or cannot safely start it. No arguments.")

    func handle(_ command: SiriIntentCommand, authorization: AgentCommandAuthorization? = nil) async -> IntentOutcome {
        log.info("⟦siri-handler⟧ \(command.caseName, privacy: .public)")
        guard authorization?.isCurrent != false else {
            return failure(Self.notReady, logAs: "command authorization changed", command: command)
        }
        switch command {
        case .playQueue, .pause, .stop, .nextEpisode, .restartEpisode,
             .playPodcast, .playEpisode, .markPlayedAndPlayNext, .clearQueue:
            episodeRequestGeneration &+= 1
        default: break
        }
        guard let audio, let player, let settings, let sleepTimer else {
            return failure(Self.notReady, logAs: "managers deallocated", command: command, unexpected: true)
        }

        let request = episodeRequestGeneration
        // Transport cancellation and independent settings/library operations remain usable
        // while the saved queue is unavailable. Current/queue readers need the authority first.
        // Explicit episode resolution also checks cross-feed GUID collisions against the queue.
        switch command {
        case .pause, .stop, .setSpeed, .setSleepTimer, .cancelSleepTimer, .extendSleepTimer,
             .downloadLatest, .getPodcasts, .getListeningStats, .openPodcast, .openQueue, .importPodcasts:
            break
        case .playQueue, .skipForward, .skipBackward, .nextEpisode, .restartEpisode,
             .playPodcast, .playEpisode, .nextChapter, .previousChapter, .checkForNewEpisodes,
             .downloadQueue, .markPlayedAndPlayNext, .clearQueue, .getCurrentEpisode,
             .getQueue, .getShareLink, .whatsNext, .bookmarkCurrentMoment:
            do { try await audio.awaitQueueRestoration() }
            catch { return failure(Self.notReady, logAs: "queue restore unavailable", command: command) }
        }
        guard !Task.isCancelled, request == episodeRequestGeneration,
              authorization?.isCurrent != false else {
            return failure(Self.notReady, logAs: "request superseded during queue restore", command: command)
        }

        switch command {
        // MARK: Playback
        case .playQueue:
            if audio.isPlaying {
                return .success(dialog: String(localized: "siri.playback.alreadyPlaying",
                                               defaultValue: "Already playing.",
                                               comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks Siri to start playback and audio is already playing. No arguments."))
            }
            await audio.resumePlayback(authorization: authorization)
            if let item = audio.currentItem {
                return .success(dialog: String(localized: "siri.playback.playing",
                                               defaultValue: "Playing \(item.title).",
                                               comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when playback starts in response to 'play' or 'skip to the next episode'. Argument 1 is the episode title — user content from the podcast feed, never translated."))
            }
            return failure(String(localized: "siri.queue.empty",
                                  defaultValue: "Your queue is empty.",
                                  comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks Siri to play, list or download the queue and it holds no episodes. No arguments."),
                           logAs: "queue empty", command: command)

        case .pause:
            guard audio.currentItem != nil else {
                // An unpublished saved current item can still have a deferred Next.
                // Idle pause cancels it without observing playback or discarding restoration.
                audio.pause()
                return failure(Self.nothingPlaying, logAs: "nothing playing", command: command)
            }
            player.pause()
            return .success(dialog: String(localized: "siri.playback.paused",
                                           defaultValue: "Paused.",
                                           comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said after the user asks Siri to pause playback. No arguments."))

        case .stop:
            player.stopPlayback()
            return .success(dialog: String(localized: "siri.playback.stopped",
                                           defaultValue: "Stopped.",
                                           comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said after the user asks Siri to stop playback. No arguments."))

        case .skipForward:
            guard audio.currentItem != nil else { return failure(Self.nothingPlaying, logAs: "nothing playing", command: command) }
            player.seekRelative(seconds: Double(audio.skipIntervals.forward))
            return .success(dialog: String(localized: "siri.playback.skippedForward",
                                           defaultValue: "Skipped forward.",
                                           comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said after the user asks Siri to skip ahead by the user's configured skip-forward interval. No arguments."))

        case .skipBackward:
            guard audio.currentItem != nil else { return failure(Self.nothingPlaying, logAs: "nothing playing", command: command) }
            player.seekRelative(seconds: -Double(audio.skipIntervals.backward))
            return .success(dialog: String(localized: "siri.playback.skippedBack",
                                           defaultValue: "Skipped back.",
                                           comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said after the user asks Siri to skip back by the user's configured skip-back interval. No arguments."))

        case .nextEpisode:
            // What the transition will load, read BEFORE it starts: `skipToNext` only starts a Task,
            // so `currentItem` is still the episode being skipped until that Task has run. Past the
            // rows Next left at the top of Up Next, as the transition passes them.
            guard let upcoming = audio.episodeNextWillPlay else {
                return failure(String(localized: "siri.queue.nothingNext",
                                      defaultValue: "Nothing next in your queue.",
                                      comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks for the next episode, or what is up next, and the queue is empty. No arguments."),
                               logAs: "queue empty", command: command)
            }
            player.skipToNext(authorization: authorization)
            await awaitQueueTransition(audio)
            let next = audio.currentItem?.id == upcoming.id ? upcoming.title : nil
            return .success(dialog: next.map {
                String(localized: "siri.playback.playing",
                       defaultValue: "Playing \($0).",
                       comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when playback starts in response to 'play' or 'skip to the next episode'. Argument 1 is the episode title — user content from the podcast feed, never translated.")
            } ?? String(localized: "siri.playback.playingNextEpisode",
                        defaultValue: "Playing next episode.",
                        comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when Siri advances to the next queued episode but its title is not known yet. No arguments."))

        case .restartEpisode:
            guard let item = audio.currentItem else { return failure(Self.nothingPlaying, logAs: "nothing playing", command: command) }
            player.seek(to: 0)
            return .success(dialog: String(localized: "siri.playback.restarting",
                                           defaultValue: "Restarting \(item.title).",
                                           comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said after the user asks Siri to start the current episode over. Argument 1 is the episode title — user content from the podcast feed, never translated."))

        case .setSpeed(let requested):
            let clamped = min(max(requested, 0.5), 3.0)
            player.setPlaybackRate(clamped)
            // `fractionLength(0...2)`, not `(1)`. One fraction digit rounds
            // 0.75 to "0.8", 1.25 to "1.2" and 1.75 to "1.8" — three of the
            // nine presets — so Siri was speaking a rate the app was not
            // playing while the screen showed the right one. Same defect the
            // on-screen readout was fixed for earlier; the voice path kept it.
            let rate = clamped.formatted(.number.precision(.fractionLength(0...2)))
            return .success(dialog: String(localized: "siri.playback.speedSet",
                                           defaultValue: "Speed set to \(rate)x.",
                                           comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said after the user asks Siri to change the playback speed. Argument 1 is the already-formatted rate, which carries its own locale's decimal separator (1.5 in English, 1,5 in French). The trailing 'x' is the English multiplier abbreviation and is part of this string: the multiplier convention differs by language, so replace it with whatever your language says aloud for 'times'."))

        case .playPodcast(let feedUrl):
            guard let podcastManager else { return failure(Self.notReady, logAs: "podcastManager nil", command: command, unexpected: true) }
            guard let podcast = podcastManager.subscriptions.first(where: { $0.url == feedUrl }) else {
                return failure(String(localized: "siri.library.podcastNotFound",
                                      defaultValue: "That podcast isn't in your library.",
                                      comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user names a podcast to play, download or open and the app is not subscribed to it. No arguments."),
                               logAs: "feed not in library", command: command)
            }
            let latest = SiriLibraryReads.latestPlayableEpisode(of: podcast)
            guard let latest else {
                return failure(String(localized: "siri.playback.noPlayableEpisodes",
                                      defaultValue: "\(podcast.title) has no playable episodes.",
                                      comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks Siri to play a subscribed podcast whose feed carries no episode with audio. Argument 1 is the podcast title — user content from the feed, never translated."),
                               logAs: "no playable episodes", command: command)
            }
            // Awaited: the intent must not return, or speak "Playing", before audio is established.
            guard await player.playEpisodeAwaitingLoad(latest) else {
                return failure(Self.episodeUnavailable, logAs: "episode did not load", command: command)
            }
            return .success(dialog: String(localized: "siri.playback.playingFromPodcast",
                                           defaultValue: "Playing \(latest.title) from \(podcast.title).",
                                           comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when Siri starts the newest episode of a podcast the user named. Argument 1 is the episode title and argument 2 the podcast title — both user content from the feed, never translated."))

        case .playEpisode(let feedUrl, let guid):
            guard let playbackResolver, !feedUrl.isEmpty, !guid.isEmpty else {
                return failure(Self.episodeUnavailable, logAs: "episode identity or resolver unavailable",
                               command: command)
            }
            let requestGeneration = episodeRequestGeneration
            let oldCurrent = audio.currentItem.map {
                PlaybackEpisodeIdentity(feedURL: $0.podcastUrl, guid: $0.id)
            }
            let oldQueue = audio.queue.map {
                PlaybackEpisodeIdentity(feedURL: $0.podcastUrl, guid: $0.id)
            }
            let oldEventTime = audio.playbackEventTime
            let oldIsPlaying = audio.isPlaying
            let oldIntendsPlayback = audio.intendsPlayback
            #if os(macOS)
            let oldCommandRevision = audio.macPlaybackCommandRevision
            #endif
            @MainActor func ownsRequest() -> Bool {
                guard !Task.isCancelled, episodeRequestGeneration == requestGeneration,
                      authorization?.isCurrent != false,
                      audio.currentItem.map({ PlaybackEpisodeIdentity(feedURL: $0.podcastUrl, guid: $0.id) }) == oldCurrent,
                      audio.queue.map({ PlaybackEpisodeIdentity(feedURL: $0.podcastUrl, guid: $0.id) }) == oldQueue,
                      audio.playbackEventTime == oldEventTime,
                      audio.isPlaying == oldIsPlaying,
                      audio.intendsPlayback == oldIntendsPlayback else { return false }
                #if os(macOS)
                guard audio.macPlaybackCommandRevision == oldCommandRevision else { return false }
                #endif
                return true
            }
            let snapshot: PlaybackEpisodeSnapshot?
            do {
                snapshot = try await playbackResolver.playbackSnapshot(for:
                    PlaybackEpisodeIdentity(feedURL: feedUrl, guid: guid))
            } catch {
                return failure(Self.episodeUnavailable, logAs: "episode lookup failed", command: command)
            }
            guard ownsRequest(), let snapshot,
                  snapshot.queueItem.podcastUrl == feedUrl, snapshot.queueItem.id == guid else {
                return failure(Self.episodeUnavailable, logAs: "episode unavailable or superseded",
                               command: command)
            }
            if let authorization, !(await authorization.permitsEpisode(snapshot.queueItem)) {
                return failure(Self.episodeUnavailable, logAs: "episode authorization changed", command: command)
            }
            guard ownsRequest() else {
                return failure(Self.episodeUnavailable, logAs: "episode authorization superseded", command: command)
            }
            let activated = await player.playResolvedEpisode(snapshot, requiringCurrentRequest: ownsRequest,
                                                             authorization: authorization)
            guard activated, !Task.isCancelled, episodeRequestGeneration == requestGeneration else {
                return failure(Self.episodeUnavailable, logAs: "episode activation failed or was superseded",
                               command: command)
            }
            return .success(dialog: String(localized: "siri.playback.playingFromPodcast",
                defaultValue: "Playing \(snapshot.queueItem.title) from \(snapshot.queueItem.podcastTitle).",
                comment: "Spoken aloud by Siri after starting playback of a selected episode. Argument 1 is the episode title and argument 2 the podcast title — both user content from the feed, never translated."))

        // MARK: Chapters
        case .nextChapter, .previousChapter:
            guard audio.currentItem != nil else { return failure(Self.nothingPlaying, logAs: "nothing playing", command: command) }
            // The currently-playing item is a `ChapterCoordinator`-owned
            // surface (chapter-images plan's "currently-playing item" rule),
            // so read its already-resolved chapters — the same embedded-first
            // list CarPlay chapter-seek and the mini-player chapter button
            // use. Fetching the feed-only chain here (the pre-fix behaviour)
            // answered "This episode doesn't have chapters" for any episode
            // whose chapters are embedded in the audio file and absent from
            // the feed — exactly the shows this feature added support for.
            let chapters = chapterCoordinator?.visibleChapters ?? []
            guard !chapters.isEmpty else {
                return failure(String(localized: "siri.chapters.none",
                                      defaultValue: "This episode doesn't have chapters.",
                                      comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks Siri for the next or previous chapter and the playing episode has none. No arguments."),
                               logAs: "no chapters", command: command)
            }
            let target: Chapter?
            if case .nextChapter = command {
                target = ChapterNavigator.next(in: chapters, after: audio.currentPosition)
            } else {
                target = ChapterNavigator.previous(in: chapters, before: audio.currentPosition,
                                                   restartThreshold: 3)
            }
            if let target {
                player.seek(to: target.startTime)
                return .success(dialog: String(localized: "siri.chapters.jumpingTo",
                                               defaultValue: "Jumping to \(target.title).",
                                               comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said after Siri seeks to the next or previous chapter. Argument 1 is the chapter title — user content from the episode's chapter data, never translated."))
            }
            if case .previousChapter = command {
                player.seek(to: 0)   // before first chapter boundary → start of episode
                return .success(dialog: String(localized: "siri.chapters.backToBeginning",
                                               defaultValue: "Back to the beginning.",
                                               comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks for the previous chapter while already inside the first one, so playback jumps to the start of the episode. No arguments."))
            }
            return failure(String(localized: "siri.chapters.alreadyLast",
                                  defaultValue: "You're already in the last chapter.",
                                  comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks for the next chapter and the last one is already playing. No arguments."),
                           logAs: "already in last chapter", command: command)

        // MARK: Sleep timer
        case .setSleepTimer(let minutes):
            let clamped = min(max(minutes, 1), 480)
            sleepTimer.start(minutes: clamped)
            return .success(dialog: String(localized: "siri.sleepTimer.set",
                                           defaultValue: "Sleep timer set for \(clamped) minutes.",
                                           comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said after the user asks Siri to start a sleep timer. Argument 1 is the length in minutes, clamped to 1–480. Plural rules live in the catalog."))

        case .cancelSleepTimer:
            guard sleepTimer.isActive || sleepTimer.stopAfterCurrentEpisode else {
                return failure(String(localized: "siri.sleepTimer.notRunning",
                                      defaultValue: "There's no sleep timer running.",
                                      comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks Siri to cancel or extend the sleep timer and none is running. No arguments."),
                               logAs: "no active timer", command: command)
            }
            sleepTimer.cancelByUser()
            return .success(dialog: String(localized: "siri.sleepTimer.cancelled",
                                           defaultValue: "Sleep timer cancelled.",
                                           comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said after the user asks Siri to cancel a running sleep timer. No arguments."))

        case .extendSleepTimer(let minutes):
            guard sleepTimer.isActive else {
                return failure(String(localized: "siri.sleepTimer.notRunning",
                                      defaultValue: "There's no sleep timer running.",
                                      comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks Siri to cancel or extend the sleep timer and none is running. No arguments."),
                               logAs: "no active timer", command: command)
            }
            let clamped = min(max(minutes, 1), 480)
            sleepTimer.extend(minutes: clamped)
            return .success(dialog: String(localized: "siri.sleepTimer.extended",
                                           defaultValue: "Sleep timer extended by \(clamped) minutes.",
                                           comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said after the user asks Siri to add time to a running sleep timer. Argument 1 is how many minutes were added, clamped to 1–480. Plural rules live in the catalog."))

        // MARK: Getters/actions that at least honor the nothing-playing guard
        case .getCurrentEpisode:
            guard let item = audio.currentItem else { return failure(Self.nothingPlaying, logAs: "nothing playing", command: command) }
            let snap = EpisodeSnapshot(item: item, livePositionSeconds: Int(audio.currentPosition))
            return .episode(snap, dialog: String(localized: "siri.playback.nowPlayingFromPodcast",
                                                 defaultValue: "Now playing \(item.title) from \(item.podcastTitle).",
                                                 comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks Siri what is playing. Argument 1 is the episode title and argument 2 the podcast title — both user content from the feed, never translated."))

        case .bookmarkCurrentMoment(let note):
            guard let item = audio.currentItem else { return failure(Self.nothingPlaying, logAs: "nothing playing", command: command) }
            guard let podcastManager else { return failure(Self.notReady, logAs: "podcastManager nil", command: command, unexpected: true) }
            let position = audio.currentPosition
            // The bookmark intent runs backgrounded (openAppWhenRun = false), so
            // its write is exactly the one SuspensionGuard may decline. Never
            // speak success for a note that was not committed.
            guard podcastManager.annotationService.createAnnotation(
                episodeUrl: item.audioUrl,
                podcastUrl: item.podcastUrl,
                episodeGuid: item.id,
                timestampSec: position,
                noteText: note ?? "",
                podcastTitle: item.podcastTitle,
                episodeTitle: item.title,
                artUrl: item.artworkUrl,
                durationSec: item.durationSeconds.map(Double.init)) != nil
            else {
                return failure(String(localized: "siri.bookmark.saveFailed",
                                      defaultValue: "I couldn't save that bookmark. Try again in a moment.",
                                      comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks Siri to bookmark the current moment and the note could not be written to storage. No arguments."),
                               logAs: "annotation save not persisted", command: command, unexpected: true)
            }
            return .success(dialog:
                String(localized: "siri.bookmark.created",
                       defaultValue: "Bookmarked at \(TimestampFormatter.mmss(Int(position))) in \(item.title).",
                       comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said after the user asks Siri to bookmark the current moment. Argument 1 is a playback position already formatted as m:ss or h:mm:ss; argument 2 is the episode title — user content from the feed, never translated."))

        case .getShareLink:
            guard let item = audio.currentItem else { return failure(Self.nothingPlaying, logAs: "nothing playing", command: command) }
            let position = Int(audio.currentPosition)
            // The episode's own web page is the fallback when no rich link is made, as the share sheet passes it; for a
            // private or paid feed only a page that is public itself (`ShareLinkBuilder.publicPage`). Read on the resolver's actor: an intent can launch the app in the background,
            // and a store fetch on the main actor there is the 0x8BADF00D class. A failed read shares without a page.
            var episodeLink: String?
            if let playbackResolver {
                do {
                    episodeLink = try await playbackResolver.episodeLink(
                        for: PlaybackEpisodeIdentity(feedURL: item.podcastUrl, guid: item.id))
                } catch {
                    log.error("⟦siri-handler⟧ episode link lookup failed: \(error.localizedDescription, privacy: .public)")
                }
            }
            let builder = shareLinkBuilder
            let outcome = await builder.makeItems(for: ShareRequest(
                kind: .episode,
                podcastUrl: item.podcastUrl,
                episodeUrl: item.audioUrl,
                episodeGuid: item.id,
                startSec: position,
                episodeTitle: item.title,
                podcastTitle: item.podcastTitle,
                episodeLink: episodeLink))
            // A private or paid feed with no public page is refused on purpose, and said so.
            guard case .items(let items) = outcome else {
                return failure(Self.privateFeedNotShared, logAs: "private or paid feed with no public page, refused", command: command)
            }
            guard let url = items.compactMap({ $0 as? URL }).first else {
                return failure(String(localized: "siri.share.buildFailed",
                                      defaultValue: "Couldn't build a share link right now.",
                                      comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks Siri to share the current episode and no shareable link could be produced. No arguments."),
                               logAs: "share builder returned no URL", command: command, unexpected: true)
            }
            return .url(url, dialog:
                String(localized: "siri.share.link",
                       defaultValue: "Here's your link to \(item.title) at \(TimestampFormatter.mmss(position)).",
                       comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when Siri hands the user a share link to the current episode at the current moment. Argument 1 is the episode title — user content from the feed, never translated; argument 2 is a playback position already formatted as m:ss or h:mm:ss."))

        case .getQueue:
            let snaps = audio.queue.map { EpisodeSnapshot(item: $0) }
            let dialog = snaps.isEmpty
                ? String(localized: "siri.queue.empty",
                         defaultValue: "Your queue is empty.",
                         comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks Siri to play, list or download the queue and it holds no episodes. No arguments.")
                : String(localized: "siri.queue.episodeCount",
                         defaultValue: "You have \(snaps.count) episodes in your queue.",
                         comment: "Spoken by Siri when the user asks what is in their queue. Argument 1 is the count. Plural rules live in the catalog.")
            return .episodes(snaps, dialog: dialog)

        case .getPodcasts:
            guard let podcastManager else { return failure(Self.notReady, logAs: "podcastManager nil", command: command, unexpected: true) }
            // Plain values first: the models belong to the main actor.
            let rows = podcastManager.subscriptions.map {
                (url: $0.url, title: $0.title, author: $0.author, logo: $0.logoUrl,
                 flagged: $0.requiresAuth || $0.feedUsername != nil)
            }
            // A show is also withheld from the OS 27 schema queries when Keychain credentials exist for its URL
            // (anything but a definite "absent"), the same definition AudioManager uses for queued episodes:
            // credentials survive unsubscribe, so resubscribing with the flags clear must not bring it back to
            // Siri. The Keychain is read through the player's presence resolver, off the main actor, and only for
            // shows the flags have not already withheld.
            let resolver = audio.feedCredentialPresenceResolver
            let unflagged = Set(rows.filter { !$0.flagged }.map(\.url))
            let presence = await Task.detached { () -> [String: FeedCredentialPresence] in
                var answers: [String: FeedCredentialPresence] = [:]
                for url in unflagged { answers[url] = await resolver(url) }
                return answers
            }.value
            let snaps = rows.map {
                PodcastSnapshot(feedUrl: $0.url, title: $0.title, author: $0.author, artworkUrl: $0.logo,
                                withholdFromSystem: $0.flagged || (presence[$0.url] ?? .unknown) != .absent)
            }
            return .podcasts(snaps, dialog: String(localized: "siri.library.podcastCount",
                                                   defaultValue: "You follow \(snaps.count) podcasts.",
                                                   comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks Siri which podcasts they follow. Argument 1 is how many podcasts are subscribed. Plural rules live in the catalog."))

        case .whatsNext:
            // What Next plays, past the rows Next left at the top of Up Next.
            guard let first = audio.episodeNextWillPlay else {
                return failure(String(localized: "siri.queue.nothingNext",
                                      defaultValue: "Nothing next in your queue.",
                                      comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks for the next episode, or what is up next, and the queue is empty. No arguments."),
                               logAs: "queue empty", command: command)
            }
            let snap = EpisodeSnapshot(item: first)
            return .episode(snap, dialog: String(localized: "siri.queue.upNext",
                                                 defaultValue: "Up next is \(snap.title) from \(first.podcastTitle).",
                                                 comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks Siri what is up next in the queue. Argument 1 is the episode title and argument 2 the podcast title — both user content from the feed, never translated."))

        // MARK: Queue & library
        case .checkForNewEpisodes:
            guard let podcastManager, let downloadManager else {
                return failure(Self.notReady, logAs: "podcastManager or downloadManager nil", command: command, unexpected: true)
            }
            let syncLog = Logger(subsystem: "com.yourpods", category: "sync")
            let episodesBefore = Self.libraryContext(podcastManager).map(SiriLibraryReads.episodeCount(in:)) ?? 0
            syncLog.info("⟦siri-handler⟧ checkForNewEpisodes: refreshAndSync starting")
            let strategy = settings.syncConflictStrategy
            let conflicts = await podcastManager.refreshAndSync(
                playerManager: player,
                downloadManager: downloadManager,
                settingsManager: settings,
                // Omitting this defaults to .serverWins, so a sync the user triggered by
                // voice silently resolved conflicts against a setting they had changed.
                strategy: strategy)
            player.deliverConflicts(conflicts, strategy: strategy)
            let episodesAfter = Self.libraryContext(podcastManager).map(SiriLibraryReads.episodeCount(in:)) ?? 0
            let newCount = max(0, episodesAfter - episodesBefore)
            syncLog.info("⟦siri-handler⟧ checkForNewEpisodes: \(newCount) new")
            return .success(dialog: newCount == 0
                ? String(localized: "siri.refresh.noNewEpisodes",
                         defaultValue: "You're all caught up — no new episodes.",
                         comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said after the user asks Siri to check for new episodes and the refresh found none. No arguments.")
                : String(localized: "siri.refresh.newEpisodeCount",
                         defaultValue: "Found \(newCount) new episodes.",
                         comment: "Spoken by Siri after a feed refresh. Argument 1 is how many new episodes appeared. Plural rules live in the catalog."))

        case .downloadQueue:
            guard let downloadManager else {
                return failure(Self.notReady, logAs: "downloadManager nil", command: command, unexpected: true)
            }
            guard !audio.queue.isEmpty else {
                return failure(String(localized: "siri.queue.empty",
                                      defaultValue: "Your queue is empty.",
                                      comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks Siri to play, list or download the queue and it holds no episodes. No arguments."),
                               logAs: "queue empty", command: command)
            }
            // A clip row's id is its clip's, so a request for it would be keyed by an id no episode has.
            let clipRows = audio.queue.filter(\.isClipRow).count
            if clipRows > 0 { log.info("⟦CLIPROW⟧ siri download skips \(clipRows) clip row(s)") }
            let pending = audio.queue.filter { !$0.isClipRow && !downloadManager.isDownloaded($0.id) }
            guard !pending.isEmpty else {
                return .success(dialog: String(localized: "siri.download.allDownloaded",
                                               defaultValue: "Everything in your queue is already downloaded.",
                                               comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks Siri to download the queue and every episode in it is already on the device. No arguments."))
            }
            let cellularAllowed = siriMayUseCellular(settings: settings)
            for item in pending {
                downloadManager.download(DownloadRequest(queueItem: item), cellularAllowed: cellularAllowed)
            }
            return .success(dialog: String(localized: "siri.download.startedCount",
                                           defaultValue: "Downloading \(pending.count) episodes.",
                                           comment: "Spoken by Siri when downloads begin. Argument 1 is how many episodes were queued for download. Plural rules live in the catalog."))

        case .downloadLatest(let feedUrl):
            guard let downloadManager, let podcastManager else {
                return failure(Self.notReady, logAs: "downloadManager or podcastManager nil", command: command, unexpected: true)
            }
            guard let podcast = podcastManager.subscriptions.first(where: { $0.url == feedUrl }) else {
                return failure(String(localized: "siri.library.podcastNotFound",
                                      defaultValue: "That podcast isn't in your library.",
                                      comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user names a podcast to play, download or open and the app is not subscribed to it. No arguments."),
                               logAs: "feed not in library", command: command)
            }
            let latest = SiriLibraryReads.latestPlayableEpisode(of: podcast)
            guard let latest, let request = DownloadRequest.make(episode: latest, p3Default: settings.p3Enabled) else {
                return failure(String(localized: "siri.download.noDownloadableEpisodes",
                                      defaultValue: "\(podcast.title) has no downloadable episodes.",
                                      comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks Siri to download the latest episode of a subscribed podcast whose feed carries no downloadable audio. Argument 1 is the podcast title — user content from the feed, never translated."),
                               logAs: "no downloadable episodes", command: command)
            }
            if downloadManager.isDownloaded(latest.guid) {
                return .success(dialog: String(localized: "siri.download.alreadyDownloaded",
                                               defaultValue: "\(latest.title) is already downloaded.",
                                               comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks Siri to download a podcast's latest episode and it is already on the device. Argument 1 is the episode title — user content from the feed, never translated."))
            }
            downloadManager.download(request, cellularAllowed: siriMayUseCellular(settings: settings))
            return .success(dialog: String(localized: "siri.download.started",
                                           defaultValue: "Downloading \(latest.title).",
                                           comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when Siri starts downloading a podcast's latest episode. Argument 1 is the episode title — user content from the feed, never translated."))

        case .markPlayedAndPlayNext:
            guard let current = audio.currentItem else {
                return failure(Self.nothingPlaying, logAs: "nothing playing", command: command)
            }
            // Read BEFORE marking: what the advance will load. Marking played already advances the
            // queue itself (an async transition), so there is no second skip to make here, and
            // `currentItem` is still `current` until that transition has run. Past the rows Next
            // left at the top of Up Next, as the advance passes them.
            let upcoming = audio.episodeNextWillPlay
            // `autoPlay: true`: "play next" plays, even when the player was paused.
            player.markCurrentEpisodeAsPlayed(fromSync: false, autoPlay: true)
            if upcoming != nil { await awaitQueueTransition(audio) }
            if let upcoming, audio.currentItem?.id == upcoming.id {
                return .success(dialog: String(localized: "siri.markPlayed.andPlayingNext",
                                               defaultValue: "Marked played. Now playing \(upcoming.title).",
                                               comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said after the user asks Siri to mark the current episode played and playback moves on to the next queued one. Argument 1 is the title of the episode now playing — user content from the feed, never translated."))
            }
            return .success(dialog: String(localized: "siri.markPlayed.done",
                                           defaultValue: "Marked \(current.title) as played.",
                                           comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said after the user asks Siri to mark the current episode played and there is nothing queued to play next. Argument 1 is the episode title — user content from the feed, never translated."))

        case .clearQueue:
            let clear = player.clearAllQueue()
            let cleared = await withTaskCancellationHandler {
                await clear.value
            } onCancel: {
                clear.cancel()
            }
            guard cleared else { return failure(Self.notReady, logAs: "queue clear was not applied", command: command) }
            return .success(dialog: String(localized: "siri.queue.cleared",
                                           defaultValue: "Queue cleared.",
                                           comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said after the user asks Siri to empty the queue. No arguments."))

        case .getListeningStats:
            // The live action map when there is one: the cache is frozen at the last Listening Stats visit, so
            // "minutes today" read from it went to 0 the day after. The cache is only the fallback.
            let live = podcastManager.map {
                ListeningStatsService.computeAndCache(actions: Array($0.actionMap.values),
                                                      subscriptions: $0.subscriptions,
                                                      completionRemainingSeconds: settings.completionRemainingSeconds)
            }
            guard let stats = live ?? ListeningStatsService.loadFromCache() else {
                return failure(String(localized: "siri.stats.notReady",
                                      defaultValue: "Stats aren't ready yet — open Listening Stats in YourPods first.",
                                      comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks Siri for listening stats before the app has ever built its stats cache. 'Listening Stats' names an in-app screen and 'YourPods' is the app name: use the same wording your translation gives that screen, and never translate the app name. No arguments."),
                               logAs: "no stats cache", command: command)
            }
            let snapshot = ListeningStatsSnapshot(
                minutesToday: ListeningStatsService.minutes(in: stats.dailyListening, daysBack: 1),
                minutesThisWeek: ListeningStatsService.minutes(in: stats.dailyListening, daysBack: 7),
                episodesCompleted: stats.episodesCompleted,
                currentStreakDays: stats.currentStreak)
            return .stats(snapshot, dialog:
                String(localized: "siri.stats.summary",
                       defaultValue: "You've listened \(snapshot.minutesToday) minutes today and \(snapshot.minutesThisWeek) minutes this week.",
                       comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user asks Siri for their listening stats. Argument 1 is minutes listened today, argument 2 is minutes listened over the last seven days; each count governs its own 'minutes', so plural rules live in the catalog."))

        case .openPodcast(let feedUrl):
            guard let navigationState, let podcastManager else {
                return failure(Self.notReady, logAs: "navigationState or podcastManager nil", command: command, unexpected: true)
            }
            guard let podcast = podcastManager.subscriptions.first(where: { $0.url == feedUrl }) else {
                return failure(String(localized: "siri.library.podcastNotFound",
                                      defaultValue: "That podcast isn't in your library.",
                                      comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said when the user names a podcast to play, download or open and the app is not subscribed to it. No arguments."),
                               logAs: "feed not in library", command: command)
            }
            navigationState.navigateToLibrary(podcast: podcast)
            return .success(dialog: String(localized: "siri.navigation.openingPodcast",
                                           defaultValue: "Opening \(podcast.title).",
                                           comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said as Siri opens the app on a podcast's page. Argument 1 is the podcast title — user content from the feed, never translated."))

        case .openQueue:
            guard let navigationState else {
                return failure(Self.notReady, logAs: "navigationState nil", command: command, unexpected: true)
            }
            navigationState.go(to: .upNext)
            return .success(dialog: String(localized: "siri.navigation.openingQueue",
                                           defaultValue: "Opening your queue.",
                                           comment: "Spoken aloud by Siri, so it must sound natural read out rather than read on screen. Said as Siri opens the app on the Up Next queue tab. No arguments."))

        case .importPodcasts(let links):
            guard let importer else {
                return failure(Self.notReady, logAs: "importer nil", command: command, unexpected: true)
            }
            // One link per line: the link reader splits on whitespace, and the review opens from the root.
            importer.openLinks(links.joined(separator: "\n"), origin: .shortcut)
            return .success(dialog: String(localized: "siri.import.opening",
                                           defaultValue: "Opening YourPods to review your podcasts.",
                                           comment: "Returned by the Siri handler as the Import Podcasts action opens the app on the import's review. The action brings the app to the front rather than speaking it today, but like every siri.* string it must sound natural read aloud. YourPods is the product name — never translate it. No arguments."))
        }
    }

    /// The store's main context, as a subscription sees it. A library with no subscription has no
    /// episodes to count.
    private static func libraryContext(_ podcastManager: PodcastManager) -> ModelContext? {
        podcastManager.subscriptions.first?.modelContext
    }

    /// Suspends until the queue transition `skipToNext` started has finished loading, or was
    /// superseded. `AudioManager` raises `isAdvancingQueue` synchronously when it starts one and
    /// lowers it when its load ends, but does not hand the transition's `Task` back, so this
    /// watches the flag. The intent must not return before then (see `WidgetPlaybackBridge`).
    private func awaitQueueTransition(_ audio: AudioManager) async {
        while audio.isAdvancingQueue, !Task.isCancelled {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                withObservationTracking { _ = audio.isAdvancingQueue } onChange: { continuation.resume() }
            }
        }
    }

    /// Whether a Siri download may use cellular. Siri has already
    /// said "Downloading…", so a request is never skipped: under Wi-Fi Only it waits for Wi-Fi instead.
    private func siriMayUseCellular(settings: SettingsManager) -> Bool {
        let monitor = podcastManager?.networkMonitor
        let route = DownloadRoute.decide(origin: .siri, policy: settings.autoDownloadNetworkPolicy,
                                         isExpensive: monitor?.isExpensive ?? false,
                                         isConnected: monitor?.isConnected ?? true, platform: .current)
        if case .start(let allowed) = route { return allowed }
        return true
    }

    /// Project rule: guards always log when they fire. `reason` must be a static
    /// literal — the user-facing `message` may interpolate user data (titles) and
    /// must never reach public log output.
    private func failure(_ message: String, logAs reason: StaticString,
                         command: SiriIntentCommand, unexpected: Bool = false) -> IntentOutcome {
        if unexpected {
            log.error("⟦siri-handler⟧ \(command.caseName, privacy: .public) failed: \(reason, privacy: .public)")
        } else {
            log.info("⟦siri-handler⟧ \(command.caseName, privacy: .public) declined: \(reason, privacy: .public)")
        }
        return .failure(message: message)
    }
}
