// YourPodsTests/QueueAndDownloadTests.swift
import XCTest
import SwiftData
@testable import YourPods

/// Search and shared Download: Up Next once, then the download.
@MainActor
final class QueueAndDownloadTests: XCTestCase {

    private var tempDir: URL!
    private var downloads: DownloadManager?
    /// Kept alive for the test: a `ModelContext` does not own its container, and `PodcastManager` holds neither.
    private var container: ModelContainer?
    private var podcastManager: PodcastManager?
    private var player: PlayerManager?

    private let feedUrl = "https://s.example/feed"

    override func setUp() async throws {
        try await super.setUp()
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition", "savedPlaybackEventTime"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-queue-dl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        await downloads?.waitForRecordWrites()   // drain before the directory goes
        await downloads?.waitForSettledOperations()
        downloads = nil
        podcastManager = nil
        player = nil
        container = nil
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition", "savedPlaybackEventTime"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    // MARK: - Fixture

    /// A world with a ready download manager, a player, and a recording `requestDownload`.
    private struct World {
        let container: ModelContainer
        let podcastManager: PodcastManager
        let player: PlayerManager
        let downloads: DownloadManager
        let requested: TestBox<[DownloadRequest]>
        let action: DownloadRequestAction

        @MainActor
        func perform(_ item: QueueItem, privacyMode: Bool = true) async throws -> Bool {
            try await QueueAndDownload.perform(item, privacyMode: privacyMode, player: player, podcastManager: podcastManager,
                                     downloadManager: downloads, requestDownload: action)
        }
    }

    private func makeWorld(queueStore: QueueSnapshotStore? = nil) async throws -> World {
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcastManager = PodcastManager(modelContext: container.mainContext)
        let audio = AudioManager(queueSnapshotStore: queueStore)
        if queueStore == nil { try await audio.awaitQueueRestoration() }
        let player = PlayerManager(audioManager: audio)
        // Wired as the app wires it: the enqueue's relisten bookkeeping goes through the player (audit 11.11).
        player.podcastManager = podcastManager
        let dm = DownloadManager(downloadsDirectory: tempDir, transport: FakeDownloadTransport())
        self.container = container
        self.podcastManager = podcastManager
        self.player = player
        downloads = dm
        try await dm.waitUntilReady()
        await dm.waitForSettledOperations()
        let requested = TestBox<[DownloadRequest]>([])
        return World(container: container, podcastManager: podcastManager, player: player, downloads: dm,
                     requested: requested,
                     action: DownloadRequestAction { request, _ in requested.value.append(request) })
    }

    private func searchedItem(_ id: String = "s1", feed: String? = nil) -> QueueItem {
        QueueItem(id: id, title: "Searched", podcastTitle: "Not Followed",
                  audioUrl: "https://s.example/\(id).mp3", artworkUrl: nil, durationSeconds: nil,
                  podcastUrl: feed ?? feedUrl, pubDate: nil)
    }

    func test_parkedRestoreDoesNotRelistenOrReportAnExistingEpisodeAsNew() async throws {
        let item = searchedItem()
        let file = tempDir.appendingPathComponent("queue-v1.json")
        let snapshot = QueueSnapshot(revision: 1, queue: [item], currentItem: nil, position: 0,
                                     playbackEventTime: .distantPast, heardSinceStart: 0, leftByNext: [])
        _ = try await QueueSnapshotStore(fileURL: file).write(snapshot)
        let gate = SnapshotTestGate()
        let parked = expectation(description: "queue read parked")
        let store = QueueSnapshotStore(fileURL: file, beforeLoad: { parked.fulfill(); await gate.park() })
        let world = try await makeWorld(queueStore: store)
        let podcast = Podcast(url: feedUrl, title: "Followed")
        world.container.mainContext.insert(podcast)
        let episode = Episode(guid: item.id, title: item.title, audioUrl: item.audioUrl,
                              pubDate: Date(), durationSeconds: 600, podcast: podcast)
        world.container.mainContext.insert(episode)
        episode.markPlayedIfNeeded()
        world.podcastManager.subscriptions = [podcast]
        world.podcastManager.setSyncClient(UpNextPruneSpyClient(), deviceId: "test-device")
        await fulfillment(of: [parked], timeout: 2)
        let invoked = expectation(description: "download command entered")
        var outcome: Bool?
        let operation = Task { @MainActor in
            invoked.fulfill()
            let result = try await world.perform(item)
            outcome = result
            return result
        }
        await fulfillment(of: [invoked], timeout: 2)
        XCTAssertNil(outcome, "the command must wait before deciding whether the episode was already queued")
        XCTAssertTrue(world.requested.value.isEmpty)
        XCTAssertTrue(episode.isPlayed)
        await gate.release()
        let added = try await operation.value
        XCTAssertFalse(added)
        XCTAssertTrue(episode.isPlayed, "an existing restored row is not a new relisten")
        XCTAssertNil(world.podcastManager.getLatestAction(for: item.id))
        XCTAssertEqual(world.player.queue.map(\.id), [item.id])
        XCTAssertEqual(world.requested.value.map(\.guid), [item.id])
    }

    func test_failedRestoreRequestsNoDownloadAndReportsNoSuccessfulQueueAdd() async throws {
        let file = tempDir.appendingPathComponent("failed-queue.json")
        let corrupt = Data("broken queue".utf8)
        try corrupt.write(to: file)
        let world = try await makeWorld(queueStore: QueueSnapshotStore(fileURL: file))
        do { try await world.player.audioManager.awaitQueueRestoration(); XCTFail("restore must fail") } catch {}
        do {
            _ = try await world.perform(searchedItem())
            XCTFail("queue/download must propagate restore failure")
        } catch {}
        XCTAssertTrue(world.requested.value.isEmpty)
        XCTAssertTrue(world.player.queue.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), corrupt)
    }

