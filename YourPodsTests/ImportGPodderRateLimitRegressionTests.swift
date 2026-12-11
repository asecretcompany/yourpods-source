// YourPodsTests/ImportGPodderRateLimitRegressionTests.swift
import XCTest
import SwiftData
@testable import YourPods

/// 30 shows imported on a gPodder profile make ONE subscription add request, not 30.
@MainActor
final class ImportGPodderRateLimitRegressionTests: XCTestCase {

    /// One canned feed per address, for both the importer's checks and the end-of-import feed refresh.
    actor CannedFeeds: ImportFeedFetching, FeedFetching {
        func invalidateValidators(for urls: [String]) async {}
        func fetchFeed(url feedUrl: String, authHeader: String?) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
            (ParsedPodcast(title: feedUrl), [ParsedEpisode(guid: feedUrl + "#1", title: "E1", audioUrl: feedUrl + "/1.mp3")])
        }
        func fetchPage(url: String) async throws -> Data { throw RSSError.httpError(404) }
    }

    private let profileId = "import-429-regression"
    private var container: ModelContainer!
    private var manager: PodcastManager!
    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!
    private let feeds = CannedFeeds()

    override func setUp() async throws {
        try await super.setUp()
        clearDefaults()
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        manager = PodcastManager(modelContext: container.mainContext, feedFetcher: feeds)
        audioManager = AudioManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager
        manager.playerManager = playerManager           // weak: `playerManager` keeps it alive
        downloadManager = DownloadManager()
        manager.downloadManager = downloadManager
    }

    override func tearDown() async throws {
        clearDefaults()
        downloadManager = nil
        settingsManager = nil
        playerManager = nil
        audioManager = nil
        manager = nil
        container = nil
        try await super.tearDown()
    }

    private func clearDefaults() {
        for key in ["activeProfileId", "serverProfiles", "subscriptionUrls_\(profileId)", "lastSubscriptionSync_\(profileId)",
                    "lastEpisodeActionSync_\(profileId)", "pendingSubscriptionAdds_\(profileId)",
                    "pendingSubscriptionFetches_\(profileId)", "pendingSubscriptionRemovals_\(profileId)", "podcastGroups_\(profileId)"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// Saves the profile the way the app does, then re-reads it, so the factory picks its orchestrator.
    private func useProfile(_ type: ProfileType?) {
        if let type {
            let profile = ServerProfile(id: profileId, name: "Regression", baseUrl: "https://gpodder.example.com",
                                        username: "test", deviceId: "test-device", profileType: type)
            UserDefaults.standard.set(try? JSONEncoder().encode([profile]), forKey: "serverProfiles")
        }
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        settingsManager = SettingsManager()
        manager.settingsManager = settingsManager
    }

    private func importThirtyShows() async {
        let importer = PodcastImporter(library: manager, fetcher: feeds, resolver: FakeAppleResolver(answers: [:]))
        importer.begin((0..<30).map {
            ImportCandidate(feedURL: "https://feed\($0).example.com/rss", origin: .file(name: "subs.opml"))
        })
        await importer.waitForChecks()
        importer.add()
        await importer.waitForQueue()
    }

    func test_Scenario_thirtyShowsOnGPodder_makeOneSubscriptionAddRequest() async {
        useProfile(.gpodder)
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        await importThirtyShows()

        XCTAssertEqual(manager.subscriptions.count, 30)
        let pushed = await spy.pushedAdds
        XCTAssertEqual(pushed.count, 1, "one add request for the whole import, not one per show (the 429)")
        XCTAssertEqual(Set(pushed.first ?? []).count, 30)
    }

    func test_Scenario_thirtyShowsOnVault_pushNothing_andKeepTheirPendingAdds() async {
        useProfile(nil)
        manager.setSyncClient(nil, deviceId: "local")

        await importThirtyShows()

        XCTAssertEqual(manager.subscriptions.count, 30)
        XCTAssertEqual(manager.pendingSubscriptionAdds().count, 30, "kept for a later sign-in")
    }
}
