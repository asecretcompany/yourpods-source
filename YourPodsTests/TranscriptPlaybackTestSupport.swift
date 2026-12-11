import XCTest
import SwiftData
import AVFoundation
@testable import YourPods

func transcriptItem(id: String = "shared", feed: String = "https://one.example/feed",
                    audio: String = "https://one.example/original.mp3") -> QueueItem {
    QueueItem(id: id, title: "Current title", podcastTitle: "Current show", audioUrl: audio,
              artworkUrl: nil, durationSeconds: 500, positionSeconds: 17, podcastUrl: feed,
              pubDate: Date(timeIntervalSince1970: 10), podcastAuthor: "Author",
              chaptersUrl: "https://one.example/chapters", transcriptUrl: "https://one.example/transcript",
              transcriptType: "text/vtt", episodeDescription: "Description", chaptersJSON: "[]",
              skipIntroSeconds: 5, skipOutroSeconds: 8, playbackSpeed: 1.3, privacyMode: true,
              fallbackArtworkUrl: nil)
}

struct TranscriptNoopSession: AudioSessionActivating {
    nonisolated func activate() async {}
}

@MainActor
final class TranscriptTestGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var openState = false
    private(set) var arrived = false
    func hold() async {
        arrived = true
        guard !openState else { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() { openState = true; continuation?.resume(); continuation = nil }
}

@MainActor
@discardableResult
func transcriptPoll(_ label: String, _ condition: @MainActor () async -> Bool,
                    file: StaticString = #filePath, line: UInt = #line) async -> Bool {
    let end = Date().addingTimeInterval(5)
    while !(await condition()) {
        if Date() >= end { XCTFail("Timed out: \(label)", file: file, line: line); return false }
        await Task.yield()
    }
    return true
}

actor TranscriptPlaybackSyncSpy: SyncClient {
    private(set) var uncompletedGUIDs: [String] = []
    private(set) var newActionGUIDs: [String] = []
    private var rows: [QueueSyncItem] = []
    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { false }
    var supportsPlaybackReconciliation: Bool { false }
    func setRows(_ rows: [QueueSyncItem]) { self.rows = rows }
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        .init(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
        newActionGUIDs += actions.filter { $0.action == "new" }.map { $0.guid ?? $0.episode }
        return []
    }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { .init(items: items, droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { rows }
    func deleteQueueItem(episodeUrl: String) async throws {}
    func uncompletePlayback(podcastUrl: String, episodeUrl: String, episodeGuid: String?, clientUpdatedAt: Date?) async throws {
        uncompletedGUIDs.append(episodeGuid ?? episodeUrl)
    }
}

@MainActor
final class CanonicalPlaybackFixture {
    let suite = "TranscriptCanonical.\(UUID().uuidString)"
    let profile = "TranscriptCanonical.\(UUID().uuidString)"
    let directory: URL
    let defaults: UserDefaults
    let container: ModelContainer
    let podcast: Podcast
    let episode: Episode
    let barrierEpisode: Episode
    let podcasts: PodcastManager
    let settings: SettingsManager
    let audio: AudioManager
    let player: PlayerManager
    let resolver: PlaybackEpisodeResolver
    let spy = TranscriptPlaybackSyncSpy()
    private var savedDefaults: [String: Any] = [:]
    private let protectedKeys = ["activeProfileId", "pendingPlaylistPositions", "proQueueVersion",
        "hasCompletedInitialQueuePull", "proQueueSyncCompleted", "proQueueServerVerdict",
        "proQueueReadGated", "proSettingsReadGated", "episodeActionMap", "syncConflictCounts",
        PlayerManager.proQueueSyncServerGuidsKey, PlayerManager.proQueueStateAccountKey,
        InstallIdentity.installIdKey, InstallIdentity.deviceFingerprintKey]
    private(set) var actualAssetURLs: [URL] = []
    struct SettingsObservation: Equatable {
        let interacted: Bool
        let played: Bool
        let pendingRelisten: Bool
        let clipStillArmed: Bool
    }
    private(set) var settingsObservations: [SettingsObservation] = []

    init(played: Bool, discoverySuppressionWillCommit: (@Sendable () async -> Void)? = nil) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        for key in protectedKeys {
            savedDefaults[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
        UserDefaults.standard.set(profile, forKey: "activeProfileId")
        settings = SettingsManager(defaults: defaults)
        let binding = ServerProfile(id: profile, name: "Transcript regression",
            baseUrl: "https://transcript-fixture.invalid", username: "listener", profileType: .yourpodsPro)
        defaults.set(try JSONEncoder().encode([binding]), forKey: "serverProfiles")
        settings.activeProfileId = profile
        settings.nextTrackAction = .skipBack
        settings.previousTrackAction = .nextEpisode
        container = try ModelContainer(for: Podcast.self, Episode.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        container.mainContext.autosaveEnabled = false
        podcast = Podcast(url: "https://one.example/feed", title: "Live podcast")
        var options = PodcastSettings()
        options.skipIntroSeconds = 9
        options.skipOutroSeconds = 17
        options.playbackSpeed = 1.5
        options.privacyMode = true
        options.voiceBoost = true
        options.volumeBoost = true
        podcast.settings = options
        episode = Episode(guid: "shared", title: "Live episode", audioUrl: "https://one.example/original.mp3",
                          durationSeconds: 500, podcast: podcast)
        episode.isPlayed = played
        episode.listenedSeconds = played ? 500 : 17
        episode.isInteracted = false
        episode.chaptersJSON = "[]"
        episode.transcriptType = "text/vtt"
        barrierEpisode = Episode(guid: "barrier", title: "Barrier", audioUrl: "https://one.example/barrier.mp3",
                                 durationSeconds: 500, podcast: podcast)
        container.mainContext.insert(podcast)
        container.mainContext.insert(episode)
        container.mainContext.insert(barrierEpisode)
        XCTAssertTrue(container.mainContext.safeSave())
        podcasts = PodcastManager(modelContext: container.mainContext, storeURLProvider: { nil },
            storeHealthCheck: { true }, discoverySuppressionWillCommit: discoverySuppressionWillCommit)
        podcasts.subscriptions = [podcast]
        settings.syncConflictStrategy = .serverWins
        audio = AudioManager(urlResolver: GatedURLResolver(), sessionActivator: TranscriptNoopSession(), queueDefaults: defaults)
        audio.feedCredentialPresenceResolver = { _ in .unknown }
        audio.authHeaderResolver = { _ in nil }
        audio.networkMonitor = MockNetworkMonitor(isConnected: false)
        player = PlayerManager(audioManager: audio)
        player.podcastManager = podcasts
        player.settingsManager = settings
        podcasts.playerManager = player
        podcasts.settingsManager = settings
        player.playbackBaselines = PlaybackBaselineStore(fileURL: directory.appendingPathComponent("baselines.json"))
        resolver = PlaybackEpisodeResolver(container: container)
        let sourcePodcast = podcast
        let client = spy
        let profileID = profile
        let service = EpisodeActionSyncService(modelContext: container.mainContext,
            subscriptionsProvider: { [sourcePodcast] }, syncClientProvider: { client },
            profileIdProvider: { profileID }, deviceIdProvider: { "transcript-fixture" },
            storeHealthCheck: { true }, outboxFileURL: directory.appendingPathComponent("outbox.json"),
            completionOutboxFileURL: directory.appendingPathComponent("completion.json"))
        podcasts.testableReplaceEpisodeActionSync(service)
        // Keep unrelated periodic/player-change bookkeeping out of this canonical-entry fixture.
        audio.onItemChanged = nil
        audio.onItemWillChange = nil
        audio.onEpisodeCompleted = nil
        audio.onPlaybackError = nil
        let wav = directory.appendingPathComponent("silence.wav")
        try Self.waveData().write(to: wav)
        audio.assetFactory = { [weak self] url, _ in
            self?.actualAssetURLs.append(url)
            return AVURLAsset(url: wav)
        }
        audio.onPlaybackRateChanged = { [weak self] _ in
            guard let self else { return }
            self.settingsObservations.append(.init(interacted: self.episode.isInteracted,
                played: self.episode.isPlayed,
                pendingRelisten: self.player.hasPendingRelistenWrite(episodeUrl: self.episode.audioUrl ?? ""),
                clipStillArmed: self.audio.clipState != .none))
        }
    }

    func connect(_ client: any SyncClient) async {
        podcasts.setSyncClient(client, deviceId: "transcript-fixture")
        player.cancelInFlightPlaybackSync()
        await player.playbackSyncTask?.value
    }
    func armExistingClipAndQueue() async {
        var outgoing = transcriptItem(id: "outgoing", audio: "https://one.example/outgoing.mp3")
        outgoing.positionSeconds = 20
        outgoing.skipIntroSeconds = 0
        await audio.playEpisode(outgoing, autoPlay: false, clip: .init(startSec: 0, endSec: 80))
        XCTAssertEqual(audio.currentPosition, 20, accuracy: 0.001,
            "The fixture's displayed position must match the awaited AVPlayer seek")
        audio.replaceQueue([transcriptItem(id: "later", audio: "https://one.example/later.mp3")])
        actualAssetURLs = []
        settingsObservations = []
    }
    func snapshot() async throws -> PlaybackEpisodeSnapshot {
        let value = try await resolver.playbackSnapshot(for: .init(feedURL: podcast.url, guid: episode.guid))
        return try XCTUnwrap(value)
    }
    func drainHandoff() async { await player.testableCanonicalPlaybackTask?.value }
    func drainRelisten() async {
        podcasts.markEpisodeAsUnplayed(podcastUrl: podcast.url, episodeGuid: barrierEpisode.guid)
        _ = await transcriptPoll("barrier action and full relisten") {
            let actions = await self.spy.newActionGUIDs
            let full = await self.spy.uncompletedGUIDs
            return actions.contains("barrier") && full.contains("barrier")
                && !self.player.hasPendingRelistenWrite(episodeUrl: self.episode.audioUrl ?? "")
        }
        await podcasts.episodeActionSync.flushOutbox()
    }
    struct ObservableState: Equatable {
        let item: QueueItem?
        let queue: [QueueItem]
        let position: Double
        let clip: ClipPlaybackState
        let rate: Float
        let interacted: Bool
        let played: Bool
        let voice: Bool
        let volume: Bool
        let asset: URL?
    }
    func captureObservableState() -> ObservableState {
        .init(item: audio.currentItem, queue: audio.queue, position: audio.currentPosition,
              clip: audio.clipState, rate: audio.playbackRate, interacted: episode.isInteracted,
              played: episode.isPlayed, voice: audio.voiceBoostEnabled, volume: audio.volumeBoostEnabled,
              asset: audio.testablePlayerItemUrl)
    }
    func cleanUp() async {
        audio.pause()
        await drainHandoff()
        player.cancelInFlightPlaybackSync()
        await player.playbackSyncTask?.value
        _ = await transcriptPoll("settled relisten") { !self.player.hasPendingRelistenWrite(episodeUrl: self.episode.audioUrl ?? "") }
        audio.onPlaybackRateChanged = nil
        audio.stop()
        podcasts.episodeActionSync.clearActionMapAndConflicts()
        podcasts.clearProfileData(profileId: profile)
        for url in [EpisodeActionSyncService.actionMapFileURL(forProfile: profile),
                    EpisodeActionSyncService.completionOutboxFileURL(forProfile: profile),
                    PlaybackBaselineStore.fileURL(forProfile: profile),
                    PlaybackBaselineStore.sharedStopsFileURL,
                    PlaybackBaselineStore.sharedDismissedFileURL] { try? FileManager.default.removeItem(at: url) }
        for key in protectedKeys { UserDefaults.standard.removeObject(forKey: key) }
        for (key, value) in savedDefaults { UserDefaults.standard.set(value, forKey: key) }
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
    private static func waveData() -> Data {
        // A real 90-second mono PCM asset makes the canonical 42.75s seek deterministic.
        let bytes = 90 * 8_000 * 2
        var data = Data("RIFF".utf8)
        func append32(_ value: UInt32) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        func append16(_ value: UInt16) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        append32(UInt32(36 + bytes)); data.append(Data("WAVEfmt ".utf8)); append32(16)
        append16(1); append16(1); append32(8_000); append32(16_000); append16(2); append16(16)
        data.append(Data("data".utf8)); append32(UInt32(bytes)); data.append(Data(repeating: 0, count: bytes))
        return data
    }
}

@MainActor
func withCanonicalPlaybackFixture(played: Bool, discoverySuppressionWillCommit: (@Sendable () async -> Void)? = nil, _ body: (CanonicalPlaybackFixture) async throws -> Void) async throws {
    let fixture = try CanonicalPlaybackFixture(played: played, discoverySuppressionWillCommit: discoverySuppressionWillCommit)
    do {
        // These scenarios capture an already arranged current/queue state. Direct Play
        // can finish before bootstrap, but the following queue edit must be applied first.
        try await fixture.audio.awaitQueueRestoration()
        await fixture.connect(fixture.spy)
        try await body(fixture)
        await fixture.cleanUp()
    } catch { await fixture.cleanUp(); throw error }
}
