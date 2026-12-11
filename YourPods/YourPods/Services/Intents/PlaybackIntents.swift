import AppIntents
import Foundation

// MARK: - Shared result helper

extension IntentOutcome {
    /// Every intent speaks the outcome's dialog — success or honest failure.
    var dialogValue: IntentDialog { IntentDialog(stringLiteral: spokenDialog) }
}

// MARK: - Play / Resume (AudioPlaybackIntent: background audio-start grant)

struct PlayQueueIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play My Queue"
    static let description = IntentDescription("Resume playback or start playing your queue.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary { Summary("Play my queue") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.playQueue)
        return .result(dialog: outcome.dialogValue)
    }
}

struct ResumePlaybackIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Resume Playback"
    static let description = IntentDescription("Resume the currently paused episode.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary { Summary("Resume playback") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.playQueue)
        return .result(dialog: outcome.dialogValue)
    }
}

// MARK: - Pause / Stop

struct PausePodcastIntent: AppIntent {
    static let title: LocalizedStringResource = "Pause Playback"
    static let description = IntentDescription("Pause the currently playing episode.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary { Summary("Pause playback") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.pause)
        return .result(dialog: outcome.dialogValue)
    }
}

struct StopPlaybackIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Playback"
    static let description = IntentDescription("Stop playback and clear the current episode.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary { Summary("Stop playback") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.stop)
        return .result(dialog: outcome.dialogValue)
    }
}

// MARK: - Skip

struct SkipForwardIntent: AppIntent {
    static let title: LocalizedStringResource = "Skip Forward"
    static let description = IntentDescription("Skip forward 30 seconds.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary { Summary("Skip forward") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.skipForward)
        return .result(dialog: outcome.dialogValue)
    }
}

struct SkipBackwardIntent: AppIntent {
    static let title: LocalizedStringResource = "Skip Backward"
    static let description = IntentDescription("Skip backward 15 seconds.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary { Summary("Skip backward") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.skipBackward)
        return .result(dialog: outcome.dialogValue)
    }
}

struct SkipToNextIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Next Episode"
    static let description = IntentDescription("Skip to the next episode in the queue.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary { Summary("Skip to the next episode") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.nextEpisode)
        return .result(dialog: outcome.dialogValue)
    }
}

// MARK: - What's Playing

struct WhatsPlayingIntent: AppIntent {
    static let title: LocalizedStringResource = "What's Playing"
    static let description = IntentDescription("Find out what episode is currently playing.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary { Summary("Get what's playing") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.getCurrentEpisode)
        return .result(dialog: outcome.dialogValue)
    }
}

// MARK: - Sleep timer

struct CancelSleepTimerIntent: AppIntent {
    static let title: LocalizedStringResource = "Cancel Sleep Timer"
    static let description = IntentDescription("Cancel the active sleep timer.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary { Summary("Cancel the sleep timer") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.cancelSleepTimer)
        return .result(dialog: outcome.dialogValue)
    }
}

// MARK: - Parameterized intents

struct PlayPodcastIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Podcast"
    static let description = IntentDescription("Play the latest episode of a podcast from your library.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary {
        Summary("Play the latest episode of \(\.$podcast)")
    }

    @Parameter(title: "Podcast")
    var podcast: PodcastEntity

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.playPodcast(feedUrl: podcast.id))
        return .result(dialog: outcome.dialogValue)
    }
}

/// Kept for saved-shortcut continuity; identical behavior to PlayPodcastIntent.
struct PlayLatestIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Latest Episode"
    static let description = IntentDescription("Play the latest episode of a podcast from your library.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary {
        Summary("Play the latest episode of \(\.$podcast)")
    }

    @Parameter(title: "Podcast")
    var podcast: PodcastEntity

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.playPodcast(feedUrl: podcast.id))
        return .result(dialog: outcome.dialogValue)
    }
}

// OS 27 audio schema identities are additive: saved Shortcuts continue to use
// PodcastEntity, EpisodeEntity, PlayPodcastIntent and PlayLatestIntent.
@available(iOS 27, macOS 27, *)
@AppEntity(schema: .audio.podcastShow)
struct SchemaShow {
    static let defaultQuery = SchemaShowQuery()
    let id: String
    var title: String
    var showDescription: String?

    init(snapshot: PodcastSnapshot) {
        self.id = snapshot.feedUrl
        self.title = snapshot.title
        self.showDescription = nil
    }

    var displayRepresentation: DisplayRepresentation {
        .init(title: LocalizedStringResource("entity.podcast.title",
            defaultValue: "\(title)",
            comment: "A show's title as Siri shows it. The argument is feed content, never translated."))
    }
}

