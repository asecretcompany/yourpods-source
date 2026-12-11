import XCTest
import SwiftData
@testable import YourPods

/// An Up Next clip row on the surfaces that are not the Up Next list: the watch, Siri and Shortcuts, the widgets, and
/// the storage limit.
///
/// A clip row is a `QueueItem` whose `id` is the CLIP's id and whose audio is its episode's, so every surface that
/// keys on `id` or `audioUrl` treats it as something it is not: an episode the watch could play, an episode a
/// download is keyed by, an episode a Shortcut can resolve by guid.
///
/// CarPlay's rows are in `CarPlayQueueSignatureTests`, and the menu bar's in `PanelContentTests` of the kit.
@MainActor
final class ClipRowSurfacesTests: XCTestCase {

    private static let clipId = "ultra-moment:m1"
    private static let clipTitle = "The Dodgy Sponsor"

    private func episode(_ id: String, title: String = "An Episode") -> QueueItem {
        QueueItem(id: id, title: title, podcastTitle: "Pod", audioUrl: "https://cdn.example.com/\(id).mp3",
                  artworkUrl: nil, durationSeconds: 3600, positionSeconds: 0,
                  podcastUrl: "https://feed.example.com/rss", pubDate: nil)
    }

    /// A clip of episode `episodeGuid`, which is named `Source Episode`. Nil `episodeGuid` is a web add that omitted it.
    private func clipRow(id: String = ClipRowSurfacesTests.clipId, title: String = ClipRowSurfacesTests.clipTitle,
                         episodeGuid: String? = "source-ep") throws -> QueueItem {
        let clip = try XCTUnwrap(QueueClip(id: id, title: title, startSec: 110, endSec: 420, parts: nil,
                                           episodeGuid: episodeGuid))
        let source = UltraRunSource(episodeGuid: episodeGuid ?? "", podcastUrl: "https://feed.example.com/rss",
                                    audioUrl: "https://cdn.example.com/source-ep.mp3", episodeTitle: "Source Episode",
                                    podcastTitle: "Pod", artworkUrl: nil, durationSeconds: 3600)
        return QueueItem.clipRow(clip, source: source)
    }

    /// An `AudioManager` whose queue persists into a suite of its own, removed at teardown: its `queue` setter
    /// writes synchronously, and `.standard` would keep a clip row in `savedQueue` for every later test.
    private func isolatedAudioManager() throws -> AudioManager {
        let suite = "ClipRowSurfaces.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return AudioManager(queueDefaults: defaults)
    }

