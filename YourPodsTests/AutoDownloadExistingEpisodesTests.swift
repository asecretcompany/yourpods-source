import XCTest
import SwiftData
@testable import YourPods

/// Integration tests for auto-download of already-present episodes.
///
/// Mirrors `AutoQueueIntegrationTests`: auto-queue has always backfilled the
/// latest existing unplayed episode (`autoQueueExistingEpisodes`), but
/// auto-download historically only fired for episodes a feed refresh discovered
/// as brand-new (`processNewEpisodes` → `newOnly`). That meant enabling
/// "Download New Episodes" for a podcast that already had unplayed episodes —
/// or subscribing — downloaded nothing until the next brand-new episode
/// published. These tests pin the backfill path: `autoDownloadExistingEpisodes`
/// downloads the most-recent unplayed episodes up to the per-podcast limit, and
/// it must actually be wired into `processNewEpisodes`.
@MainActor
final class AutoDownloadExistingEpisodesTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcastManager: PodcastManager!
    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!
    private var downloadManager: DownloadManager!
    private var settingsManager: SettingsManager!
    private var downloadsDirectory: URL!

    private let testProfileId = "test-profile-autodownload-existing"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext

        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")

        podcastManager = PodcastManager(modelContext: context)
        audioManager = AudioManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = podcastManager
        // A temporary directory, so the records the auto-downloads now write stay out of the host's real
        // Documents/Downloads (random GUIDs, accumulating on every run).
        downloadsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("auto-download-\(UUID().uuidString)", isDirectory: true)
        downloadManager = DownloadManager(downloadsDirectory: downloadsDirectory)
        try await downloadManager.waitUntilReady()
        await downloadManager.waitForSettledOperations()   // a request is decided once launch rehydration has finished
        settingsManager = SettingsManager()
    }

    override func tearDown() async throws {
        clearTestDefaults()
        // Drain before deleting: a record write still queued would recreate the directory behind us.
        await downloadManager.waitForRecordWrites()
        await downloadManager.waitForSettledOperations()
        try? FileManager.default.removeItem(at: downloadsDirectory)
        downloadsDirectory = nil
        podcastManager = nil
        audioManager = nil
        playerManager = nil
        downloadManager = nil
        settingsManager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        let keys = [
            "activeProfileId",
            "subscriptionUrls_\(testProfileId)",
            "defaultAutoDownload",
            "defaultAutoQueueMode",
            "autoDownloadNetworkPolicy",
            "savedQueue",
            "savedCurrentItem",
            "savedCurrentPosition"
        ]
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// Inserts a podcast with `episodeCount` episodes (ep-1 newest … ep-N oldest)
    /// and auto-download configured per-podcast. Returns episodes sorted newest-first.
    @discardableResult
    private func insertPodcast(
        url: String,
        title: String = "Test Podcast",
        episodeCount: Int,
        autoDownload: Bool? = true,
        episodeLimit: Int? = nil
    ) -> Podcast {
        let podcast = Podcast(url: url, title: title)
        var settings = PodcastSettings()
        settings.autoDownloadNewEpisodes = autoDownload
        settings.autoDownloadEpisodeLimit = episodeLimit
        podcast.settings = settings
        context.insert(podcast)

        for i in 1...episodeCount {
            let ep = Episode(
                guid: "ep-\(i)-\(url.hashValue)",
                title: "Episode \(i)",
                audioUrl: "https://example.com/ep\(i).mp3",
                pubDate: Date().addingTimeInterval(Double(-i * 86400)),
                durationSeconds: 3600,
                podcast: podcast
            )
            context.insert(ep)
        }

        try! context.save()
        podcastManager.associateWithCurrentProfile(url: url)
        podcastManager.loadSubscriptions()

        return podcast
    }

    private func sortedNewestFirst(_ podcast: Podcast) -> [Episode] {
        podcast.episodes.sorted { ($0.pubDate ?? .distantPast) > ($1.pubDate ?? .distantPast) }
    }

    private var activeGuids: Set<String> {
        Set(downloadManager.activeDownloads.keys)
    }

    // MARK: - Limit behavior

    /// Default limit (3 when unset) downloads only the 3 most-recent unplayed episodes.
    func test_autoDownloadExistingEpisodes_downloadsThreeMostRecent_whenLimitUnset() {
        let podcast = insertPodcast(url: "https://example.com/unset-limit", episodeCount: 5)
        let sorted = sortedNewestFirst(podcast)

        podcastManager.autoDownloadExistingEpisodes(downloadManager: downloadManager, settingsManager: settingsManager)

        XCTAssertEqual(activeGuids, Set(sorted.prefix(3).map(\.guid)),
                       "Unset per-podcast limit should download the 3 most-recent unplayed episodes")
        XCTAssertEqual(Set(downloadManager.records.keys), activeGuids,
                       "Every auto-download writes its record before the transfer starts")
        XCTAssertEqual(downloadManager.record(for: sorted[0].guid)?.title, "Episode 1")
    }

    /// Per-podcast limit caps how many existing episodes download.
    func test_autoDownloadExistingEpisodes_respectsPerPodcastLimit() {
        let podcast = insertPodcast(url: "https://example.com/limit-2", episodeCount: 5, episodeLimit: 2)
        let sorted = sortedNewestFirst(podcast)

        podcastManager.autoDownloadExistingEpisodes(downloadManager: downloadManager, settingsManager: settingsManager)

        XCTAssertEqual(activeGuids, Set(sorted.prefix(2).map(\.guid)),
                       "Per-podcast autoDownloadEpisodeLimit should cap the number of backfilled downloads")
    }

    // MARK: - Enable/disable gating

    /// Disabled per-podcast with global default off → nothing downloads.
    func test_autoDownloadExistingEpisodes_downloadsNothing_whenDisabled() {
        insertPodcast(url: "https://example.com/disabled", episodeCount: 3, autoDownload: false)
        settingsManager.defaultAutoDownload = false

        podcastManager.autoDownloadExistingEpisodes(downloadManager: downloadManager, settingsManager: settingsManager)

        XCTAssertTrue(activeGuids.isEmpty, "Auto-download off should download nothing")
    }

    /// Per-podcast nil falls back to the global default (on) and downloads.
    func test_autoDownloadExistingEpisodes_usesGlobalDefault_whenPerPodcastNil() {
        let podcast = insertPodcast(url: "https://example.com/global-on", episodeCount: 2, autoDownload: nil)
        settingsManager.defaultAutoDownload = true
        let sorted = sortedNewestFirst(podcast)

        podcastManager.autoDownloadExistingEpisodes(downloadManager: downloadManager, settingsManager: settingsManager)

        XCTAssertEqual(activeGuids, Set(sorted.map(\.guid)),
                       "nil per-podcast setting should adopt the global defaultAutoDownload")
    }

    // MARK: - Settings sheet

    /// The sheet must show the state the downloader acts on. An untouched podcast (`nil`) follows
    /// `defaultAutoDownload` (the test above), so its control has to offer and show "Global Setting".
    /// It was a Toggle reading `?? false`: with the global default on, it showed Off while downloading.
    func test_podcastSettingsSheet_showsGlobalSetting_forAnUntouchedPodcast() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/Components/PodcastSettingsSheet.swift"),
                                encoding: .utf8)
        XCTAssertGreaterThan(source.count, 2_000, "PodcastSettingsSheet.swift did not load — this scan is misrooted")

        XCTAssertFalse(source.contains("autoDownloadNewEpisodes ??"),
                       "the sheet must not resolve nil itself — nil means the global setting")
        let binding = try XCTUnwrap(source.range(of: "get: { podcast.effectiveSettings.autoDownloadNewEpisodes }"),
                                    "the control should bind the Bool? as-is")
        let rest = source[binding.upperBound...]
        let control = rest[..<(rest.range(of: "Picker(")?.lowerBound ?? rest.endIndex)]
        XCTAssertTrue(control.contains("Text(\"Global Setting\").tag(Bool?.none)"),
                      "the control needs a Global Setting choice for nil")
    }

    // MARK: - Filtering

    /// Played episodes are skipped; the limit applies to remaining unplayed ones.
    func test_autoDownloadExistingEpisodes_skipsPlayedEpisodes() {
        let podcast = insertPodcast(url: "https://example.com/played", episodeCount: 3, episodeLimit: 3)
        let sorted = sortedNewestFirst(podcast)
        sorted[0].isPlayed = true   // newest already played
        try! context.save()

        podcastManager.autoDownloadExistingEpisodes(downloadManager: downloadManager, settingsManager: settingsManager)

        XCTAssertEqual(activeGuids, Set([sorted[1].guid, sorted[2].guid]),
                       "Played episodes must never be auto-downloaded")
    }

    /// Already-downloaded episodes are not re-downloaded; the next unplayed one is.
    func test_autoDownloadExistingEpisodes_skipsAlreadyDownloaded() {
        let podcast = insertPodcast(url: "https://example.com/already-dl", episodeCount: 3, episodeLimit: 1)
        let sorted = sortedNewestFirst(podcast)
        // Mark the newest as already downloaded on disk.
        downloadManager.downloadedFiles[sorted[0].guid] = URL(fileURLWithPath: "/tmp/already.mp3")

        podcastManager.autoDownloadExistingEpisodes(downloadManager: downloadManager, settingsManager: settingsManager)

        XCTAssertFalse(activeGuids.contains(sorted[0].guid),
                       "An already-downloaded episode must not start a new download")
    }

    // MARK: - Wiring

    /// Regression guard (see AutoQueueIntegrationTests header): the backfill must
    /// actually be invoked by processNewEpisodes, not just exist in isolation.
    func test_processNewEpisodes_triggersExistingEpisodeAutoDownload() async {
        let podcast = insertPodcast(url: "https://example.com/wiring", episodeCount: 2)
        let sorted = sortedNewestFirst(podcast)

        // No brand-new episodes this refresh — only the existing-episode backfill should fire.
        await podcastManager.processNewEpisodes(
            [],
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager
        )

        XCTAssertEqual(activeGuids, Set(sorted.map(\.guid)),
                       "processNewEpisodes must invoke autoDownloadExistingEpisodes so enabling auto-download backfills existing episodes")
    }

    /// The brand-new-episode loop is a second download path, distinct from the back-fill. A limit of 1 sends the back-fill
    /// to the newest episode, so the oldest one only downloads if the new-episode loop does it.
    func test_processNewEpisodes_downloadsAndRecordsTheNewEpisodes() async throws {
        let podcast = insertPodcast(url: "https://example.com/new-loop", episodeCount: 3, episodeLimit: 1)
        let sorted = sortedNewestFirst(podcast)
        let brandNew = try XCTUnwrap(sorted.last)

        await podcastManager.processNewEpisodes(
            [brandNew],
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager
        )

        XCTAssertTrue(activeGuids.contains(brandNew.guid), "a new episode downloads through the new-episode loop")
        XCTAssertEqual(downloadManager.record(for: brandNew.guid)?.title, brandNew.title)
        XCTAssertEqual(downloadManager.record(for: brandNew.guid)?.podcastUrl, "https://example.com/new-loop")
    }

    /// Regression: auto-queue marks the episode it queues as interacted, and the
    /// download candidate filter excludes interacted episodes. The download
    /// back-fill must therefore run before auto-queue, so the newest (most wanted)
    /// episode is downloaded rather than skipped in favor of an older one.
    func test_processNewEpisodes_downloadsNewest_evenWhenAlsoAutoQueued() async {
        let podcast = insertPodcast(url: "https://example.com/queue-and-download", episodeCount: 3, episodeLimit: 1)
        podcast.effectiveSettings.autoQueueMode = .normal
        try! context.save()
        settingsManager.defaultAutoQueueMode = .normal
        let sorted = sortedNewestFirst(podcast)

        await podcastManager.processNewEpisodes(
            [],
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager
        )

        XCTAssertTrue(activeGuids.contains(sorted[0].guid),
                      "Newest episode must download even though auto-queue also queued (and interacted-marked) it")
    }

    // MARK: - Network rule

    /// The back-fill takes its session from `autoDownloadRoute`: Wi-Fi Only queues on the Wi-Fi-only session, even on
    /// cellular, instead of skipping; Cellular Only on Wi-Fi still skips; the rest use any network.
    func test_autoDownloadExistingEpisodes_followsTheNetworkRoute() {
        typealias Case = (policy: AutoDownloadNetworkPolicy, isExpensive: Bool, cellularAllowed: Bool?)   // nil: skipped
        let cases: [Case] = [
            (.wifiOnly, true, false),
            (.wifiOnly, false, false),
            (.cellularOnly, false, nil),
            (.cellularOnly, true, true),
            (.wifiAndCellular, true, true),
        ]
        for (index, testCase) in cases.enumerated() {
            let podcast = insertPodcast(url: "https://example.com/route-\(index)", episodeCount: 1)
            let guid = sortedNewestFirst(podcast)[0].guid
            podcastManager.networkMonitor = MockNetworkMonitor(isExpensive: testCase.isExpensive)
            settingsManager.autoDownloadNetworkPolicy = testCase.policy

            podcastManager.autoDownloadExistingEpisodes(downloadManager: downloadManager, settingsManager: settingsManager)

            let label = "case \(index): \(testCase.policy) expensive=\(testCase.isExpensive)"
            XCTAssertEqual(downloadManager.record(for: guid)?.cellularAllowed, testCase.cellularAllowed, label)
            XCTAssertEqual(downloadManager.activeDownloads[guid]?.session,
                           testCase.cellularAllowed.map { $0 ? DownloadSessionKind.anyNetwork : .wifiOnly }, label)
        }
    }

    /// The new-episode loop is its own call site. A limit of 1 sends the back-fill to the newest episode, so the
    /// oldest one reaches the download manager only through the loop.
    func test_processNewEpisodes_newEpisodeLoop_queuesOnTheWiFiOnlySession_underWiFiOnlyOnCellular() async throws {
        let podcast = insertPodcast(url: "https://example.com/new-loop-route", episodeCount: 3, episodeLimit: 1)
        let brandNew = try XCTUnwrap(sortedNewestFirst(podcast).last)
        podcastManager.networkMonitor = MockNetworkMonitor(isExpensive: true)
        settingsManager.autoDownloadNetworkPolicy = .wifiOnly

        await podcastManager.processNewEpisodes(
            [brandNew],
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager
        )

        XCTAssertEqual(downloadManager.record(for: brandNew.guid)?.cellularAllowed, false,
                       "Wi-Fi Only on cellular queues the new episode for Wi-Fi; it is not skipped")
        XCTAssertEqual(downloadManager.activeDownloads[brandNew.guid]?.session, .wifiOnly)
    }

    // MARK: - Cancellation

    /// Both shared auto-download blocks make room before they decide, and the eviction they start deletes files. A
    /// sync that has been cancelled (backgrounding, BGTask expiry) starts none of that: each block checks before it
    /// asks for the storage limit's inputs. The first run is the control, so a count of zero can't come from a limit
    /// that was never asked for.
    func test_aCancelledSync_doesNotEnforceTheStorageLimit_atEitherCallSite() async throws {
        final class Asked { var count = 0 }
        let asked = Asked()
        downloadManager.storageContext = { _ in asked.count += 1; return nil }

        let live = Task { @MainActor in
            await podcastManager.processNewEpisodes([], playerManager: playerManager, downloadManager: downloadManager,
                                                    settingsManager: settingsManager)
            podcastManager.autoDownloadExistingEpisodes(downloadManager: downloadManager, settingsManager: settingsManager)
        }
        await live.value
        XCTAssertGreaterThanOrEqual(asked.count, 2, "control: an ordinary sync asks at both call sites")

        asked.count = 0
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await podcastManager.processNewEpisodes([], playerManager: playerManager, downloadManager: downloadManager,
                                                    settingsManager: settingsManager)
            podcastManager.autoDownloadExistingEpisodes(downloadManager: downloadManager, settingsManager: settingsManager)
        }
        await cancelled.value
        XCTAssertEqual(asked.count, 0, "a cancelled sync makes no eviction decision")
    }
}