@available(iOS 27, macOS 27, *)
struct SchemaShowQuery: EntityStringQuery {
    @MainActor
    private func allShows() async -> [SchemaShow] {
        guard case .podcasts(let snapshots, _) = await SiriIntentBridge.shared.perform(.getPodcasts) else {
            return []
        }
        // Withheld from the system by design: private feeds, credentialed or with the secret in the
        // URL, are not Siri-addressable, so "play <private show>" does not find them. This filter is shared by
        // `entities(for:)` and `entities(matching:)`, so a saved id of a private show does not resolve either. The
        // older Shortcuts picker, `PodcastEntityQuery`, deliberately keeps them (the user chooses from their own list).
        return snapshots.filter(\.isPublishableToSystem).map(SchemaShow.init(snapshot:))
    }

    func entities(for identifiers: [String]) async throws -> [SchemaShow] {
        let ids = Set(identifiers)
        return await allShows().filter { ids.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [SchemaShow] {
        await allShows().filter { $0.title.localizedCaseInsensitiveContains(string) }
    }
}

@available(iOS 27, macOS 27, *)
@AppEntity(schema: .audio.podcastEpisode)
struct SchemaEpisode {
    static let defaultQuery = SchemaEpisodeQuery()
    let id: String
    let guid: String
    let podcastUrl: String
    var title: String
    var showName: String?
    var show: SchemaShow?
    var releaseDate: Date?
    var duration: Double?

    init(snapshot: EpisodeSnapshot, show: SchemaShow?) {
        self.id = "\(snapshot.podcastUrl)|\(snapshot.guid)"
        self.guid = snapshot.guid
        self.podcastUrl = snapshot.podcastUrl
        self.title = snapshot.title
        self.showName = snapshot.podcastTitle
        self.show = show
        self.releaseDate = snapshot.pubDate
        self.duration = snapshot.durationSeconds > 0 ? Double(snapshot.durationSeconds) : nil
    }

    var displayRepresentation: DisplayRepresentation {
        .init(title: LocalizedStringResource("entity.episode.title",
            defaultValue: "\(title)",
            comment: "An episode title as Siri shows it. The argument is feed content, never translated."),
            subtitle: showName.map {
                LocalizedStringResource("entity.episode.podcast",
                    defaultValue: "\($0)",
                    comment: "The episode's show name as Siri shows it. The argument is feed content, never translated.")
            })
    }
}

@available(iOS 27, macOS 27, *)
struct SchemaEpisodeQuery: EntityStringQuery {
    @MainActor
    private func availableEpisodes() async -> [SchemaEpisode] {
        var snapshots: [EpisodeSnapshot] = []
        if case .episodes(let queue, _) = await SiriIntentBridge.shared.perform(.getQueue) {
            snapshots.append(contentsOf: queue)
        }
        if case .episode(let current, _) = await SiriIntentBridge.shared.perform(.getCurrentEpisode) {
            snapshots.append(current)
        }
        var orderedIDs: [String] = []
        var firstByID: [String: (identity: PlaybackEpisodeIdentity, episode: SchemaEpisode)] = [:]
        var ambiguousIDs = Set<String>()
        for snapshot in snapshots {
            // Same rule as `SchemaShowQuery.allShows` (withhold private feeds from the system), applied before the
            // ambiguity bookkeeping so a withheld episode can neither be returned nor make a public one ambiguous.
            guard snapshot.isPublishableToSystem else { continue }
            guard !snapshot.podcastUrl.isEmpty, !snapshot.guid.isEmpty else { continue }
            let identity = PlaybackEpisodeIdentity(feedURL: snapshot.podcastUrl, guid: snapshot.guid)
            let id = identity.entityIdentifier
            guard !ambiguousIDs.contains(id) else { continue }
            if let first = firstByID[id] {
                if first.identity != identity {
                    firstByID.removeValue(forKey: id)
                    ambiguousIDs.insert(id)
                }
                continue
            }
            let show = SchemaShow(snapshot: PodcastSnapshot(feedUrl: snapshot.podcastUrl,
                title: snapshot.podcastTitle, author: nil, artworkUrl: nil))
            let episode = SchemaEpisode(snapshot: snapshot, show: show)
            firstByID[id] = (identity, episode)
            orderedIDs.append(id)
        }
        return orderedIDs.compactMap { firstByID[$0]?.episode }
    }

    func entities(for identifiers: [String]) async throws -> [SchemaEpisode] {
        let ids = Set(identifiers)
        return await availableEpisodes().filter { ids.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [SchemaEpisode] {
        await availableEpisodes().filter {
            $0.title.localizedCaseInsensitiveContains(string)
                || ($0.showName?.localizedCaseInsensitiveContains(string) == true)
        }
    }
}

@available(iOS 27, macOS 27, *)
@AppEntity(schema: .audio.warmupAudioQueueResult)
struct WarmupAudioQueueResult: TransientAppEntity {
    init() {}
    var displayRepresentation: DisplayRepresentation { .init(title: "Warmup") }
}

@available(iOS 27, macOS 27, *)
@AppEnum(schema: .audio.playbackAttributes)
enum PlaybackAttributes: String {
    case shuffle
    case `repeat`
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .shuffle: "Shuffle", .repeat: "Repeat"
    ]
}

@available(iOS 27, macOS 27, *)
@AppEnum(schema: .audio.queueInsertionLocation)
enum QueueInsertionLocation: String {
    case next, tail
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .next: "Next", .tail: "Last"
    ]
}

@available(iOS 27, macOS 27, *)
@UnionValue
enum AudioItem {
    case show(SchemaShow)
    case episode(SchemaEpisode)
}

@available(iOS 27, macOS 27, *)
enum AudioSchemaOptionPolicy {
    static func accepts(_ attributes: Set<PlaybackAttributes>,
                        warmup: WarmupAudioQueueResult?,
                        location: QueueInsertionLocation?) -> Bool {
        attributes.isEmpty && warmup == nil && location == nil
    }
}

@available(iOS 27, macOS 27, *)
@AppIntent(schema: .audio.playAudio)
struct PlayAudioIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Audio"
    static let description = IntentDescription("Play a podcast or episode.")
    @available(macOS 27, iOS 27, *)
    static var supportedModes: IntentModes { [.background] }

    var audioEntity: AudioItem
    var playbackAttributes: Set<PlaybackAttributes>
    var warmupAudioQueueResult: WarmupAudioQueueResult?
    var queueLocation: QueueInsertionLocation?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard AudioSchemaOptionPolicy.accepts(playbackAttributes,
            warmup: warmupAudioQueueResult, location: queueLocation) else {
            let explanation = String(localized: "siri.audioSchema.unsupportedOptions",
                defaultValue: "That playback option isn't supported yet.",
                comment: "Spoken by Siri when an OS 27 audio request asks for shuffle, repeat, queue insertion, or queue warmup that YourPods cannot safely honor. No arguments.")
            return .result(dialog: IntentOutcome.failure(message: explanation).dialogValue)
        }

        let command: SiriIntentCommand
        switch audioEntity {
        case .show(let show):
            guard !show.id.isEmpty else {
                return .result(dialog: IntentOutcome.failure(message: Self.episodeUnavailable).dialogValue)
            }
            command = .playPodcast(feedUrl: show.id)
        case .episode(let episode):
            guard !episode.podcastUrl.isEmpty, !episode.guid.isEmpty,
                  episode.id == "\(episode.podcastUrl)|\(episode.guid)",
                  episode.show == nil || episode.show?.id == episode.podcastUrl else {
                return .result(dialog: IntentOutcome.failure(message: Self.episodeUnavailable).dialogValue)
            }
            command = .playEpisode(feedUrl: episode.podcastUrl, guid: episode.guid)
        }
        let outcome = await SiriIntentBridge.shared.perform(command)
        return .result(dialog: outcome.dialogValue)
    }

