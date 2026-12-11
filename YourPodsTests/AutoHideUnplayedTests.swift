import XCTest
import SwiftData
@testable import YourPods

// MARK: - Duration-Based Auto-Hide Tests

/// Tests for `PodcastManager.autoHideUnplayedEpisodes()` — the sweep that hides
/// episodes older than N days that remain unplayed.
///
/// Skips: downloaded, in-progress (listenedSeconds > 0), queued or in Up Next, already-hidden, played.
@MainActor
final class AutoHideUnplayedTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcastManager: PodcastManager!
    private var settingsManager: SettingsManager!
    private var testDefaults: UserDefaults!
    /// The sweep reads Up Next from the player, and hides nothing when it cannot.
    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!

    /// The sweep writes the hidden set, the undo log and the pending hide pushes to `UserDefaults.standard`, and the
    /// pending map is keyed by the active profile. Cleared by prefix because the key carries the profile id.
    private func clearStandardDefaults() {
        for key in ["autoHideLog", "hiddenEpisodeGuids", "activeProfileId", "serverProfiles"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        for key in UserDefaults.standard.dictionaryRepresentation().keys
        where key.hasPrefix("pendingHiddenPushes_") || key.hasPrefix("pendingFavoritePushes_") {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    override func setUp() async throws {
        try await super.setUp()
        clearStandardDefaults()
        testDefaults = UserDefaults(suiteName: "AutoHideUnplayedTests")!
        testDefaults.removePersistentDomain(forName: "AutoHideUnplayedTests")

        try makeFreshManager()
        settingsManager = SettingsManager(defaults: testDefaults)
    }

    /// A new in-memory store and manager, so a table test's rows share no hidden set or resident profile.
    private func makeFreshManager() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        podcastManager = PodcastManager(modelContext: context)
        attachPlayer(AudioManager())
    }

    /// A player over `audio`, as the app wires one at launch. `PodcastManager.playerManager` is weak, so the test holds it.
    private func attachPlayer(_ audio: AudioManager) {
        audioManager = audio
        playerManager = PlayerManager(audioManager: audio)
        podcastManager.playerManager = playerManager
    }

    override func tearDown() async throws {
        clearStandardDefaults()
        testDefaults.removePersistentDomain(forName: "AutoHideUnplayedTests")
        podcastManager = nil
        playerManager = nil
        audioManager = nil
        settingsManager = nil
        context = nil
        container = nil
        testDefaults = nil
        try await super.tearDown()
    }

    /// Helper: create a podcast with episodes at specific day offsets.
    private func makePodcast(
        episodeDaysAgo: [Int],
        url: String = "https://example.com/feed",
        now: Date = Date()
    ) -> (Podcast, [Episode]) {
        let podcast = Podcast(url: url, title: "Test Pod")
        var episodes: [Episode] = []
        for (i, days) in episodeDaysAgo.enumerated() {
            let ep = Episode(
                guid: "ep-\(i)",
                title: "Episode \(i)",
                audioUrl: "https://example.com/ep-\(i).mp3",
                pubDate: Calendar.current.date(byAdding: .day, value: -days, to: now),
                durationSeconds: 3600
            )
            ep.podcast = podcast
            episodes.append(ep)
        }
        podcast.episodes = episodes
        context.insert(podcast)
        for ep in episodes { context.insert(ep) }
        podcastManager.subscriptions = [podcast]
        return (podcast, episodes)
    }

    // MARK: - Basic Sweep

    func test_autoHideUnplayed_hidesOldUnplayedEpisodes() async {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30

        // ep-0: 10 days ago (keep), ep-1: 31 days ago (hide), ep-2: 60 days ago (hide)
        let (_, episodes) = makePodcast(episodeDaysAgo: [10, 31, 60])

        let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager)

        XCTAssertEqual(count, 2, "Should hide 2 episodes older than 30 days")
        XCTAssertFalse(podcastManager.episodeActionSync.isHidden(guid: episodes[0].guid),
                       "ep-0 (10 days) should remain visible")
        XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: episodes[1].guid),
                      "ep-1 (31 days) should be hidden")
        XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: episodes[2].guid),
                      "ep-2 (60 days) should be hidden")
    }

    func test_autoHideUnplayed_disabled_doesNothing() async {
        settingsManager.autoHideUnplayedEnabled = false
        settingsManager.autoHideUnplayedDays = 30

        let (_, _) = makePodcast(episodeDaysAgo: [31, 60])

        let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager)

        XCTAssertEqual(count, 0, "Should not hide anything when disabled")
    }

    // MARK: - Skip Conditions

    func test_autoHideUnplayed_skipsPlayedEpisodes() async {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30

        let (_, episodes) = makePodcast(episodeDaysAgo: [31])
        episodes[0].isPlayed = true

        let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager)

        XCTAssertEqual(count, 0, "Should not hide already-played episodes")
    }

    func test_autoHideUnplayed_skipsInProgressEpisodes() async {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30

        let (_, episodes) = makePodcast(episodeDaysAgo: [31])
        episodes[0].listenedSeconds = 120  // Has progress

        let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager)

        XCTAssertEqual(count, 0, "Should not hide in-progress episodes")
    }

    func test_autoHideUnplayed_skipsAlreadyHiddenEpisodes() async {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30

        let (_, episodes) = makePodcast(episodeDaysAgo: [31])
        // Pre-hide the episode
        podcastManager.episodeActionSync.applyHiddenChanges([
            HiddenStateChange(guid: episodes[0].guid, hidden: true)
        ], origin: .serverDelta)

        let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager)

        XCTAssertEqual(count, 0, "Should not re-hide already hidden episodes")
    }

    func test_autoHideUnplayed_skipsEpisodesWithNilPubDate() async {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30

        let (_, episodes) = makePodcast(episodeDaysAgo: [31])
        episodes[0].pubDate = nil

        let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager)

        XCTAssertEqual(count, 0, "Should not hide episodes with nil pubDate")
    }

    // MARK: - Boundary

    func test_autoHideUnplayed_exactBoundaryIsNotHidden() async {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30

        // Use a fixed reference date to avoid sub-second drift
        let now = Date()
        let (_, _) = makePodcast(episodeDaysAgo: [30], now: now)

        let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager, now: now)

        XCTAssertEqual(count, 0, "Episode exactly at boundary should not be hidden")
    }

    func test_autoHideUnplayed_oneDayPastBoundaryIsHidden() async {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30

        let (_, _) = makePodcast(episodeDaysAgo: [31])

        let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager)

        XCTAssertEqual(count, 1, "Episode 1 day past boundary should be hidden")
    }

    // MARK: - Returns Count

    func test_autoHideUnplayed_returnsCorrectCount() async {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 7

        let (_, _) = makePodcast(episodeDaysAgo: [1, 5, 8, 14, 21])

        let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager)

        XCTAssertEqual(count, 3, "Should return count of newly hidden episodes (8, 14, 21 days)")
    }

    // MARK: - Per-Podcast Override Tri-State

    func test_autoHideUnplayed_perPodcastOverride_nil_usesGlobal() async {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30

        // Per-podcast override is nil → should use global 30 days
        let (_, episodes) = makePodcast(episodeDaysAgo: [31])
        // effectiveSettings.autoHideUnplayedDays defaults to nil

        let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager)

        XCTAssertEqual(count, 1, "nil override should use global threshold (30 days)")
        XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: episodes[0].guid))
    }

    func test_autoHideUnplayed_perPodcastOverride_zero_disables() async {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30

        let (podcast, episodes) = makePodcast(episodeDaysAgo: [31])
        // Set per-podcast override to 0 = disabled
        podcast.effectiveSettings.autoHideUnplayedDays = 0

        let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager)

        XCTAssertEqual(count, 0, "Override of 0 should disable auto-hide for this podcast")
        XCTAssertFalse(podcastManager.episodeActionSync.isHidden(guid: episodes[0].guid))
    }

    func test_autoHideUnplayed_perPodcastOverride_customDays() async {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30

        // Episode is 10 days old — would survive global 30-day threshold
        let (podcast, episodes) = makePodcast(episodeDaysAgo: [10])
        // Set per-podcast override to 7 days → should hide
        podcast.effectiveSettings.autoHideUnplayedDays = 7

        let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager)

        XCTAssertEqual(count, 1, "Custom override of 7 days should hide 10-day-old episode")
        XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: episodes[0].guid))
    }

    // MARK: - One rule with the web player (auto-hide behaves the same on iOS and the web)

    /// What a row does to the episodes before the sweep: nothing, or one of the exemptions.
    private enum AutoHideRowSetup {
        case none, played, started, alreadyHidden, interacted, stale, inUpNextByGuid, inUpNextByAddress, playing, clipRowOfEpisode
        case noPlayer, upNextRestoreFailed
    }

    /// A show's own N > 0 applies on its own, even with the device-local global switch off; 0 turns the show off; nil
    /// is the device's default (the switch and the global days). An episode is hidden only when dated before now − N
    /// days, not played, not started, not in Up Next and not already hidden, and a sweep that cannot read Up Next hides
    /// nothing. Episodes are 3, 10 and 40 days old; the global days are 30, a show's own N is 7. Each exemption row
    /// exempts the 40-day episode and keeps the 10-day one as a control that is still hidden.
    func test_autoHide_sharedRule_globalSwitchTimesShowOverride_andEachExemption() async throws {
        typealias Row = (name: String, globalOn: Bool, override: Int?, setup: AutoHideRowSetup, hidden: Set<Int>)
        let rows: [Row] = [
            ("switch on, show nil: the global 30 days", true, nil, .none, [2]),
            ("switch on, show 0: off for this show", true, 0, .none, []),
            ("switch on, show 7: its own 7 days", true, 7, .none, [1, 2]),
            ("switch off, show nil: nothing", false, nil, .none, []),
            ("switch off, show 0: nothing", false, 0, .none, []),
            ("switch off, show 7: its own 7 days, on its own", false, 7, .none, [1, 2]),
            ("switch on, show -3: off, as the web treats days <= 0", true, -3, .none, []),
            ("switch off, show -3: off", false, -3, .none, []),
            // Exemptions, each with the switch off and the show's own N, so the per-show path is the one exercised.
            ("played is never hidden", false, 7, .played, [1]),
            ("started (a saved position) is never hidden", false, 7, .started, [1]),
            ("already hidden is not hidden again", false, 7, .alreadyHidden, [1]),
            ("interacted (iOS exempts more than the shared rule) is never hidden", false, 7, .interacted, [1]),
            ("stale (gone from the feed; iOS exempts more) is never hidden", false, 7, .stale, [1]),
            ("in Up Next (a pulled row, never marked interacted) is never hidden", false, 7, .inUpNextByGuid, [1]),
            ("in Up Next by audio address only is never hidden", false, 7, .inUpNextByAddress, [1]),
            ("in Up Next, global path", true, nil, .inUpNextByGuid, []),
            ("the playing episode is never hidden", false, 7, .playing, [1]),
            ("an Up Next clip row's episode is never hidden, matched by its episode guid", false, 7, .clipRowOfEpisode, [1]),
            ("no player: Up Next cannot be read, so nothing is hidden", false, 7, .noPlayer, []),
            ("Up Next failed to restore, so nothing is hidden", false, 7, .upNextRestoreFailed, []),
        ]
        for row in rows {
            clearStandardDefaults()
            try makeFreshManager()
            testDefaults.removePersistentDomain(forName: "AutoHideUnplayedTests")
            settingsManager = SettingsManager(defaults: testDefaults)
            settingsManager.autoHideUnplayedEnabled = row.globalOn
            settingsManager.autoHideUnplayedDays = 30
            let now = Date()
            let (podcast, episodes) = makePodcast(episodeDaysAgo: [3, 10, 40], now: now)
            podcast.effectiveSettings.autoHideUnplayedDays = row.override
            let exempt = episodes[2]
            switch row.setup {
            case .none: break
            case .played: exempt.isPlayed = true
            case .started: exempt.listenedSeconds = 120
            case .interacted: exempt.isInteracted = true
            case .stale: exempt.isStale = true
            case .alreadyHidden:
                podcastManager.episodeActionSync.applyHiddenChanges([HiddenStateChange(guid: exempt.guid, hidden: true)],
                                                                    origin: .serverDelta)
            case .inUpNextByGuid, .inUpNextByAddress:
                // A row adopted from the server's queue: `replaceQueue` is the Pro pull's path, and it never marks the
                // episode interacted, so `isInteracted` cannot stand in for "in Up Next".
                try await audioManager.awaitQueueRestoration()
                let id = row.setup == .inUpNextByGuid ? exempt.guid : (exempt.audioUrl ?? "")
                audioManager.replaceQueue([QueueItem(id: id, title: exempt.title, podcastTitle: podcast.title,
                                                     audioUrl: exempt.audioUrl ?? "", artworkUrl: nil, durationSeconds: 3600,
                                                     podcastUrl: podcast.url, pubDate: exempt.pubDate)])
                XCTAssertFalse(exempt.isInteracted, "[\(row.name)] precondition: the queued episode is not marked interacted")
                XCTAssertEqual(playerManager.queue.count, 1, "[\(row.name)] precondition: the row is in Up Next")
            case .playing:
                try await audioManager.awaitQueueRestoration()
                audioManager.currentItem = QueueItem(id: exempt.guid, title: exempt.title, podcastTitle: podcast.title,
                                                     audioUrl: exempt.audioUrl ?? "", artworkUrl: nil, durationSeconds: 3600,
                                                     podcastUrl: podcast.url, pubDate: exempt.pubDate)
                XCTAssertTrue(playerManager.queue.isEmpty, "[\(row.name)] precondition: only playing, not in the upcoming queue")
            case .clipRowOfEpisode:
                // The row's id is the clip's and its address is not the episode's (a stripped tracking prefix), so only
                // the clip's episode guid ties it to the episode.
                try await audioManager.awaitQueueRestoration()
                let clip = try XCTUnwrap(QueueClip(id: "ultra-moment:auto-hide", title: "A moment", startSec: 10, endSec: 70,
                                                   parts: nil, episodeGuid: exempt.guid))
                var clipRow = QueueItem(id: clip.id, title: clip.title, podcastTitle: podcast.title,
                                        audioUrl: "https://cdn.example.com/stripped-ep-2.mp3", artworkUrl: nil, durationSeconds: 3600,
                                        podcastUrl: podcast.url, pubDate: exempt.pubDate)
                clipRow.queueClip = clip
                audioManager.replaceQueue([clipRow])
                XCTAssertEqual(playerManager.queue.first?.isClipRow, true, "[\(row.name)] precondition: a clip row is in Up Next")
            case .noPlayer:
                podcastManager.playerManager = nil
            case .upNextRestoreFailed:
                attachPlayer(AudioManager(queueSnapshotStore: QueueSnapshotStore(
                    fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("auto-hide-\(UUID().uuidString)/queue-v1.json"),
                    beforeLoad: { throw CocoaError(.fileReadCorruptFile) })))
            }
            // An already-hidden episode stays hidden; it is just not counted as newly hidden.
            let expectedHidden = row.setup == .alreadyHidden ? row.hidden.union([2]) : row.hidden

            let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager, now: now)

            XCTAssertEqual(count, row.hidden.count, "[\(row.name)] newly hidden count")
            for (index, episode) in episodes.enumerated() {
                XCTAssertEqual(podcastManager.episodeActionSync.isHidden(guid: episode.guid), expectedHidden.contains(index),
                               "[\(row.name)] the \([3, 10, 40][index])-day-old episode")
            }
        }
    }

    // MARK: - The foreground sweep and the queue pull

    /// The foreground sweep runs before that foreground's sync has pulled Up Next, so on a profile whose sync pulls a
    /// queue (a YourPods profile) an episode just queued on the web would still look unqueued. That profile leaves the
    /// sweep to the end of its sync, which runs after the pull; every other profile sweeps on foreground as before.
    func test_foregroundSweep_leavesAYourPodsProfileToTheEndOfSync_andSweepsEverywhereElse() async throws {
        let rows: [(name: String, type: ProfileType?, isVault: Bool, sweeps: Bool)] = [
            ("no profile", nil, false, true), ("Vault", .gpodder, true, true), ("gPodder", .gpodder, false, true),
            ("gpodder.net", .gpodderNet, false, true), ("YourPods", .yourpodsPro, false, false),
        ]
        for row in rows {
            clearStandardDefaults()
            try makeFreshManager()
            let (_, episodes) = makePodcast(episodeDaysAgo: [31])
            settingsManager.autoHideUnplayedEnabled = true
            settingsManager.autoHideUnplayedDays = 30
            _ = try useProfile(row.type, isVault: row.isVault)

            let count = await podcastManager.autoHideOnForeground(settingsManager: settingsManager)

            XCTAssertEqual(count, row.sweeps ? 1 : 0, "[\(row.name)] foreground hides")
            XCTAssertEqual(podcastManager.episodeActionSync.isHidden(guid: episodes[0].guid), row.sweeps, row.name)
        }
    }

    // MARK: - Additional Skip Conditions

    func test_autoHideUnplayed_skipsQueuedEpisodes() async {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30

        let (_, episodes) = makePodcast(episodeDaysAgo: [31])
        episodes[0].isInteracted = true  // Queued/interacted

        let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager)

        XCTAssertEqual(count, 0, "Should not hide queued (isInteracted) episodes")
    }

    func test_autoHideUnplayed_skipsDownloadedEpisodes() async {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30

        let (_, episodes) = makePodcast(episodeDaysAgo: [31])

        // Create a mock DownloadManager with the episode marked as downloaded
        let dm = DownloadManager()
        dm.downloadedFiles[episodes[0].guid] = URL(string: "file:///test.mp3")!

        let count = await podcastManager.autoHideUnplayedEpisodes(
            settingsManager: settingsManager,
            downloadManager: dm
        )

        XCTAssertEqual(count, 0, "Should not hide downloaded episodes")
    }

    // MARK: - Progress Callback

    func test_autoHideUnplayed_progressCallbackFires() async {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30

        let (_, _) = makePodcast(episodeDaysAgo: [31])

        var callbackInvocations: [(String, Int, Int)] = []
        _ = await podcastManager.autoHideUnplayedEpisodes(
            settingsManager: settingsManager,
            progressCallback: { title, index, total in
                callbackInvocations.append((title, index, total))
            }
        )

        XCTAssertEqual(callbackInvocations.count, 1, "Callback should fire once per podcast")
        XCTAssertEqual(callbackInvocations[0].0, "Test Pod", "Title should match podcast")
        XCTAssertEqual(callbackInvocations[0].1, 0, "Index should be 0 for first podcast")
        XCTAssertEqual(callbackInvocations[0].2, 1, "Total should be 1 podcast")
    }

    // MARK: - Pacing Verification

    func test_autoHideUnplayed_pacingWhenCallbackProvided() async {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30

        let podcast1 = Podcast(url: "https://example.com/feed1", title: "Pod 1")
        let podcast2 = Podcast(url: "https://example.com/feed2", title: "Pod 2")
        podcastManager.subscriptions = [podcast1, podcast2]

        let start = Date()
        _ = await podcastManager.autoHideUnplayedEpisodes(
            settingsManager: settingsManager,
            progressCallback: { _, _, _ in }
        )
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertGreaterThanOrEqual(elapsed, 0.04, "Should have a paced delay when progressCallback is provided")
    }

    // MARK: - Before the download manager has found the downloads

    /// `isDownloaded` is false for everything until launch repair finishes, and a hide is pushed to the server and
    /// to the listener's other devices. The sweep waits for the manager instead of hiding what is on disk.
    func test_autoHideUnplayed_waitsForTheDownloadManager_soADownloadedEpisodeIsNotHidden() async throws {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30
        let (_, episodes) = makePodcast(episodeDaysAgo: [31, 60])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("auto-hide-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // ep-0 (31 days old) is on disk, found only by launch repair.
        let audio = directory.appendingPathComponent("ep-0.mp3")
        try Data(repeating: 0x41, count: 12_000).write(to: audio)
        try JSONEncoder().encode([episodes[0].guid: audio.lastPathComponent]).write(to: directory.appendingPathComponent("_manifest.json"))
        let downloads = DownloadManager(downloadsDirectory: directory, transport: FakeDownloadTransport())
        XCTAssertFalse(downloads.isReady, "precondition: launch repair has not found the download")

        let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager, downloadManager: downloads)

        XCTAssertTrue(downloads.isReady, "the sweep waited for the manager")
        XCTAssertFalse(podcastManager.episodeActionSync.isHidden(guid: episodes[0].guid), "a downloaded episode is never auto-hidden")
        XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: episodes[1].guid), "the sweep still hides what is not downloaded")
        XCTAssertEqual(count, 1)
        await downloads.waitForSettledOperations()
    }

    /// A manager that cannot start does not know which episodes are downloaded, so nothing is hidden: a wrong hide
    /// syncs to every device, and the next foreground sweep tries again.
    func test_autoHideUnplayed_hidesNothing_whenTheDownloadManagerCannotStart() async throws {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30
        let (_, episodes) = makePodcast(episodeDaysAgo: [31])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("auto-hide-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DownloadSourceMetadataStore(directory: directory, fileAccess: AutoHideUnreadableManifest())
        let downloads = DownloadManager(downloadsDirectory: directory, sourceMetadataStore: store, transport: FakeDownloadTransport())
        downloads.initializationRetryDelays = []   // no background retry timers outlive this test

        let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager, downloadManager: downloads)

        XCTAssertFalse(downloads.isReady, "precondition: the manager failed to start")
        XCTAssertEqual(count, 0)
        XCTAssertFalse(podcastManager.episodeActionSync.isHidden(guid: episodes[0].guid))
    }

    // MARK: - Each podcast's own cutoff, and only subscribed podcasts (one fetch, filtered in memory)

    /// The selection is one fetch over every episode that is unplayed, untouched, not stale and unstarted, then a
    /// filter by the owning podcast's cutoff. Two shows with different thresholds must each keep their own.
    func test_autoHide_appliesEachPodcastsOwnCutoff() async {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30
        let (shortLived, shortEpisodes) = makePodcast(episodeDaysAgo: [10], url: "https://example.com/short")
        let (_, globalEpisodes) = makePodcast(episodeDaysAgo: [10], url: "https://example.com/global")
        shortLived.effectiveSettings.autoHideUnplayedDays = 7
        for (index, episode) in (shortEpisodes + globalEpisodes).enumerated() { episode.guid = "cutoff-\(index)" }
        podcastManager.subscriptions = [shortLived, globalEpisodes[0].podcast!]

        let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager)

        XCTAssertEqual(count, 1, "only the 7-day show's 10-day-old episode is past its cutoff")
        XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: shortEpisodes[0].guid))
        XCTAssertFalse(podcastManager.episodeActionSync.isHidden(guid: globalEpisodes[0].guid),
                       "the other show falls back to the 30-day global threshold")
    }

    /// The fetch reaches the whole table, so a show the user is not subscribed to (its rows can outlive the
    /// subscription) must be left out by the filter, as it was when the sweep walked `subscriptions`.
    func test_autoHide_ignoresEpisodesOfAPodcastThatIsNotSubscribed() async {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30
        let (_, subscribed) = makePodcast(episodeDaysAgo: [31], url: "https://example.com/subscribed")
        let (other, notSubscribed) = makePodcast(episodeDaysAgo: [31], url: "https://example.com/other")
        subscribed[0].guid = "subscribed-ep"
        notSubscribed[0].guid = "other-ep"
        podcastManager.subscriptions = [subscribed[0].podcast!]
        XCTAssertFalse(podcastManager.subscriptions.contains(where: { $0 === other }), "precondition")

        let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager)

        XCTAssertEqual(count, 1)
        XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: "subscribed-ep"))
        XCTAssertFalse(podcastManager.episodeActionSync.isHidden(guid: "other-ep"))
    }

    // MARK: - Cancellation

    /// Every write the sweep makes: the hidden set, the undo log, the pending pushes and the push itself.
    private func assertNothingWritten(_ spy: AutoHideSpyClient, hidden guids: [String],
                                      file: StaticString = #filePath, line: UInt = #line) async {
        for guid in guids {
            XCTAssertFalse(podcastManager.episodeActionSync.isHidden(guid: guid), "\(guid) stays visible", file: file, line: line)
        }
        XCTAssertTrue(podcastManager.loadAutoHideLog().isEmpty, "no undo-log entry", file: file, line: line)
        XCTAssertTrue(podcastManager.episodeActionSync.pendingHiddenGuids().isEmpty, "no pending push", file: file, line: line)
        let batches = await spy.hideBatches
        XCTAssertTrue(batches.isEmpty, "nothing reaches the server", file: file, line: line)
    }

    /// The sweep ends a sync, and a BGTask expiration cancels it: a hide applied after that point is an unprotected
    /// write (0xDEAD10CC class). A cancel that lands after the download manager is ready, here during the
    /// per-podcast progress pacing, must stop the sweep before it writes anything.
    func test_autoHide_skipsWrites_whenCancelled() async throws {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30
        let (_, episodes) = makePodcast(episodeDaysAgo: [31, 60])
        let spy = try useProfile(.yourpodsPro)
        let probe = SweepProbe()

        let sweep = Task { @MainActor in
            await self.podcastManager.autoHideUnplayedEpisodes(
                settingsManager: self.settingsManager,
                progressCallback: { _, _, _ in
                    probe.visited += 1
                    probe.task?.cancel()
                }
            )
        }
        probe.task = sweep
        let count = await sweep.value

        XCTAssertEqual(probe.visited, 1, "precondition: the cancel landed inside the sweep, after its wait")
        XCTAssertEqual(count, 0, "a cancelled sweep reports nothing hidden")
        await assertNothingWritten(spy, hidden: episodes.map(\.guid))
    }

    /// Cancelled before it starts, with no download manager to wait for: the first gate stops it before it visits a
    /// single podcast, so not even the progress callback fires.
    func test_autoHide_doesNotStart_whenAlreadyCancelled() async throws {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30
        let (_, episodes) = makePodcast(episodeDaysAgo: [31])
        let spy = try useProfile(.yourpodsPro)
        let probe = SweepProbe()

        let sweep = Task { @MainActor in
            await self.podcastManager.autoHideUnplayedEpisodes(
                settingsManager: self.settingsManager,
                progressCallback: { _, _, _ in probe.visited += 1 }
            )
        }
        sweep.cancel()
        let count = await sweep.value

        XCTAssertEqual(count, 0)
        XCTAssertEqual(probe.visited, 0, "the first gate stops the sweep before its first podcast")
        await assertNothingWritten(spy, hidden: episodes.map(\.guid))
    }

    /// Characterization, not a fix: `DownloadManager.waitUntilReady()` already throws once its task is cancelled,
    /// so a sweep cancelled before or during that wait has always returned 0 without writing. Pinned so the new
    /// gates after the wait are not mistaken for the only thing that stops it.
    func test_autoHide_skipsWrites_whenCancelledWhileWaitingForTheDownloadManager() async throws {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30
        let (_, episodes) = makePodcast(episodeDaysAgo: [31])
        let spy = try useProfile(.yourpodsPro)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("auto-hide-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let downloads = DownloadManager(downloadsDirectory: directory, transport: FakeDownloadTransport())

        let sweep = Task { @MainActor in
            await self.podcastManager.autoHideUnplayedEpisodes(settingsManager: self.settingsManager, downloadManager: downloads)
        }
        sweep.cancel()
        let count = await sweep.value

        XCTAssertEqual(count, 0)
        await assertNothingWritten(spy, hidden: episodes.map(\.guid))
        await downloads.waitForSettledOperations()
    }

    // MARK: - A hide the server never heard of stays pending

    /// Makes `type` the active profile (`nil`: none) and wires `spy` as its sync client. A Vault profile or no
    /// profile has no client.
    private func useProfile(_ type: ProfileType?, isVault: Bool = false, spy: AutoHideSpyClient = AutoHideSpyClient()) throws -> AutoHideSpyClient {
        if let type {
            let profile = ServerProfile(id: "auto-hide-test", name: "Auto-hide test",
                                        baseUrl: isVault ? nil : "https://sync.example.com", username: "u",
                                        deviceId: "test-device", profileType: type)
            UserDefaults.standard.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
            UserDefaults.standard.set("auto-hide-test", forKey: "activeProfileId")
        }
        podcastManager.settingsManager = SettingsManager()
        // `setSyncClient` forwards to the player, which would start a playback sync against the spy. The sweep only
        // reads the player's Up Next, so the player is kept out of the client wiring.
        podcastManager.playerManager = nil
        defer { podcastManager.playerManager = playerManager }
        if isVault || type == nil {
            podcastManager.setSyncClient(nil, deviceId: "test-device")
        } else {
            podcastManager.setSyncClient(spy, deviceId: "test-device")
        }
        return spy
    }

    /// The push used to be a detached `Task` with a log-only catch: a sweep interrupted by a lost connection hid the
    /// episodes here and nowhere else, and nothing ever retried. On a YourPods profile the hides are now recorded
    /// pending first, so the next sync's drain sends them.
    func test_autoHide_recordsPendingPush_whenServerPushFails() async throws {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30
        let (_, episodes) = makePodcast(episodeDaysAgo: [31, 60, 10])
        let spy = try useProfile(.yourpodsPro)
        await spy.setHideShouldFail(true)

        let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager)

        XCTAssertEqual(count, 2)
        let batches = await spy.hideBatches
        XCTAssertEqual(batches.count, 1, "the push was attempted, inline")
        XCTAssertEqual(podcastManager.episodeActionSync.pendingHiddenGuids(), [episodes[0].guid, episodes[1].guid],
                       "every hidden guid, and only those, waits for the drain")
        let pending = podcastManager.episodeActionSync.pendingHiddenPushes()
        XCTAssertEqual(pending[episodes[0].guid]?.episodeUrl, episodes[0].audioUrl)
        XCTAssertEqual(pending[episodes[0].guid]?.podcastUrl, "https://example.com/feed")
        XCTAssertEqual(pending[episodes[0].guid]?.hidden, true)
        XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: episodes[0].guid), "the local hide stands")
    }

    /// Recorded BEFORE the network attempt (a push that never starts is as durable as one that fails), and cleared
    /// once the server confirms.
    func test_autoHide_clearsPending_whenThePushLands() async throws {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30
        let (_, episodes) = makePodcast(episodeDaysAgo: [31, 60])
        let spy = try useProfile(.yourpodsPro)
        let seenDuringPush = PendingSnapshot()
        await spy.setDuringHide { [weak self] in
            seenDuringPush.guids = self?.podcastManager.episodeActionSync.pendingHiddenGuids() ?? []
        }

        let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager)

        XCTAssertEqual(count, 2)
        XCTAssertEqual(seenDuringPush.guids, Set(episodes.map(\.guid)), "recorded before the request went out")
        let batches = await spy.hideBatches
        XCTAssertEqual(batches.first?.count, 2)
        XCTAssertTrue(podcastManager.episodeActionSync.pendingHiddenGuids().isEmpty, "a confirmed push clears what it recorded")
    }

    /// A cancel that lands after the hides are applied and recorded, but before the request goes out (a BGTask
    /// expiration while the sweep is between its last write and the network), must not start the push: the hides stand
    /// locally and stay pending for the next sync's drain. `onHiddenChanged` fires inside `applyHiddenChanges`, the
    /// last synchronous step before the push guard, so it is the seam that cancels at that point.
    func test_autoHide_leavesTheHidesPending_andSendsNothing_whenCancelledBeforeThePush() async throws {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30
        let (_, episodes) = makePodcast(episodeDaysAgo: [31, 60])
        let spy = try useProfile(.yourpodsPro)
        let probe = SweepProbe()
        podcastManager.episodeActionSync.onHiddenChanged = {
            probe.visited += 1
            probe.task?.cancel()
        }

        let sweep = Task { @MainActor in
            await self.podcastManager.autoHideUnplayedEpisodes(settingsManager: self.settingsManager)
        }
        probe.task = sweep
        let count = await sweep.value

        XCTAssertEqual(probe.visited, 1, "precondition: the cancel landed after the hides were applied")
        XCTAssertEqual(count, 2, "the hides stand: the cancel came after the last write gate")
        for episode in episodes {
            XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: episode.guid), "\(episode.guid) is hidden locally")
        }
        XCTAssertEqual(podcastManager.episodeActionSync.pendingHiddenGuids(), Set(episodes.map(\.guid)),
                       "every hidden guid waits for the next sync's drain")
        let batches = await spy.hideBatches
        XCTAssertEqual(batches.count, 0, "a cancelled sweep starts no request")
    }

    /// Only a YourPods profile's sync drains pending hides. Recorded anywhere else, nothing would ever send or
    /// clear them (`PodcastManager.activeProfileDrainsPendingPushes`).
    func test_autoHide_recordsNothingPending_onVaultAndGPodder() async throws {
        let rows: [(name: String, type: ProfileType?, isVault: Bool)] = [
            ("no profile", nil, false), ("Vault", .gpodder, true), ("gPodder", .gpodder, false), ("gpodder.net", .gpodderNet, false),
        ]
        for row in rows {
            clearStandardDefaults()
            try makeFreshManager()
            let (_, episodes) = makePodcast(episodeDaysAgo: [31])
            settingsManager.autoHideUnplayedEnabled = true
            settingsManager.autoHideUnplayedDays = 30
            let spy = try useProfile(row.type, isVault: row.isVault)
            await spy.setHideShouldFail(true)

            let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager)

            XCTAssertEqual(count, 1, "\(row.name): the local hide happens on every profile")
            XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: episodes[0].guid), row.name)
            XCTAssertTrue(podcastManager.episodeActionSync.pendingHiddenGuids().isEmpty, "\(row.name): nothing drains it, so nothing is recorded")
        }
    }

    /// The server drops an empty address from a batch and answers 400 "no valid episodes" when none is left, so a
    /// pending record of a lone blank would be resent forever. A blank address is never recorded or sent; the
    /// episode is still hidden here.
    func test_autoHide_neverRecordsABlankAudioUrl() async throws {
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30
        let (_, episodes) = makePodcast(episodeDaysAgo: [31, 32, 33, 34])
        episodes[1].audioUrl = ""
        episodes[2].audioUrl = "   \n"
        episodes[3].audioUrl = nil
        let spy = try useProfile(.yourpodsPro)
        await spy.setHideShouldFail(true)

        let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager)

        XCTAssertEqual(count, 4, "all four are hidden locally")
        XCTAssertEqual(podcastManager.episodeActionSync.pendingHiddenGuids(), [episodes[0].guid],
                       "only the episode with an address is recorded")
        let batches = await spy.hideBatches
        XCTAssertEqual(batches.flatMap { $0 }.map(\.episodeUrl), [episodes[0].audioUrl], "and only it is sent")
    }
}

