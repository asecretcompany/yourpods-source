import XCTest
import SwiftData
@testable import YourPods

/// Tests for gPodder sync push bugs found during server migration:
/// 1. syncSubscriptions() skips push when since=0 (new server)
/// 2. Force Push only syncs episode actions, not subscriptions
///
/// These are regression tests for the scenario where a user moves to a
/// new Nextcloud server and tries to push existing subscriptions.
@MainActor
final class SyncPushTests: XCTestCase {
    
    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private let testProfileId = "test-profile-sync-push"
    
    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        manager = PodcastManager(modelContext: context)
    }
    
    override func tearDown() async throws {
        clearTestDefaults()
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }
    
    private func clearTestDefaults() {
        let keys = [
            "activeProfileId",
            "subscriptionUrls_\(testProfileId)",
            "lastSubscriptionSync_\(testProfileId)",
            "lastEpisodeActionSync_\(testProfileId)",
            "pendingSubscriptionAdds_\(testProfileId)",
            "pendingSubscriptionFetches_\(testProfileId)",
            "pendingSubscriptionRemovals_\(testProfileId)",
            "episodeActionMap",
            "serverProfiles",
        ]
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
    
    @discardableResult
    private func insertPodcast(
        url: String = "https://example.com/feed",
        title: String = "Test Podcast"
    ) -> Podcast {
        let podcast = Podcast(url: url, title: title)
        context.insert(podcast)
        try! context.save()
        manager.associateWithCurrentProfile(url: url)
        manager.loadSubscriptions()
        return podcast
    }
    
    // MARK: - Bug 1: syncSubscriptions should push local subs on first sync

    /// When the user has locally-added subscriptions that the server doesn't know about,
    /// they must be pushed. In the new model, only URLs in pendingSubscriptionAdds are pushed.
    /// (forcePushToServer bypasses this for data-recovery scenarios.)
    func test_localSubscriptionsToUpload_returnsAllLocal_whenServerIsEmpty() {
        // GIVEN: 3 podcasts added locally by the user (each recorded in pendingAdds)
        let urls = [
            "https://example.com/feed1",
            "https://example.com/feed2",
            "https://example.com/feed3",
        ]
        for url in urls {
            insertPodcast(url: url, title: url)
            manager.addPendingSubscriptionAdd(url)  // simulates subscribeToFeed recording the add
        }

        // WHEN: Computing which subscriptions need to be pushed to an empty server
        let serverUrls: Set<String> = []
        let toPush = manager.localSubscriptionsToUpload(serverUrls: serverUrls)

        // THEN: All 3 pending adds should be included in the push
        XCTAssertEqual(toPush.count, 3,
                       "All pending local adds must be pushed when server is empty (new server migration)")
    }
    
    func test_localSubscriptionsToUpload_excludesAlreadyOnServer() {
        // GIVEN: 3 locally-added podcasts, but 2 already confirmed on server
        let feed1 = "https://example.com/feed1"
        let feed2 = "https://example.com/feed2"
        let feed3 = "https://example.com/feed3"
        for url in [feed1, feed2, feed3] {
            insertPodcast(url: url, title: url)
            manager.addPendingSubscriptionAdd(url)
        }

        // Server already has feed1 and feed2 (they were added on another device previously)
        let serverUrls: Set<String> = [feed1, feed2]

        // WHEN: Computing which subscriptions to push
        let toPush = manager.localSubscriptionsToUpload(serverUrls: serverUrls)

        // THEN: Only feed3 (pending add, not yet on server) should be uploaded
        XCTAssertEqual(toPush.count, 1)
        XCTAssertEqual(toPush.first, feed3)
    }
    
    func test_localSubscriptionsToUpload_returnsEmpty_whenAllOnServer() {
        // GIVEN: User added a podcast locally — but the server already has it
        // (e.g., they added it from the web moments before opening the app)
        let url = "https://example.com/feed1"
        insertPodcast(url: url, title: "Pod 1")
        manager.addPendingSubscriptionAdd(url)  // pending add — user just subscribed

        let serverUrls: Set<String> = [url]  // server already has it

        let toPush = manager.localSubscriptionsToUpload(serverUrls: serverUrls)

        XCTAssertTrue(toPush.isEmpty,
                      "Nothing to push when server already has the pending add")
    }

    func test_localSubscriptionsToUpload_returnsEmpty_whenNoLocalSubscriptions() {
        // GIVEN: No local subscriptions and no pending adds
        let serverUrls: Set<String> = ["https://example.com/server-only"]

        let toPush = manager.localSubscriptionsToUpload(serverUrls: serverUrls)

        XCTAssertTrue(toPush.isEmpty,
                      "Nothing to push when there are no pending adds")
    }
    
    // MARK: - Bug 3: refreshAndSync must include subscription sync
    
    /// refreshAndSync should call syncSubscriptions() so that the
    /// "Refresh & Sync" button on the Home screen does a full bidirectional
    /// subscription reconciliation — not just feed refresh + episode actions.
    ///
    /// This test verifies that refreshAndSync is safe to call without
    /// a GPodder client (Vault mode). It should complete without error.
    func test_refreshAndSync_completesWithoutClient_vaultMode() async {
        // GIVEN: 2 local subscriptions, no GPodder client (Vault mode)
        insertPodcast(url: "https://example.com/feed1", title: "Pod 1")
        insertPodcast(url: "https://example.com/feed2", title: "Pod 2")
        
        let audio = AudioManager()
        let player = PlayerManager(audioManager: audio)
        player.podcastManager = manager
        let settings = SettingsManager()
        let download = DownloadManager()
        
        // WHEN: Calling refreshAndSync (RSS will fail — that's expected in tests)
        let conflicts = await manager.refreshAndSync(
            playerManager: player,
            downloadManager: download,
            settingsManager: settings,
            strategy: .serverWins
        )
        
        // THEN: Should complete without crashing, zero conflicts
        XCTAssertTrue(conflicts.isEmpty,
                      "Vault mode (no client) should never produce conflicts")
        // Subscriptions should still be intact (not wiped)
        XCTAssertEqual(manager.subscriptions.count, 2,
                       "Subscriptions must survive refreshAndSync in Vault mode")
    }
    
}
