import XCTest
import SwiftData
@testable import YourPods

// MARK: - Auto-Hide Old Episodes Tests

/// Tests for auto-hiding old episodes when subscribing to a new podcast.
///
/// When the setting is enabled, `autoHideOldEpisodes(for:keepRecent:)` should
/// hide all but the N most recent episodes (by pubDate) using the existing
/// hidden-episode infrastructure (`setHidden(guid:hidden:true)`).
@MainActor
final class AutoHideOldEpisodesTests: XCTestCase {
    
    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcastManager: PodcastManager!
    
    override func setUp() async throws {
        try await super.setUp()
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
        UserDefaults.standard.removeObject(forKey: "episodeActionMap")
        UserDefaults.standard.removeObject(forKey: "favoriteEpisodeGuids")
        UserDefaults.standard.removeObject(forKey: "favoriteEpisodeSnapshots")
        UserDefaults.standard.removeObject(forKey: "autoHideOldEpisodes")
        UserDefaults.standard.removeObject(forKey: "autoHideKeepRecentCount")
        
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        podcastManager = PodcastManager(modelContext: context)
    }
    
    override func tearDown() async throws {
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
        UserDefaults.standard.removeObject(forKey: "episodeActionMap")
        UserDefaults.standard.removeObject(forKey: "favoriteEpisodeGuids")
        UserDefaults.standard.removeObject(forKey: "favoriteEpisodeSnapshots")
        UserDefaults.standard.removeObject(forKey: "autoHideOldEpisodes")
        UserDefaults.standard.removeObject(forKey: "autoHideKeepRecentCount")
        podcastManager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }
    
    /// Helper: create a podcast with N episodes, each with a pubDate offset by days.
    /// Episode 0 is the newest, episode N-1 is the oldest.
    private func makePodcast(episodeCount: Int, includeNilPubDate: Bool = false, withAudioUrls: Bool = false) -> (Podcast, [Episode]) {
        let podcast = Podcast(url: "https://example.com/feed", title: "Test Pod")
        var episodes: [Episode] = []
        
        for i in 0..<episodeCount {
            let ep = Episode(guid: "ep-\(i)", title: "Episode \(i)",
                             audioUrl: withAudioUrls ? "https://cdn.example.com/ep-\(i).mp3" : nil)
            if includeNilPubDate && i == episodeCount - 1 {
                ep.pubDate = nil
            } else {
                // Newest first: ep-0 is today, ep-1 is yesterday, etc.
                ep.pubDate = Calendar.current.date(byAdding: .day, value: -i, to: Date())
            }
            ep.podcast = podcast
            episodes.append(ep)
        }
        podcast.episodes = episodes
        
        context.insert(podcast)
        for ep in episodes { context.insert(ep) }
        
        // Reload subscriptions so PodcastManager and its episodeActionSync see this podcast
        podcastManager.subscriptions = [podcast]
        
        return (podcast, episodes)
    }
    
    // MARK: - Test 1: Hides all but keepRecent most recent
    