    // MARK: - Queue once, request a download

    func test_perform_queuesOnce_andRequestsADownloadWithARecord() async throws {
        let world = try await makeWorld()
        let item = searchedItem()

        let first = try await world.perform(item)
        let second = try await world.perform(item)

        XCTAssertTrue(first)
        XCTAssertFalse(second, "an episode already in Up Next isn't added twice")
        XCTAssertEqual(world.player.queue.filter { $0.id == "s1" }.count, 1)
        XCTAssertEqual(world.requested.value.map(\.guid), ["s1", "s1"])
        XCTAssertEqual(world.requested.value.first?.record.title, "Searched")
        XCTAssertEqual(world.requested.value.first?.privacyMode, true, "a show that isn't followed takes the global P3 setting")
    }

    /// Pins the `isDownloaded` guard: delete it and an episode already on disk is requested again.
    func test_perform_whenTheEpisodeIsAlreadyDownloaded_stillQueuesItOnce_andRequestsNothing() async throws {
        let world = try await makeWorld()
        world.downloads.downloadedFiles["s1"] = tempDir.appendingPathComponent("s1.mp3")
        let item = searchedItem()

        let first = try await world.perform(item)
        let second = try await world.perform(item)

        XCTAssertTrue(first, "a downloaded episode is still added to Up Next")
        XCTAssertFalse(second)
        XCTAssertEqual(world.player.queue.filter { $0.id == "s1" }.count, 1)
        XCTAssertEqual(world.requested.value.map(\.guid), [], "nothing to download: the file is already on disk")
    }

    // MARK: - Privacy: the show's own setting, then the global one

    private enum Show {
        case notFollowed
        case followed(privacyOverride: Bool?)
    }