    private func source(of relativePath: String) throws -> String {
        let url = SourceScanning.repoRoot(from: #filePath).appendingPathComponent(relativePath)
        return String(SourceScanning.prepared(try String(contentsOf: url, encoding: .utf8)))
    }

    // MARK: - Watch

    func test_theWatchQueuePayload_leavesOutAClipRow() async throws {
        let audio = try isolatedAudioManager()
        try await audio.awaitQueueRestoration()
        audio.currentItem = episode("now")
        audio.replaceQueue([try clipRow(), episode("next"), try clipRow(id: "ultra-topic:t2", title: "Another")])
        let service = WatchService.shared
        let previous = service.audioManager
        service.audioManager = audio
        defer { service.audioManager = previous }

        let ids = service.buildQueuePayload().compactMap { $0["id"] as? String }

        XCTAssertEqual(ids, ["now", "next"], "a clip row is not an episode the watch can play or download")
    }

    // MARK: - Siri

    private var audio: AudioManager!
    private var player: PlayerManager!
    private var settings: SettingsManager!
    private var sleepTimer: SleepTimerManager!

    private func siriHandler(downloadManager: DownloadManager? = nil, settings override: SettingsManager? = nil,
                             podcastManager: PodcastManager? = nil) throws -> SiriIntentHandler {
        audio = try isolatedAudioManager()
        player = PlayerManager(audioManager: audio)
        settings = override ?? SettingsManager()
        sleepTimer = SleepTimerManager()
        return SiriIntentHandler(audio: audio, player: player, settings: settings, sleepTimer: sleepTimer,
                                 podcastManager: podcastManager, downloadManager: downloadManager,
                                 navigationState: nil, chapterCoordinator: nil)
    }

    func test_getQueue_namesAClipRow_byItsKind() async throws {
        let handler = try siriHandler()
        audio.appendToQueue([episode("g1", title: "One"), try clipRow(),
                             try clipRow(id: "ultra-topic:t1", title: "A Topic")])

        let outcome = await handler.handle(.getQueue)

        guard case .episodes(let snaps, _) = outcome else { return XCTFail("expected .episodes, got \(outcome)") }
        XCTAssertEqual(snaps.map(\.title), ["One", "Moment: \(Self.clipTitle)", "Topic: A Topic"])
        XCTAssertEqual(snaps.map(\.guid), ["g1", Self.clipId, "ultra-topic:t1"])
        XCTAssertEqual(snaps.map(\.isClipRow), [false, true, true])
    }

    func test_aClipRowSnapshot_isWithheldFromTheSystem_evenOnAPublicFeed() throws {
        var clip = try clipRow()
        clip.isPrivateFeed = false   // the one input that would publish an episode row
        var plain = episode("g1")
        plain.isPrivateFeed = false

        XCTAssertTrue(EpisodeSnapshot(item: clip).withholdFromSystem)
        XCTAssertFalse(EpisodeSnapshot(item: plain).withholdFromSystem, "the control: the same feed publishes an episode row")
    }

    func test_whatsNext_namesAClipRow_asTheSnapshotDoes() async throws {
        let handler = try siriHandler()
        audio.appendToQueue([try clipRow(), episode("g1")])

        let outcome = await handler.handle(.whatsNext)

        guard case .episode(let snap, let dialog) = outcome else { return XCTFail("expected .episode, got \(outcome)") }
        XCTAssertEqual(snap.guid, Self.clipId)
        XCTAssertEqual(dialog, "Up next is Moment: \(Self.clipTitle) from Pod.")
    }

    /// "Download my queue": one episode row and a clip row of another episode. `fake.started` is what the transport was
    /// asked to fetch, so a request for the clip row would show there and as a record keyed by the clip's id.
    private func downloadQueue(_ rows: [QueueItem]) async throws -> (IntentOutcome, FakeDownloadTransport, DownloadManager) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clip-surfaces-\(UUID().uuidString)",
                                                                                isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let fake = FakeDownloadTransport()
        let dl = DownloadManager(downloadsDirectory: dir, transport: fake)
        try await dl.waitUntilReady()
        await dl.waitForSettledOperations()
        let suite = "clip-surfaces-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let scoped = SettingsManager(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        scoped.autoDownloadNetworkPolicy = .wifiAndCellular
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcasts = PodcastManager(modelContext: container.mainContext)   // the handler holds it weakly
        podcasts.networkMonitor = MockNetworkMonitor(isExpensive: false)
        let handler = try siriHandler(downloadManager: dl, settings: scoped, podcastManager: podcasts)
        audio.appendToQueue(rows)

        let outcome = await handler.handle(.downloadQueue)
        await dl.waitForSettledOperations()
        await dl.waitForRecordWrites()
        return (outcome, fake, dl)
    }

    func test_downloadQueue_buildsNoRequestForAClipRow() async throws {
        let (outcome, fake, dl) = try await downloadQueue([try clipRow(), episode("g1", title: "One")])

        XCTAssertFalse(outcome.isFailure)
        XCTAssertEqual(outcome.spokenDialog, "Downloading 1 episode.")
        XCTAssertEqual(fake.started.map(\.url.absoluteString), ["https://cdn.example.com/g1.mp3"],
                       "only the episode row is fetched")
        XCTAssertNil(dl.record(for: Self.clipId), "a download keyed by the clip's id would be an orphan file")
        XCTAssertNotNil(dl.record(for: "g1"))
    }

    func test_EDGE_downloadQueue_ofOnlyClipRows_startsNothing() async throws {
        let (_, fake, dl) = try await downloadQueue([try clipRow(), try clipRow(id: "ultra-topic:t2", title: "Another")])

        XCTAssertTrue(fake.started.isEmpty)
        XCTAssertNil(dl.record(for: Self.clipId))
        XCTAssertNil(dl.record(for: "ultra-topic:t2"))
    }

    // MARK: - Shortcuts

