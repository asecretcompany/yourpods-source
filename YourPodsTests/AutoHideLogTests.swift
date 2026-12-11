import XCTest
import SwiftData
@testable import YourPods

// MARK: - Auto-Hide Log Tests

/// Tests for the auto-hide log infrastructure:
/// - `recordAutoHideLog` records episodes keyed by podcast URL
/// - `undoAutoHide` restores all guids for a podcast
/// - 30-day expiry prunes old entries
@MainActor
final class AutoHideLogTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcastManager: PodcastManager!
    private var testDefaults: UserDefaults!
    /// The sweep reads Up Next from the player and hides nothing without one; `playerManager` is weak, so held here.
    private var playerManager: PlayerManager!

    override func setUp() async throws {
        try await super.setUp()
        testDefaults = UserDefaults(suiteName: "AutoHideLogTests")!
        testDefaults.removePersistentDomain(forName: "AutoHideLogTests")
        UserDefaults.standard.removeObject(forKey: "autoHideLog")
        UserDefaults.standard.removeObject(forKey: "hiddenEpisodeGuids")
        // Pending-push records are DURABLE and profile-scoped, and a `.serverDelta`
        // apply skips any guid still pending. A record left by an earlier test class
        // therefore turns this one's applies into silent no-ops — the failure surfaces
        // wherever it lands next, pointing away from the cause. Cleared by PREFIX because
        // the key is scoped by profile id, which differs per test.
        for pendingKey in UserDefaults.standard.dictionaryRepresentation().keys
        where pendingKey.hasPrefix("pendingHiddenPushes_") || pendingKey.hasPrefix("pendingFavoritePushes_") {
            UserDefaults.standard.removeObject(forKey: pendingKey)
        }

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        podcastManager = PodcastManager(modelContext: context)
        playerManager = PlayerManager(audioManager: AudioManager())
        podcastManager.playerManager = playerManager
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "autoHideLog")
        UserDefaults.standard.removeObject(forKey: "hiddenEpisodeGuids")
        // Pending-push records are DURABLE and profile-scoped, and a `.serverDelta`
        // apply skips any guid still pending. A record left by an earlier test class
        // therefore turns this one's applies into silent no-ops — the failure surfaces
        // wherever it lands next, pointing away from the cause. Cleared by PREFIX because
        // the key is scoped by profile id, which differs per test.
        for pendingKey in UserDefaults.standard.dictionaryRepresentation().keys
        where pendingKey.hasPrefix("pendingHiddenPushes_") || pendingKey.hasPrefix("pendingFavoritePushes_") {
            UserDefaults.standard.removeObject(forKey: pendingKey)
        }
        testDefaults.removePersistentDomain(forName: "AutoHideLogTests")
        podcastManager = nil
        playerManager = nil
        context = nil
        container = nil
        testDefaults = nil
        try await super.tearDown()
    }

    private func makePodcast(
        url: String = "https://example.com/feed",
        episodeCount: Int
    ) -> (Podcast, [Episode]) {
        let podcast = Podcast(url: url, title: "Test Pod")
        var episodes: [Episode] = []
        for i in 0..<episodeCount {
            let ep = Episode(
                guid: "ep-\(url)-\(i)",
                title: "Episode \(i)",
                audioUrl: "https://example.com/ep-\(i).mp3",
                pubDate: Calendar.current.date(byAdding: .day, value: -(31 + i), to: Date()),
                durationSeconds: 3600
            )
            ep.podcast = podcast
            episodes.append(ep)
        }
        podcast.episodes = episodes
        context.insert(podcast)
        for ep in episodes { context.insert(ep) }
        return (podcast, episodes)
    }

    // MARK: - Log Recording

    func test_autoHideSweep_recordsLogEntries() async {
        let settingsManager = SettingsManager(defaults: testDefaults)
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30

        let (podcast, _) = makePodcast(episodeCount: 3)
        podcastManager.subscriptions = [podcast]

        // Sweep — all 3 episodes are 31+ days old
        let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager)
        XCTAssertEqual(count, 3)

        let log = podcastManager.loadAutoHideLog()
        XCTAssertEqual(log.count, 1, "Should have 1 podcast entry")
        let entry = log["https://example.com/feed"]
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.count, 3, "Should record 3 auto-hidden episodes")
        XCTAssertEqual(entry?.guids.count, 3)
    }

    func test_emptyLog_returnsEmptyDictionary() {
        let log = podcastManager.loadAutoHideLog()
        XCTAssertTrue(log.isEmpty)
    }

    // MARK: - Undo

    func test_undoAutoHide_restoresHiddenEpisodes() async {
        let settingsManager = SettingsManager(defaults: testDefaults)
        settingsManager.autoHideUnplayedEnabled = true
        settingsManager.autoHideUnplayedDays = 30

        let (_, episodes) = makePodcast(episodeCount: 2)
        podcastManager.subscriptions = [episodes[0].podcast!]

        // Sweep to hide
        let count = await podcastManager.autoHideUnplayedEpisodes(settingsManager: settingsManager)
        XCTAssertEqual(count, 2)

        // Verify hidden
        for ep in episodes {
            XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: ep.guid))
        }

        // Undo
        podcastManager.undoAutoHide(forPodcastUrl: "https://example.com/feed")

        // Verify unhidden
        for ep in episodes {
            XCTAssertFalse(podcastManager.episodeActionSync.isHidden(guid: ep.guid),
                           "\(ep.guid) should be unhidden after undo")
        }

        // Log should be cleared
        let log = podcastManager.loadAutoHideLog()
        XCTAssertNil(log["https://example.com/feed"], "Log entry should be removed after undo")
    }

    // MARK: - Helpers

    /// Get the first registered Podcast from context.
    private func registeredPodcasts() -> [Podcast] {
        let descriptor = FetchDescriptor<Podcast>()
        return (try? context.fetch(descriptor)) ?? []
    }

    // MARK: - 30-Day Expiry

    func test_loadAutoHideLog_prunesEntriesOlderThan30Days() {
        // Manually write a log entry with a lastUpdated date 31 days ago
        let oldDate = Calendar.current.date(byAdding: .day, value: -31, to: Date())!
        let freshDate = Date()
        let log: [String: PodcastManager.AutoHideLogEntry] = [
            "https://old.com/feed": PodcastManager.AutoHideLogEntry(count: 5, guids: ["a", "b", "c", "d", "e"], lastUpdated: oldDate),
            "https://fresh.com/feed": PodcastManager.AutoHideLogEntry(count: 2, guids: ["x", "y"], lastUpdated: freshDate),
        ]
        if let data = try? JSONEncoder().encode(log) {
            UserDefaults.standard.set(data, forKey: "autoHideLog")
        }

        let loaded = podcastManager.loadAutoHideLog()

        XCTAssertNil(loaded["https://old.com/feed"], "31-day-old entry should be pruned")
        XCTAssertNotNil(loaded["https://fresh.com/feed"], "Fresh entry should survive")
        XCTAssertEqual(loaded["https://fresh.com/feed"]?.count, 2)
    }

    // MARK: - Undo stays reachable (source scan)

    /// A show's own days hide episodes with the global switch off, so the Settings log and its Undo All must show
    /// whenever the log has entries, not only while the switch is on. A view's `if` cannot be observed from a unit test,
    /// so this reads the section's source: from its marker to its header, gated on the log alone.
    func test_settingsAutoHideLog_isShownWheneverTheLogHasEntries_notOnlyWithTheGlobalSwitchOn() throws {
        let view = try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/Views/SettingsView.swift"),
                              encoding: .utf8)
        let start = try XCTUnwrap(view.range(of: "// MARK: - Auto-Hide Log"), "the log section moved")
        let header = try XCTUnwrap(view.range(of: "Label(\"Auto-Hidden Episodes\"", range: start.upperBound..<view.endIndex),
                                   "the log section's header moved")
        let gate = String(view[start.upperBound..<header.lowerBound])

        XCTAssertTrue(gate.contains("if !log.isEmpty"), "the section shows when the log has entries")
        XCTAssertFalse(gate.contains("autoHideUnplayedEnabled"),
                       "the global switch must not hide the log: per-show hides happen with it off")
    }
}