    /// Same order as `DownloadRequest.make`: the followed show's own `privacyMode`, then the global P3 setting.
    /// A show opened from search or a shared link can be one the user follows.
    func test_perform_privacyMode_isTheFollowedShowsOwnSettingThenTheGlobalOne() async throws {
        let world = try await makeWorld()
        // Always followed, always overriding to false: it must never leak onto another feed's episode.
        let other = Podcast(url: "https://other.example/feed", title: "Other")
        var otherSettings = PodcastSettings()
        otherSettings.privacyMode = false
        other.settings = otherSettings
        world.container.mainContext.insert(other)

        let rows: [(label: String, show: Show, global: Bool, expected: Bool)] = [
            ("override off beats global on", .followed(privacyOverride: false), true, false),
            ("override on beats global off", .followed(privacyOverride: true), false, true),
            ("no override follows global on", .followed(privacyOverride: nil), true, true),
            ("no override follows global off", .followed(privacyOverride: nil), false, false),
            ("not followed takes global on", .notFollowed, true, true),
            ("not followed takes global off", .notFollowed, false, false),
        ]
        for (index, row) in rows.enumerated() {
            let feed = "https://row\(index).example/feed"
            var subscribed = [other]
            if case .followed(let override) = row.show {
                let podcast = Podcast(url: feed, title: "Row \(index)")
                if let override {
                    var settings = PodcastSettings()
                    settings.privacyMode = override
                    podcast.settings = settings
                }
                world.container.mainContext.insert(podcast)
                subscribed.append(podcast)
            }
            world.podcastManager.subscriptions = subscribed
            let item = searchedItem("row\(index)", feed: feed)

            _ = try await world.perform(item, privacyMode: row.global)

            XCTAssertEqual(world.requested.value.last?.guid, "row\(index)", "[\(row.label)] a request was made")
            XCTAssertEqual(world.requested.value.last?.privacyMode, row.expected, "[\(row.label)]")
        }
    }

    // MARK: - Relisten (gPodder)

    /// The copy that lands in Up Next resolves P3 too, not only the download request.
    func test_perform_queuesTheItemWithP3Resolved() async throws {
        let world = try await makeWorld()
        let suite = "QueueAndDownloadTests.p3.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.p3Enabled = true
        world.player.settingsManager = settings
        let item = QueueItem(id: "p3", title: "P3", podcastTitle: "S",
                             audioUrl: "https://dts.podtrac.com/redirect.mp3/s.example/p3.mp3",
                             artworkUrl: nil, durationSeconds: 60, podcastUrl: feedUrl, pubDate: nil)
        let added = try await world.perform(item, privacyMode: true)
        XCTAssertTrue(added)
        XCTAssertEqual(world.player.audioManager.queue.last?.privacyMode, true, "the queued copy streams through P3 too")
    }