    /// With 10 episodes and keepRecent=3, the 7 oldest must be hidden
    /// and the 3 newest must remain visible.
    func test_autoHideOnSubscribe_hidesAllButKeepRecentCount() {
        let (podcast, episodes) = makePodcast(episodeCount: 10)
        
        podcastManager.autoHideOldEpisodes(for: podcast, keepRecent: 3)
        
        // Episodes 0, 1, 2 are the 3 newest — should NOT be hidden
        for i in 0..<3 {
            XCTAssertFalse(podcastManager.episodeActionSync.isHidden(guid: episodes[i].guid),
                           "Episode \(i) (newest) should NOT be hidden")
        }
        
        // Episodes 3..9 are older — should be hidden
        for i in 3..<10 {
            XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: episodes[i].guid),
                          "Episode \(i) (older) should be hidden")
        }
    }
    
    // MARK: - Test 2: Custom keep count
    
    /// With 10 episodes and keepRecent=5, only 5 should be hidden.
    func test_autoHideOnSubscribe_customKeepCount() {
        let (podcast, episodes) = makePodcast(episodeCount: 10)
        
        podcastManager.autoHideOldEpisodes(for: podcast, keepRecent: 5)
        
        // 5 newest should be visible
        for i in 0..<5 {
            XCTAssertFalse(podcastManager.episodeActionSync.isHidden(guid: episodes[i].guid),
                           "Episode \(i) (newest 5) should NOT be hidden")
        }
        
        // 5 oldest should be hidden
        for i in 5..<10 {
            XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: episodes[i].guid),
                          "Episode \(i) (older) should be hidden")
        }
    }
    
    // MARK: - Test 3: Few episodes — nothing to hide
    
    /// With ≤ keepRecent episodes, none should be hidden.
    func test_autoHideOnSubscribe_fewEpisodes_hidesNothing() {
        let (podcast, episodes) = makePodcast(episodeCount: 2)
        
        podcastManager.autoHideOldEpisodes(for: podcast, keepRecent: 3)
        
        for ep in episodes {
            XCTAssertFalse(podcastManager.episodeActionSync.isHidden(guid: ep.guid),
                           "\(ep.guid) should NOT be hidden when episode count ≤ keepRecent")
        }
    }
    
    // MARK: - Test 4: Setting disabled — nothing hidden
    
    /// When autoHideOldEpisodes setting is false, the guard in addSubscription
    /// prevents the method from being called.
    func test_autoHideOnSubscribe_settingDisabled_hidesNothing() {
        let defaults = UserDefaults.standard
        defaults.set(false, forKey: "autoHideOldEpisodes")
        
        let settingsMgr = SettingsManager(defaults: defaults)
        XCTAssertFalse(settingsMgr.autoHideOldEpisodes,
                       "Setting must be disabled for this test")
        
        let (podcast, episodes) = makePodcast(episodeCount: 10)
        
        // Simulate addSubscription guard: setting is off → don't call autoHideOldEpisodes
        if settingsMgr.autoHideOldEpisodes {
            podcastManager.autoHideOldEpisodes(for: podcast, keepRecent: 3)
        }
        
        for ep in episodes {
            XCTAssertFalse(podcastManager.episodeActionSync.isHidden(guid: ep.guid),
                           "\(ep.guid) should NOT be hidden when setting is disabled")
        }
    }
    
    // MARK: - Test 5: Episodes with nil pubDate are treated as oldest
    
    /// Episodes without a pubDate should sort to the end (oldest) and be hidden first.
    func test_autoHideOnSubscribe_nilPubDate_treatedAsOldest() {
        let (podcast, episodes) = makePodcast(episodeCount: 5, includeNilPubDate: true)
        
        podcastManager.autoHideOldEpisodes(for: podcast, keepRecent: 3)
        
        // Episodes 0, 1, 2 are newest with dates — should NOT be hidden
        for i in 0..<3 {
            XCTAssertFalse(podcastManager.episodeActionSync.isHidden(guid: episodes[i].guid),
                           "Episode \(i) (newest with date) should NOT be hidden")
        }
        
        // Episode 4 has nil pubDate — should be treated as oldest and hidden
        XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: episodes[4].guid),
                      "Episode with nil pubDate should be treated as oldest and hidden")
    }
    
    // MARK: - Test 6: Hidden episodes have isPlayed = true
    
    /// Verify that auto-hidden episodes have isPlayed set to true
    /// (contract from setHidden).
    /// Inverted. This test used to assert that auto-hidden episodes
    /// come back `isPlayed = true` — the behaviour that reported a freshly added
    /// 360-episode subscription as "357 played". Hiding is a visibility action
    /// and must leave played state alone; see `HiddenPlayedSeparationTests`.
    func test_autoHideOnSubscribe_hiddenEpisodesKeepTheirUnplayedState() {
        let (podcast, episodes) = makePodcast(episodeCount: 5)
        
        // Precondition: all episodes start as unplayed
        for ep in episodes {
            XCTAssertFalse(ep.isPlayed, "Precondition: \(ep.guid) should start as unplayed")
        }
        
        podcastManager.autoHideOldEpisodes(for: podcast, keepRecent: 3)
        
        // The 3 newest should remain unplayed
        for i in 0..<3 {
            XCTAssertFalse(episodes[i].isPlayed,
                           "Episode \(i) (newest) should remain unplayed")
        }
        
        // The 2 hidden episodes are shelved, not listened to
        for i in 3..<5 {
            XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: episodes[i].guid),
                          "Episode \(i) should be hidden")
            XCTAssertFalse(episodes[i].isPlayed,
                           "Episode \(i) was hidden, never played — isPlayed must stay false")
        }
    }

    // MARK: - EDGE: a negative keep count from sync

    /// `autoHideKeepRecentCount` is a synced setting, and another client can write any
    /// integer. A negative count passed the `count > keepRecent` guard and trapped in
    /// `dropFirst` the next time a podcast was added. It is not a count, so nothing is hidden.
    func test_EDGE_negativeKeepCount_hidesNothing_insteadOfTrapping() {
        let (podcast, episodes) = makePodcast(episodeCount: 4)

        podcastManager.autoHideOldEpisodes(for: podcast, keepRecent: -1)

        for ep in episodes {
            XCTAssertFalse(podcastManager.episodeActionSync.isHidden(guid: ep.guid),
                           "\(ep.guid) was hidden by a keep count of -1")
        }
    }

    // MARK: - An import's sweep spares what the listener touched

    /// Files a `play` row for `guid` in the action map, the way a pull from the user's gPodder server does.
    private func seedActionRow(guid: String, action: String = "play", position: Int?, total: Int = 3600) {
        podcastManager.episodeActionSync.sendActionLocally(EpisodeAction(
            podcast: "https://example.com/feed", episode: "https://cdn.example.com/\(guid).mp3", guid: guid,
            action: action, timestamp: 1_700_000_000, position: position, started: 0, total: total, device: "other"))
    }

    private func hiddenGuids(_ episodes: [Episode]) -> Set<String> {
        Set(episodes.map(\.guid).filter { podcastManager.episodeActionSync.isHidden(guid: $0) })
    }

    /// An import's sweep spares started, played and starred. 8 episodes, keep 3, so ep-3...ep-7 are the
    /// older slice: one listened to here, one played, one with only an action-map row (what an import has, since
    /// nothing applies history to the rows it just created), one starred, one untouched.
    func test_importSweep_sparesStartedPlayedAndStarredOlderEpisodes() {
        let (podcast, episodes) = makePodcast(episodeCount: 8)
        episodes[3].listenedSeconds = 30
        episodes[4].isPlayed = true
        seedActionRow(guid: "ep-5", position: 600)
        podcastManager.episodeActionSync.applyFavoriteChanges(
            [FavoriteStateChange(guid: "ep-6", favorited: true, snapshot: nil)], origin: .localUserAction)

        podcastManager.autoHideOldEpisodes(for: podcast, keepRecent: 3, pushToServer: false, sparingListenerState: true)

        XCTAssertEqual(hiddenGuids(episodes), ["ep-7"],
                       "only the untouched older episode is hidden; started, played, action-map and starred ones are spared")
    }

    /// A `play` row at position 0 is the relisten marker a re-add records, a `new` row says unplayed, and a `download`
    /// row says nothing about listening. None of them is evidence the listener started the episode.
    func test_importSweep_anActionMapRowAtZero_orANew_doesNotSpare() {
        let rows: [(guid: String, action: String, position: Int?)] = [
            ("ep-3", "play", 0),
            ("ep-4", "play", nil),
            ("ep-5", "new", 0),
            ("ep-6", "NEW", 600),
            ("ep-7", "download", 600),
        ]
        let (podcast, episodes) = makePodcast(episodeCount: 8)
        for row in rows { seedActionRow(guid: row.guid, action: row.action, position: row.position) }

        podcastManager.autoHideOldEpisodes(for: podcast, keepRecent: 3, pushToServer: false, sparingListenerState: true)

        XCTAssertEqual(hiddenGuids(episodes), Set(rows.map(\.guid)),
                       "every older episode is hidden: no row says the listener started one")
    }

    /// The newest-N rule stays, with no show cap: a touched older episode is spared on top of the newest N, and
    /// does not pull another older one into the kept set. A touched newest episode is kept as before.
    func test_importSweep_keepsTheNewestN_untouchedOrNot() {
        let (podcast, episodes) = makePodcast(episodeCount: 8)
        episodes[0].listenedSeconds = 30          // touched, and among the newest 3
        episodes[3].listenedSeconds = 30          // touched, and older

        podcastManager.autoHideOldEpisodes(for: podcast, keepRecent: 3, pushToServer: false, sparingListenerState: true)

        XCTAssertEqual(hiddenGuids(episodes), ["ep-4", "ep-5", "ep-6", "ep-7"],
                       "ep-0...ep-2 are kept untouched or not, ep-3 is spared, and sparing it keeps no further episode")
    }

    /// Only the import spares. A first subscribe (the default) hides the whole older slice, started or not, as the
    /// web's Search subscribe does.
    func test_subscribeSweep_isUnchanged() {
        let (podcast, episodes) = makePodcast(episodeCount: 8)
        episodes[3].listenedSeconds = 30
        episodes[4].isPlayed = true
        seedActionRow(guid: "ep-5", position: 600)
        podcastManager.episodeActionSync.applyFavoriteChanges(
            [FavoriteStateChange(guid: "ep-6", favorited: true, snapshot: nil)], origin: .localUserAction)

        podcastManager.autoHideOldEpisodes(for: podcast, keepRecent: 3)

        XCTAssertEqual(hiddenGuids(episodes), ["ep-3", "ep-4", "ep-5", "ep-6", "ep-7"],
                       "the subscribe path hides every episode past the newest 3")
    }

    /// Carry 20. `test_subscribeSweep_isUnchanged` calls the sweep directly; this one drives the real subscribe, so a call site
    /// that started to pass `sparingListenerState: true` (the import's rule) would fail here. A first subscribe hides the whole
    /// older slice, started or not, as the web's Search subscribe does.
    func test_subscribeToAShow_sweepsWithoutSparingWhatTheListenerTouched() async throws {
        let url = "https://subscribe-sweep.example.com/feed"
        let log = OrderLog()
        let fetcher = OrderLoggingFeedFetcher(log: log)
        fetcher.stubbedResults[url] = (
            podcast: ParsedPodcast(title: "Sweep Show"),
            episodes: (0..<8).map { index in
                ParsedEpisode(guid: "ep-\(index)", title: "Episode \(index)", audioUrl: "\(url)/\(index).mp3",
                              pubDate: Date(timeIntervalSinceNow: -Double(index) * 86_400), durationSeconds: 3600)
            })
        let settings = SettingsManager()
        settings.autoHideOldEpisodes = true
        settings.autoHideKeepRecentCount = 3
        podcastManager = PodcastManager(modelContext: context, feedFetcher: fetcher)
        podcastManager.settingsManager = settings
        // The listener has started ep-4 and starred ep-5: an import would spare both.
        seedActionRow(guid: "ep-4", position: 600)
        podcastManager.episodeActionSync.applyFavoriteChanges(
            [FavoriteStateChange(guid: "ep-5", favorited: true, snapshot: nil)], origin: .localUserAction)

        try await podcastManager.addSubscription(url: url)

        let episodes = try context.fetch(FetchDescriptor<Episode>())
        XCTAssertEqual(episodes.count, 8, "precondition: the subscribe stored the show")
        XCTAssertEqual(hiddenGuids(episodes), ["ep-3", "ep-4", "ep-5", "ep-6", "ep-7"],
                       "the subscribe path hides every episode past the newest 3, started and starred ones included")
        UserDefaults.standard.removeObject(forKey: "pendingSubscriptionAdds_global")
    }

    /// A spared episode records no pending hide, so no sync can push it. On a YourPods profile an import holds its
    /// pending hides until `writeHeldPendingHiddenPushes()`, and `pendingHiddenGuids()` unions the held ones, so the
    /// spared guids are checked before the write and after it.
    func test_importSweep_recordsNoPendingHideForASparedEpisode() throws {
        let profileId = "AutoHideOldEpisodesTests-pro"
        let profile = ServerProfile(id: profileId, name: "Auto-hide test", baseUrl: "https://sync.example.com",
                                    username: "u", deviceId: "test-device", profileType: .yourpodsPro)
        UserDefaults.standard.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        defer {
            UserDefaults.standard.removeObject(forKey: "serverProfiles")
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
            UserDefaults.standard.removeObject(forKey: "pendingHiddenPushes_\(profileId)")
        }
        podcastManager = PodcastManager(modelContext: context)
        podcastManager.settingsManager = SettingsManager()
        let (podcast, episodes) = makePodcast(episodeCount: 8, withAudioUrls: true)
        episodes[3].listenedSeconds = 30
        episodes[4].isPlayed = true
        seedActionRow(guid: "ep-5", position: 600)
        podcastManager.episodeActionSync.applyFavoriteChanges(
            [FavoriteStateChange(guid: "ep-6", favorited: true, snapshot: nil)], origin: .localUserAction)

        podcastManager.autoHideOldEpisodes(for: podcast, keepRecent: 3, pushToServer: false, sparingListenerState: true)

        let beforeWrite = podcastManager.episodeActionSync.pendingHiddenGuids()
        podcastManager.episodeActionSync.writeHeldPendingHiddenPushes()
        let afterWrite = podcastManager.episodeActionSync.pendingHiddenGuids()
        XCTAssertEqual(beforeWrite, ["ep-7"], "held: only the hidden, untouched episode is pending")
        XCTAssertEqual(afterWrite, ["ep-7"], "written: still only the hidden, untouched episode")
        XCTAssertEqual(Set(podcastManager.episodeActionSync.pendingHiddenPushes().keys), ["ep-7"])
    }
}
