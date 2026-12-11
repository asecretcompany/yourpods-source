import XCTest
import AppIntents
@testable import YourPods

@MainActor
final class PlaybackIntentTests: XCTestCase {

    private var received: [SiriIntentCommand] = []

    override func setUp() async throws {
        try await super.setUp()
        received = []
        SiriIntentBridge.shared.handler = { [weak self] command in
            self?.received.append(command)
            return .success(dialog: "stub")
        }
    }

    override func tearDown() async throws {
        SiriIntentBridge.shared.handler = nil
        try await super.tearDown()
    }

    // MARK: - Parameterless intents send the right command (table-driven)

    func test_parameterlessIntents_sendExpectedCommand() async throws {
        let cases: [(name: String, run: () async throws -> Void, expected: SiriIntentCommand)] = [
            ("PlayQueue",   { _ = try await PlayQueueIntent().perform() },       .playQueue),
            ("Resume",      { _ = try await ResumePlaybackIntent().perform() },  .playQueue),
            ("Pause",       { _ = try await PausePodcastIntent().perform() },    .pause),
            ("Stop",        { _ = try await StopPlaybackIntent().perform() },    .stop),
            ("SkipFwd",     { _ = try await SkipForwardIntent().perform() },     .skipForward),
            ("SkipBack",    { _ = try await SkipBackwardIntent().perform() },    .skipBackward),
            ("Next",        { _ = try await SkipToNextIntent().perform() },      .nextEpisode),
            ("CancelTimer", { _ = try await CancelSleepTimerIntent().perform() }, .cancelSleepTimer),
            ("WhatsPlaying", { _ = try await WhatsPlayingIntent().perform() },   .getCurrentEpisode),
        ]
        for c in cases {
            received = []
            try await c.run()
            XCTAssertEqual(received, [c.expected], c.name)
        }
    }

    // MARK: - Parameterized intents

    func test_setSleepTimerIntent_passesMinutes() async throws {
        let intent = SetSleepTimerIntent()
        intent.minutes = 45
        _ = try await intent.perform()
        XCTAssertEqual(received, [.setSleepTimer(minutes: 45)])
    }

    func test_setPlaybackSpeedIntent_passesSpeed() async throws {
        let intent = SetPlaybackSpeedIntent()
        intent.speed = 1.5
        _ = try await intent.perform()
        XCTAssertEqual(received, [.setSpeed(1.5)])
    }

    func test_playPodcastIntent_sendsFeedUrlFromEntity() async throws {
        let snap = PodcastSnapshot(feedUrl: "https://feed/atp", title: "ATP",
                                   author: nil, artworkUrl: nil)
        let intent = PlayPodcastIntent()
        intent.podcast = PodcastEntity(snapshot: snap)
        _ = try await intent.perform()
        XCTAssertEqual(received, [.playPodcast(feedUrl: "https://feed/atp")])
    }

    @available(iOS 27, macOS 27, *)
    func test_audioSchemaPlay_dispatchesShowAsLegacyLatestAndEpisodeByExactIdentity() async throws {
        let show = SchemaShow(snapshot: PodcastSnapshot(feedUrl: "https://feed/atp",
            title: "ATP", author: nil, artworkUrl: nil))
        var showIntent = PlayAudioIntent()
        showIntent.audioEntity = .show(show)
        showIntent.playbackAttributes = []
        showIntent.warmupAudioQueueResult = nil
        showIntent.queueLocation = nil
        _ = try await showIntent.perform()
        XCTAssertEqual(received, [.playPodcast(feedUrl: "https://feed/atp")])

        received = []
        let episode = SchemaEpisode(snapshot: EpisodeSnapshot(guid: "episode|one",
            podcastUrl: "https://feed/atp", title: "Episode One", podcastTitle: "ATP",
            audioUrl: "https://audio.test/one.mp3", artworkUrl: nil,
            durationSeconds: 120, positionSeconds: 21, isPlayed: false, pubDate: nil), show: show)
        var episodeIntent = PlayAudioIntent()
        episodeIntent.audioEntity = .episode(episode)
        episodeIntent.playbackAttributes = []
        episodeIntent.warmupAudioQueueResult = nil
        episodeIntent.queueLocation = nil
        _ = try await episodeIntent.perform()
        XCTAssertEqual(received, [.playEpisode(feedUrl: "https://feed/atp", guid: "episode|one")])
    }

    @available(iOS 27, macOS 27, *)
    func test_audioSchemaOptions_declineEveryUnsupportedValue() {
        XCTAssertTrue(AudioSchemaOptionPolicy.accepts([], warmup: nil, location: nil))
        let cases: [(name: String, attributes: Set<PlaybackAttributes>,
                     warmup: WarmupAudioQueueResult?, location: QueueInsertionLocation?)] = [
            ("shuffle", [.shuffle], nil, nil),
            ("repeat", [.repeat], nil, nil),
            ("both attributes", [.shuffle, .repeat], nil, nil),
            ("warmup", [], WarmupAudioQueueResult(), nil),
            ("next", [], nil, .next),
            ("tail", [], nil, .tail),
        ]
        for entry in cases {
            XCTAssertFalse(AudioSchemaOptionPolicy.accepts(entry.attributes,
                warmup: entry.warmup, location: entry.location), entry.name)
        }
    }

    @available(iOS 27, macOS 27, *)
    func test_audioSchemaPlay_rejectsUnsupportedOptionsWithoutDispatch() async throws {
        let show = SchemaShow(snapshot: PodcastSnapshot(feedUrl: "https://feed/atp",
            title: "ATP", author: nil, artworkUrl: nil))
        let cases: [(Set<PlaybackAttributes>, WarmupAudioQueueResult?, QueueInsertionLocation?)] = [
            ([.shuffle], nil, nil), ([.repeat], nil, nil),
            ([], WarmupAudioQueueResult(), nil), ([], nil, .next), ([], nil, .tail)
        ]
        for (attributes, warmup, location) in cases {
            received = []
            var intent = PlayAudioIntent()
            intent.audioEntity = .show(show)
            intent.playbackAttributes = attributes
            intent.warmupAudioQueueResult = warmup
            intent.queueLocation = location
            _ = try await intent.perform()
            XCTAssertTrue(received.isEmpty, "Unsupported options must not reach playback")
        }
    }

    // MARK: - Configuration guards

    func test_intentsNeverOpenTheApp() {
        XCTAssertFalse(PlayQueueIntent.openAppWhenRun)
        XCTAssertFalse(PausePodcastIntent.openAppWhenRun)
        XCTAssertFalse(WhatsPlayingIntent.openAppWhenRun)
    }

    // MARK: - Phrase-cap guard (Apple limit: 10 App Shortcuts per app)

    func test_appShortcutsProvider_staysWithinAppleCapOfTen() {
        XCTAssertLessThanOrEqual(YourPodsShortcuts.appShortcuts.count, 10,
            "Apple silently drops phrase registration past 10 App Shortcuts — trim the provider.")
    }
}