    func test_episodeEntityQuery_holdsNoClipRow() async throws {
        let clip = EpisodeSnapshot(item: try clipRow())
        let plain = EpisodeSnapshot(item: episode("g1"))
        SiriIntentBridge.shared.handler = { command in
            command == .getQueue ? .episodes([plain, clip], dialog: "") : .failure(message: "unexpected \(command)")
        }
        defer { SiriIntentBridge.shared.handler = nil }

        let suggested = try await EpisodeEntityQuery().suggestedEntities()
        let resolved = try await EpisodeEntityQuery().entities(for: [EpisodeEntity(snapshot: clip).id,
                                                                     EpisodeEntity(snapshot: plain).id])

        XCTAssertEqual(suggested.map(\.guid), ["g1"])
        XCTAssertEqual(resolved.map(\.guid), ["g1"], "a clip's id names no episode, so a Shortcut cannot resolve it")
    }

    // MARK: - Widgets

    func test_theWidgetsUpNextLine_showsTheClipTitle() throws {
        let rows = [episode("g1", title: "One"), try clipRow()]

        let items = PlayerManager.widgetUpNextItems(rows)

        XCTAssertEqual(items.map(\.title), ["One", Self.clipTitle], "not the clip row's episode title")
        XCTAssertEqual(items.map(\.podcastTitle), ["Pod", "Pod"])
        XCTAssertEqual(items.map(\.episodeId), ["g1", Self.clipId], "artwork files are keyed per row")
    }

    func test_theWidgetPushReadsItsUpNextLinesThroughThatSeam() throws {
        let text = try source(of: "YourPods/YourPods/State/PlayerManager.swift")
        let start = try XCTUnwrap(text.range(of: "func pushWidgetUpdate("))
        let body = String(text[start.lowerBound...].prefix(2_000))

        XCTAssertTrue(body.contains("upNextItems: Self.widgetUpNextItems(queueItems)"))
    }

    // MARK: - Wiring: the two sites no pure test reaches

    /// The code of `path` from the first `start` to the first `end` after it, comments and literals blanked, so a pin
    /// reads one function and not the whole file.
    private func region(of path: String, from start: String, to end: String) throws -> String {
        let text = try source(of: path)
        let first = try XCTUnwrap(text.range(of: start), "\(start) is gone from \(path)")
        let last = try XCTUnwrap(text.range(of: end, range: first.upperBound..<text.endIndex),
                                 "\(end) no longer follows \(start) in \(path)")
        return String(text[first.lowerBound..<last.lowerBound])
    }

    func test_theMenuBarsUpNextRows_areBuiltFromTheClipsTitle_andMarkedAsClips() throws {
        let body = try region(of: "YourPods/YourPods/Mac/MacMenuBarLiveSource.swift",
                              from: "func observeQueue", to: "func observeSync")

        XCTAssertTrue(body.contains("title: item.upNextTitle"))
        XCTAssertTrue(body.contains("isClip: item.isClipRow"),
                      "without it the kit compares a clip row by address and hides a clip of the playing episode")
    }

    func test_theMenuBarsNowPlaying_isMarkedAsAClip_whileAPartPlays() throws {
        let path = "YourPods/YourPods/Mac/MacMenuBarLiveSource.swift"
        let observer = try region(of: path, from: "func observePlayback", to: "func observeQueue")
        let projection = try region(of: path, from: "func updatePlaybackState", to: "func observePlayback")

        XCTAssertTrue(observer.contains("Self.updatePlaybackState(&input, player: player, current: current)"))
        XCTAssertTrue(projection.contains("isClip: $0.isUltraRunPart"),
                      "without it the kit compares by address and hides the episode's own row while its clip part plays")
    }

    func test_carPlaysUpNextRows_askForTheClipRowText() throws {
        let body = try region(of: "YourPods/YourPods/Services/CarPlayService.swift",
                              from: "let upNext = audioManager?.queue", to: "CarPlayCopy.upNextSection")

        XCTAssertTrue(body.contains("Self.clipRowText(queueItem)"))
        XCTAssertTrue(body.contains("CPListItem(text: text, detailText: detail)"),
                      "the row must be built from the text clipRowText chose, not from the episode's title")
    }

    // MARK: - A clip-only episode keeps its download