    private static let episodeUnavailable = String(localized: "siri.audioSchema.episodeUnavailable",
        defaultValue: "That episode isn't available to play.",
        comment: "Spoken by Siri when an OS 27 audio request refers to an episode without a usable local library identity or playable media. No arguments.")
}

struct SetPlaybackSpeedIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Playback Speed"
    static let description = IntentDescription("Change the playback speed.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary {
        Summary("Set playback speed to \(\.$speed)")
    }

    @Parameter(title: "Speed", description: "Playback speed multiplier (0.5–3.0)")
    var speed: Double

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.setSpeed(Float(speed)))
        return .result(dialog: outcome.dialogValue)
    }
}

struct SetSleepTimerIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Sleep Timer"
    static let description = IntentDescription("Pause playback after a number of minutes.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary {
        Summary("Set a sleep timer for \(\.$minutes) minutes")
    }

    @Parameter(title: "Minutes", description: "Minutes until playback pauses (1–480)")
    var minutes: Int

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.setSleepTimer(minutes: minutes))
        return .result(dialog: outcome.dialogValue)
    }
}

// MARK: - Chapter, restart, and sleep-timer verbs

struct RestartEpisodeIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Restart Episode"
    static let description = IntentDescription("Start the current episode over from the beginning.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary { Summary("Restart the current episode") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.restartEpisode)
        return .result(dialog: outcome.dialogValue)
    }
}

struct NextChapterIntent: AppIntent {
    static let title: LocalizedStringResource = "Next Chapter"
    static let description = IntentDescription("Skip to the next chapter of the current episode.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary { Summary("Skip to the next chapter") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.nextChapter)
        return .result(dialog: outcome.dialogValue)
    }
}

struct PreviousChapterIntent: AppIntent {
    static let title: LocalizedStringResource = "Previous Chapter"
    static let description = IntentDescription("Go back to the previous chapter of the current episode.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary { Summary("Go to the previous chapter") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.previousChapter)
        return .result(dialog: outcome.dialogValue)
    }
}

struct ExtendSleepTimerIntent: AppIntent {
    static let title: LocalizedStringResource = "Extend Sleep Timer"
    static let description = IntentDescription("Add time to the running sleep timer.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary {
        Summary("Extend the sleep timer by \(\.$minutes) minutes")
    }

    @Parameter(title: "Minutes", description: "Minutes to add (1–480)", default: 10)
    var minutes: Int

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.extendSleepTimer(minutes: minutes))
        return .result(dialog: outcome.dialogValue)
    }
}
