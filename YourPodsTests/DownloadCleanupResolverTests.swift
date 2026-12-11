import XCTest
import SwiftData
@testable import YourPods

/// One cleanup rule for every download.
@MainActor
final class DownloadCleanupResolverTests: XCTestCase {

    private var tempDir: URL!
    private var defaultsSuite: String!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-cleanup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defaultsSuite = "dm-cleanup-\(UUID().uuidString)"
    }

    override func tearDown() async throws {
        await manager?.waitForRecordWrites()   // drain before the directory goes
        await manager?.waitForSettledOperations()
        manager = nil
        container = nil
        try? FileManager.default.removeItem(at: tempDir)
        UserDefaults().removePersistentDomain(forName: defaultsSuite)
        try await super.tearDown()
    }

    func test_policy_perPodcastBeatsCaptured_capturedBeatsGlobal() {
        let cases: [(DownloadCleanupPolicy?, DownloadCleanupPolicy?, DownloadCleanupPolicy, DownloadCleanupPolicy)] = [
            (.never, .afterOneWeek, .oncePlayed, .never),
            (nil, .afterOneWeek, .oncePlayed, .afterOneWeek),
            (nil, nil, .afterOneMonth, .afterOneMonth),
        ]
        for (perPodcast, captured, global, expected) in cases {
            XCTAssertEqual(DownloadCleanupResolver.policy(perPodcast: perPodcast, captured: captured, global: global),
                           expected, "perPodcast=\(String(describing: perPodcast)) captured=\(String(describing: captured))")
        }
    }

    private var container: ModelContainer!
    private var manager: DownloadManager?

    /// A PodcastManager on an in-memory store with a temp-dir DownloadManager holding one
    /// downloaded, non-library episode. `container` is a property: a context outlives a local container only by luck.
    private func makeManagers(global: DownloadCleanupPolicy, captured: DownloadCleanupPolicy?)
        async throws -> (PodcastManager, DownloadManager, String) {
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcastManager = PodcastManager(modelContext: container.mainContext)
        let settings = SettingsManager(defaults: try XCTUnwrap(UserDefaults(suiteName: defaultsSuite)))
        settings.defaultDownloadCleanupPolicy = global
        let dm = DownloadManager(downloadsDirectory: tempDir)
        manager = dm
        try await dm.waitUntilReady()
        podcastManager.downloadManager = dm
        podcastManager.settingsManager = settings

        let guid = "single-\(UUID().uuidString)"
        let file = tempDir.appendingPathComponent("\(guid).mp3")
        try Data(count: 16 * 1024).write(to: file)
        dm.downloadedFiles[guid] = file
        dm.setRecord(DownloadRecord(guid: guid, title: "Single", podcastTitle: "Unfollowed",
                                    podcastUrl: "https://k.example/feed", audioUrl: "https://k.example/1.mp3",
                                    artworkUrl: nil, durationSeconds: nil, pubDate: nil, episodeDescription: nil,
                                    capturedCleanupPolicy: captured))
        await dm.waitForRecordWrites()   // the record is on disk before any delete can race it
        return (podcastManager, dm, guid)
    }

    func test_naturalFinish_ofNonLibraryDownload_appliesTheGlobalPolicy() async throws {
        let (podcastManager, dm, guid) = try await makeManagers(global: .oncePlayed, captured: nil)

        podcastManager.markEpisodePlayedLocally(podcastUrl: "https://k.example/feed", episodeGuid: guid)
        await dm.waitForSettledOperations()   // the delete is a store transaction

        XCTAssertFalse(dm.isDownloaded(guid),
                       "an episode with no library row that finishes on its own must still be cleaned up")
    }

    func test_naturalFinish_ofNonLibraryDownload_appliesCapturedPolicy() async throws {
        let (podcastManager, dm, guid) = try await makeManagers(global: .oncePlayed, captured: .afterOneWeek)

        podcastManager.markEpisodePlayedLocally(podcastUrl: "https://k.example/feed", episodeGuid: guid)
        await dm.waitForSettledOperations()   // nothing may have been queued for deletion

        XCTAssertTrue(dm.isDownloaded(guid), "the show's captured 'after 1 week' beats the global 'once played'")
        XCTAssertNotNil(dm.playedDates[guid], "a deferred policy records the played date for the sweep")
    }

    func test_sweepOverrides_includeCapturedPolicies() async throws {
        let (podcastManager, _, guid) = try await makeManagers(global: .oncePlayed, captured: .never)

        let overrides = podcastManager.downloadCleanupPolicyOverrides(forGuids: [guid])

        XCTAssertEqual(overrides[guid], .never)
    }

    func test_subscribedShowsOwnSetting_beatsTheCapturedPolicy_forFinishAndSweep() async throws {
        let profileId = "test-profile-cleanup-resolver"
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        addTeardownBlock {
            for key in ["activeProfileId", "subscriptionUrls_\(profileId)", "lastSubscriptionSync_\(profileId)",
                        "lastEpisodeActionSync_\(profileId)", "episodeActionMap", "syncConflictCounts", "serverProfiles"] {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        let (podcastManager, _, guid) = try await makeManagers(global: .oncePlayed, captured: .afterOneWeek)
        let feedUrl = "https://k.example/feed"
        let podcast = Podcast(url: feedUrl, title: "Resubscribed")
        var settings = PodcastSettings()
        settings.downloadCleanupPolicy = .never
        podcast.settings = settings
        container.mainContext.insert(podcast)
        container.mainContext.insert(Episode(guid: guid, title: "Single", podcast: podcast))
        try container.mainContext.save()
        podcastManager.associateWithCurrentProfile(url: feedUrl)
        podcastManager.loadSubscriptions()

        XCTAssertEqual(podcastManager.downloadCleanupPolicy(forGuid: guid, podcastUrl: feedUrl), .never,
                       "a subscribed show's own setting beats the policy captured when it was last unsubscribed")
        XCTAssertEqual(podcastManager.downloadCleanupPolicy(forGuid: guid, podcastUrl: "https://other.example/feed"),
                       .afterOneWeek, "a feed that isn't subscribed falls through to the captured policy")
        XCTAssertEqual(podcastManager.downloadCleanupPolicyOverrides(forGuids: [guid])[guid], .never,
                       "the sweep resolves the same winner")
    }
}