    func test_downloadProtectedEpisodeGuids_holdsTheEpisodeOfEveryClipRow_andNotTheClipId() async throws {
        let audio = try isolatedAudioManager()
        try await audio.awaitQueueRestoration()
        let player = PlayerManager(audioManager: audio)
        audio.currentItem = episode("now")
        audio.replaceQueue([episode("queued"),
                            try clipRow(id: "ultra-moment:m1", episodeGuid: "clip-only-ep"),
                            try clipRow(id: "ultra-topic:t2", episodeGuid: nil)])

        let protected = player.downloadProtectedEpisodeGuids

        XCTAssertEqual(protected, ["now", "queued", "clip-only-ep", "https://cdn.example.com/source-ep.mp3"],
                       "a clip with no episode guid is protected by its audio address, the key Details uses")
        XCTAssertFalse(protected.contains("ultra-moment:m1"))
        XCTAssertFalse(protected.contains("ultra-topic:t2"))
    }

    /// A web clip row can lack `episodeGuid`. The storage limit looks downloads up by their own guid, so the audio address
    /// the row shares with its episode has to be mapped to the download that holds that audio: a row's identity is
    /// (episodeUrl, clip id), and the guid is only an extra match.
    func test_aClipOnlyEpisode_withNoGuid_isProtectedByEpisodeUrl() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clip-protect-\(UUID().uuidString)",
                                                                                isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let downloads = DownloadManager(downloadsDirectory: dir, transport: FakeDownloadTransport())
        try await downloads.waitUntilReady()
        await downloads.waitForSettledOperations()
        func record(_ guid: String, audioUrl: String) -> DownloadRecord {
            DownloadRecord(guid: guid, title: guid, podcastTitle: "Pod", podcastUrl: "https://feed.example.com/rss",
                           audioUrl: audioUrl, artworkUrl: nil, durationSeconds: nil, pubDate: nil, episodeDescription: nil)
        }
        downloads.setRecords([record("dl-source", audioUrl: "https://cdn.example.com/source-ep.mp3"),
                              record("dl-other", audioUrl: "https://cdn.example.com/other.mp3")])
        let audio = try isolatedAudioManager()
        try await audio.awaitQueueRestoration()
        let player = PlayerManager(audioManager: audio)
        player.downloadManager = downloads
        audio.replaceQueue([try clipRow(id: "ultra-moment:m1", episodeGuid: nil)])

        let protected = player.downloadProtectedEpisodeGuids

        XCTAssertTrue(protected.contains("dl-source"), "the download of the row's episode audio is protected")
        XCTAssertFalse(protected.contains("dl-other"), "and another episode's is not")
        XCTAssertEqual(player.queuedEpisodeGuids, [], "the badges are unchanged: a clip row is not its episode")
    }

    func test_queuedEpisodeGuids_stillExcludesTheEpisodeOfAClipRow() async throws {
        let audio = try isolatedAudioManager()
        try await audio.awaitQueueRestoration()
        let player = PlayerManager(audioManager: audio)
        audio.currentItem = episode("now")
        audio.replaceQueue([episode("queued"), try clipRow(episodeGuid: "clip-only-ep")])

        XCTAssertEqual(player.queuedEpisodeGuids, ["now", "queued"],
                       "the in-queue badges and the add/remove toggles: a clip row is not its episode")
    }

    func test_theStorageLimit_readsTheProtectedGuids_notTheBadgeSet() throws {
        let text = try source(of: "YourPods/YourPods/YourPodsApp.swift")
        let start = try XCTUnwrap(text.range(of: "download.storageContext ="))
        let body = String(text[start.lowerBound...].prefix(900))

        XCTAssertTrue(body.contains("player.downloadStorageContext(limitBytes: limit"))
        XCTAssertFalse(body.contains("queuedEpisodeGuids"))
        let player = try source(of: "YourPods/YourPods/State/PlayerManager.swift")
        let factoryStart = try XCTUnwrap(player.range(of: "func downloadStorageContext("))
        let factory = String(player[factoryStart.lowerBound...].prefix(600))
        XCTAssertTrue(factory.contains("queuedGuids: downloadProtectedEpisodeGuids"), "the factory retains clip source protection")
        XCTAssertFalse(factory.contains("queuedEpisodeGuids"))
    }
}