    /// A played, followed episode added from search or a shared link is a relisten, which the next gPodder sync
    /// would prune unless the marker is recorded. Pins the `recordQueueRelistenIfPlayed` call and that it runs
    /// only when this call is what added the episode.
    func test_perform_recordsARelisten_forAPlayedFollowedEpisode_onlyWhenItAddsIt() async throws {
        let world = try await makeWorld()
        UserDefaults.standard.removeObject(forKey: "episodeActionMap")
        defer { UserDefaults.standard.removeObject(forKey: "episodeActionMap") }
        world.podcastManager.setSyncClient(UpNextPruneSpyClient(), deviceId: "test-device")
        let context = world.container.mainContext
        let podcast = Podcast(url: feedUrl, title: "Followed")
        context.insert(podcast)
        for guid in ["fresh", "queued"] {
            let episode = Episode(guid: guid, title: "Episode \(guid)", audioUrl: "https://s.example/\(guid).mp3",
                                  pubDate: Date(), durationSeconds: 3600, podcast: podcast)
            context.insert(episode)
            episode.markPlayedIfNeeded()
        }
        try context.save()
        world.podcastManager.subscriptions = [podcast]
        func item(_ guid: String) throws -> QueueItem {
            let descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })
            return try XCTUnwrap(QueueItem.from(episode: try XCTUnwrap(context.fetch(descriptor).first)))
        }
        func isPlayed(_ guid: String) throws -> Bool {
            let descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })
            return try XCTUnwrap(context.fetch(descriptor).first).isPlayed
        }
        // "queued" is already in Up Next before the Download tap.
        world.player.audioManager.appendToQueue([try item("queued")])

        let freshAdded = try await world.perform(try item("fresh"))
        XCTAssertTrue(freshAdded)
        let queuedAdded = try await world.perform(try item("queued"))
        XCTAssertFalse(queuedAdded, "precondition: already queued, so this call adds nothing")

        let marker = world.podcastManager.getLatestAction(for: "fresh")
        XCTAssertEqual(marker?.action, "play", "the relisten marker is a play at 0")
        XCTAssertEqual(marker?.position, 0)
        XCTAssertFalse(try isPlayed("fresh"), "a relisten is unplayed again")
        XCTAssertNil(world.podcastManager.getLatestAction(for: "queued"), "an add that added nothing records nothing")
        XCTAssertTrue(try isPlayed("queued"))
    }

    func test_bothSheetsOfferDownload() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Views")
        for file in ["PodcastSearchView.swift", "SharedEpisodePreviewSheet.swift"] {
            // Comments blanked: both files' doc comments are long.
            let source = String(SourceScanning.masked(try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)))
            XCTAssertTrue(source.contains("QueueAndDownload.perform("), "\(file) must offer Download")
        }
    }

    /// VoiceOver finds the same control in every state: it is named "Download Episode" and its state is the value
    /// ("Downloaded", "Downloading", or none), as on the shared-episode sheet's button. Before, the search preview's
    /// control swapped its name per state (a checkmark called "Downloaded", a spinner called "Downloading"), so the
    /// control a user had just activated stopped existing under that name.
    func test_searchPreviewDownloadButton_exposesItsStateAsAValue() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Views/PodcastSearchView.swift")
        let chars = SourceScanning.masked(try String(contentsOf: url, encoding: .utf8), keepStrings: true)
        let declaration = try XCTUnwrap(SourceScanning.indices(of: "struct PreviewDownloadButton", in: chars).first)
        let open = try XCTUnwrap(chars[declaration...].firstIndex(of: "{"))
        let close = try XCTUnwrap(SourceScanning.matching(chars, open: open))
        let body = String(chars[open...close])
        XCTAssertEqual(SourceScanning.indices(of: #".accessibilityLabel("Download Episode")"#, in: Array(body)).count, 3,
                       "the same name in each of the three states (checkmark, spinner, button)")
        XCTAssertFalse(body.contains(#".accessibilityLabel("Downloaded")"#), "the state is the value, not the name")
        XCTAssertFalse(body.contains(#".accessibilityLabel("Downloading")"#), "the state is the value, not the name")
        XCTAssertTrue(body.contains(#".accessibilityValue(isDownloaded ? "Downloaded" : (isBusy ? "Downloading" : ""))"#),
                      "the same value the shared-episode sheet's button carries")
    }

    /// An @Environment read sees the environment ABOVE the view that declares it. Each sheet installs
    /// `.downloadNetworkPrompt()` in its own body, so its Download controls are children that read
    /// `requestDownload` themselves. A read in the sheet struct would get the presenter's action, and the
    /// cellular question would open behind the sheet.
    func test_theSheetsDownloadControls_readRequestDownloadBelowTheirPrompt() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Views")
        let rows: [(file: String, children: [String])] = [
            ("PodcastSearchView.swift", ["struct PreviewDownloadButton", "struct PreviewDownloadMenuItem"]),
            ("SharedEpisodePreviewSheet.swift", ["struct SharedDownloadButton"]),
        ]
        for (file, children) in rows {
            let chars = SourceScanning.masked(try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8))
            let reads = SourceScanning.indices(of: #"@Environment(\.requestDownload)"#, in: chars)
            XCTAssertEqual(reads.count, children.count, "\(file): one read per Download control, none in a sheet struct")
            for child in children {
                let declaration = try XCTUnwrap(SourceScanning.indices(of: child, in: chars).first, "\(file): \(child)")
                let open = try XCTUnwrap(chars[declaration...].firstIndex(of: "{"))
                let close = try XCTUnwrap(SourceScanning.matching(chars, open: open))
                XCTAssertEqual(reads.filter { (open..<close).contains($0) }.count, 1,
                               "\(file): \(child) must read requestDownload itself")
            }
        }
    }
}
