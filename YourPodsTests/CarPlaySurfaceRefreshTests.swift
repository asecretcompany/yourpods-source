import SwiftData
import XCTest
@testable import YourPods

/// CarPlay must hear play/pause, connectivity and buffering edges, not only queue events.
@MainActor
final class CarPlaySurfaceRefreshTests: XCTestCase {
    private var service: CarPlayService!
    private var audio: AudioManager!
    private var savedAudio: AudioManager?

    override func setUp() async throws {
        try await super.setUp()
        service = CarPlayService.shared
        savedAudio = service.audioManager
        audio = AudioManager()
        service.audioManager = audio
    }

    override func tearDown() async throws {
        service.testableStopObservingSurface()
        service.audioManager = savedAudio
        try await super.tearDown()
    }

    private func poll(maxIterations: Int = 10_000, until condition: () -> Bool) async -> Bool {
        var spins = 0
        while !condition() { guard spins < maxIterations else { return false }; spins += 1; await Task.yield() }
        return true
    }

    func test_aPlayStateEdge_asksCarPlayToRefresh_withNoQueueChange() async {
        service.testableStartObservingSurface()
        let before = service.scheduleUpdateInvocationCount
        audio.isPlaying = true
        let refreshed = await poll { self.service.scheduleUpdateInvocationCount > before }
        XCTAssertTrue(refreshed, "a pause or resume from the wheel or lock screen must reach the Now Playing tab")
    }

    func test_phonePreferenceChange_asksCarPlayToRefresh_withNoPlaybackChange() async throws {
        let previousSettings = service.settingsManager
        let suite = "CarPlayRecentSettings-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = SettingsManager(defaults: defaults)
        defer {
            service.settingsManager = previousSettings
            defaults.removePersistentDomain(forName: suite)
        }
        service.settingsManager = settings
        service.testableStartObservingSurface()
        let before = service.scheduleUpdateInvocationCount

        settings.recentlyUpdatedPerPodcastLimit = 3

        let refreshed = await poll { self.service.scheduleUpdateInvocationCount > before }
        XCTAssertTrue(refreshed)
    }

    func test_feedRefreshWithTheSameSubscriptions_asksCarPlayToRecheckRecentRows() async throws {
        let previousManager = service.podcastManager
        let defaults = UserDefaults.standard
        let previousProfile = defaults.object(forKey: "activeProfileId")
        let profileID = "CarPlayRecentReload-\(UUID())"
        defaults.set(profileID, forKey: "activeProfileId")
        defer {
            service.podcastManager = previousManager
            defaults.set(previousProfile, forKey: "activeProfileId")
            defaults.removeObject(forKey: "subscriptionUrls_\(profileID)")
        }

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        let context = container.mainContext
        let podcast = Podcast(url: "https://show.example/feed", title: "A show")
        context.insert(podcast)
        try context.save()
        let manager = PodcastManager(modelContext: context)
        XCTAssertEqual(manager.subscriptions.map(\.url), ["https://show.example/feed"])
        service.podcastManager = manager
        service.testableStartObservingSurface()
        let before = service.scheduleUpdateInvocationCount

        context.insert(Episode(guid: "new", title: "New", pubDate: Date(), podcast: podcast))
        try context.save()
        manager.reconcileAfterBackgroundWrites()

        XCTAssertEqual(manager.subscriptions.map(\.url), ["https://show.example/feed"])
        XCTAssertEqual(manager.recentlyUpdatedCandidates().map(\.guid), ["new"])
        let refreshed = await poll { self.service.scheduleUpdateInvocationCount > before }
        XCTAssertTrue(refreshed, "A feed refresh can change Recently Updated without changing the subscribed shows.")
    }

    func test_afterDisconnect_aPlayStateEdge_schedulesNothing() async {
        service.testableStartObservingSurface()
        service.testableStopObservingSurface()
        let before = service.scheduleUpdateInvocationCount
        audio.isPlaying = true
        _ = await poll(maxIterations: 200) { false }   // let any stray hop run
        XCTAssertEqual(service.scheduleUpdateInvocationCount, before)
    }
}