/// A manifest that cannot be read, so the download manager's launch repair fails.
private actor AutoHideUnreadableManifest: TranscriptFileAccess {
    func read(_ url: URL) async throws -> Data? {
        if url.lastPathComponent == "_manifest.json" { throw CocoaError(.fileReadNoPermission) }
        return nil
    }
    func writeAtomically(_ data: Data, to url: URL) async throws {}
    func listJSONFiles(in directory: URL) async throws -> [URL] { [] }
}

/// Lets the progress callback, which runs inside the sweep's own `Task`, cancel that task and count its visits.
@MainActor
private final class SweepProbe {
    var task: Task<Int, Never>?
    var visited = 0
}

/// What the pending map held at the moment a push went out.
@MainActor
private final class PendingSnapshot {
    var guids: Set<String> = []
}

/// Records every `hideEpisodes` batch and can be told to fail it; a hook runs while the request is out.
private actor AutoHideSpyClient: SyncClient {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    private var hideShouldFail = false
    private var duringHide: (@MainActor @Sendable () -> Void)?
    private(set) var hideBatches: [[ProHideEpisodeRequest]] = []

    func setHideShouldFail(_ value: Bool) { hideShouldFail = value }
    func setDuringHide(_ body: (@MainActor @Sendable () -> Void)?) { duringHide = body }

    func hideEpisodes(_ episodes: [ProHideEpisodeRequest]) async throws {
        hideBatches.append(episodes)
        if let duringHide { await duringHide() }
        if hideShouldFail {
            throw NSError(domain: "test", code: 500, userInfo: [NSLocalizedDescriptionKey: "hide failed"])
        }
    }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        QueueSyncResult(items: [], droppedItems: [])
    }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}
