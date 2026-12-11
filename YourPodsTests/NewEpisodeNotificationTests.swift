import XCTest
import SwiftData
import UserNotifications
@testable import YourPods

// MARK: - Mock Notification Center

/// Records all notification requests for assertion without posting to the real system.
final class MockNotificationCenter: NotificationCenterProtocol, @unchecked Sendable {
    private(set) var addedRequests: [UNNotificationRequest] = []
    var authorizationGranted = true
    var authorizationRequested = false
    
    func add(_ request: UNNotificationRequest) async throws {
        addedRequests.append(request)
    }
    
    func pendingNotificationRequests() async -> [UNNotificationRequest] {
        return addedRequests
    }
    
    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        authorizationRequested = true
        return authorizationGranted
    }
    
    func isAuthorized() async -> Bool {
        return authorizationGranted
    }
    
    func reset() {
        addedRequests.removeAll()
        authorizationRequested = false
    }
}

// MARK: - Tests

/// Tests for `NewEpisodeNotificationService`.
///
/// These define the expected notification behavior.
@MainActor
final class NewEpisodeNotificationTests: XCTestCase {
    
    private var container: ModelContainer!
    private var context: ModelContext!
    private var service: NewEpisodeNotificationService!
    private var mockCenter: MockNotificationCenter!
    private var settingsManager: SettingsManager!
    
    override func setUp() async throws {
        try await super.setUp()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        
        service = NewEpisodeNotificationService()
        mockCenter = MockNotificationCenter()
        service.notificationCenter = mockCenter
        // Default: app is in background (notifications should post)
        service.applicationStateProvider = { .background }
        
        settingsManager = SettingsManager(defaults: UserDefaults(suiteName: "NewEpisodeNotificationTests")!)
    }
    
    override func tearDown() async throws {
        UserDefaults(suiteName: "NewEpisodeNotificationTests")?.removePersistentDomain(forName: "NewEpisodeNotificationTests")
        settingsManager = nil
        service = nil
        mockCenter = nil
        context = nil
        container = nil
        try await super.tearDown()
    }
    
    // MARK: - Helpers
    
    private func makePodcast(title: String, url: String) -> Podcast {
        let p = Podcast(url: url, title: title, podcastDescription: nil, logoUrl: nil, website: nil, author: nil)
        context.insert(p)
        return p
    }
    
    private func makeEpisode(title: String, guid: String, podcast: Podcast, pubDate: Date = Date()) -> Episode {
        let e = Episode(
            guid: guid,
            title: title,
            episodeDescription: nil,
            audioUrl: "https://example.com/\(guid).mp3",
            pubDate: pubDate,
            imageUrl: nil,
            durationSeconds: 3600,
            link: nil,
            chaptersUrl: nil,
            transcriptUrl: nil,
            podcast: podcast
        )
        context.insert(e)
        return e
    }
    
    // MARK: - Notification Posting
    
    /// When the service receives new episodes and the app is in the background,
    /// it must post one notification per podcast.
    func test_postsNotificationsWhenNewEpisodesFound() async {
        // GIVEN: 1 new episode from 1 podcast, app in background
        let podcast = makePodcast(title: "Tech Today", url: "https://example.com/tech")
        let episode = makeEpisode(title: "Episode 42", guid: "ep42", podcast: podcast)
        
        // WHEN
        await service.postNewEpisodeNotifications([episode])
        
        // THEN: 1 notification posted
        XCTAssertEqual(mockCenter.addedRequests.count, 1,
                       "Should post 1 notification for 1 podcast with new episodes")
    }
    
    /// No notifications when the episode list is empty.
    func test_noNotificationsForEmptyEpisodes() async {
        // WHEN
        await service.postNewEpisodeNotifications([])
        
        // THEN
        XCTAssertTrue(mockCenter.addedRequests.isEmpty,
                      "Should not post any notification for an empty episode list")
    }
    
    // MARK: - Foreground Suppression
    
    /// No notifications when the app is in the foreground for freshly published episodes.
    func test_noNotificationsInForeground_freshEpisodes() async {
        // GIVEN: App is in the foreground, episode published just now
        service.applicationStateProvider = { .active }
        let podcast = makePodcast(title: "Tech Today", url: "https://example.com/tech")
        let episode = makeEpisode(title: "Episode 42", guid: "ep42", podcast: podcast, pubDate: Date())
        
        // WHEN
        await service.postNewEpisodeNotifications([episode])
        
        // THEN
        XCTAssertTrue(mockCenter.addedRequests.isEmpty,
                       "Should NOT post notifications for fresh episodes when the app is in the foreground")
    }
    
    /// Stale episodes (published >30 min ago) SHOULD trigger notifications even in foreground.
    func test_foreground_staleEpisode_postsNotification() async {
        // GIVEN: App is in the foreground, episode published 2 hours ago
        service.applicationStateProvider = { .active }
        let podcast = makePodcast(title: "Tech Today", url: "https://example.com/tech")
        let staleDate = Date().addingTimeInterval(-2 * 60 * 60) // 2 hours ago
        let episode = makeEpisode(title: "Missed Episode", guid: "stale1", podcast: podcast, pubDate: staleDate)
        
        // WHEN
        await service.postNewEpisodeNotifications([episode])
        
        // THEN: Should notify — user missed this episode
        XCTAssertEqual(mockCenter.addedRequests.count, 1,
                       "Should post notification for stale episodes even when app is in the foreground")
    }
    
    /// Episodes at or near the threshold boundary should be suppressed (not stale enough).
    func test_foreground_episodeAtThreshold_suppressed() async {
        // GIVEN: App is in the foreground, episode published slightly under threshold
        // (use threshold - 10s to avoid timing precision issues from test execution)
        service.applicationStateProvider = { .active }
        let podcast = makePodcast(title: "Tech Today", url: "https://example.com/tech")
        let borderlineDate = Date().addingTimeInterval(-(NewEpisodeNotificationService.foregroundStaleThreshold - 10))
        let episode = makeEpisode(title: "Borderline Episode", guid: "border1", podcast: podcast, pubDate: borderlineDate)
        
        // WHEN
        await service.postNewEpisodeNotifications([episode])
        
        // THEN: At exactly the threshold, should suppress (not "more than" threshold)
        XCTAssertTrue(mockCenter.addedRequests.isEmpty,
                      "Episode at exactly the threshold boundary should still be suppressed")
    }
    
    /// Mixed batch: only stale episodes should notify in foreground.
    func test_foreground_mixedBatch_onlyStaleEpisodesNotify() async {
        // GIVEN: App is in the foreground
        service.applicationStateProvider = { .active }
        let podcast = makePodcast(title: "Tech Today", url: "https://example.com/tech")
        let staleDate = Date().addingTimeInterval(-3 * 60 * 60) // 3 hours ago
        let freshDate = Date() // just now
        
        let staleEp = makeEpisode(title: "Old Episode", guid: "stale2", podcast: podcast, pubDate: staleDate)
        let freshEp = makeEpisode(title: "New Episode", guid: "fresh1", podcast: podcast, pubDate: freshDate)
        
        // WHEN
        await service.postNewEpisodeNotifications([staleEp, freshEp])
        
        // THEN: 1 notification for the stale episode only
        XCTAssertEqual(mockCenter.addedRequests.count, 1,
                       "Should post notification only for the stale episode")
        let body = mockCenter.addedRequests.first?.content.body
        XCTAssertEqual(body, "Old Episode",
                       "Notification body should be the stale episode title")
    }
    
    /// Background sync should still post for ALL episodes regardless of pubDate.
    func test_background_freshEpisodes_stillNotify() async {
        // GIVEN: App is in background, episode published just now
        service.applicationStateProvider = { .background }
        let podcast = makePodcast(title: "Tech Today", url: "https://example.com/tech")
        let episode = makeEpisode(title: "Fresh Episode", guid: "fresh2", podcast: podcast, pubDate: Date())
        
        // WHEN
        await service.postNewEpisodeNotifications([episode])
        
        // THEN: Background should always notify
        XCTAssertEqual(mockCenter.addedRequests.count, 1,
                       "Background sync should post notifications for all episodes regardless of pubDate")
    }
    
    /// Foreground: all episodes are stale from different podcasts — posts one per podcast.
    func test_foreground_allStale_groupedByPodcast() async {
        // GIVEN: App is in foreground, 3 stale episodes from 2 podcasts
        service.applicationStateProvider = { .active }
        let podcast1 = makePodcast(title: "Tech Today", url: "https://example.com/tech")
        let podcast2 = makePodcast(title: "News Daily", url: "https://example.com/news")
        let staleDate = Date().addingTimeInterval(-2 * 60 * 60) // 2 hours ago
        
        let ep1 = makeEpisode(title: "Tech Ep 1", guid: "staleT1", podcast: podcast1, pubDate: staleDate)
        let ep2 = makeEpisode(title: "Tech Ep 2", guid: "staleT2", podcast: podcast1, pubDate: staleDate)
        let ep3 = makeEpisode(title: "News Ep 1", guid: "staleN1", podcast: podcast2, pubDate: staleDate)
        
        // WHEN
        await service.postNewEpisodeNotifications([ep1, ep2, ep3])
        
        // THEN: 2 notifications — 1 per podcast, all stale
        XCTAssertEqual(mockCenter.addedRequests.count, 2,
                       "Foreground stale episodes should still group by podcast")
    }
    
    // MARK: - Grouping by Podcast
    
    /// Multiple episodes from different podcasts should produce one notification per podcast.
    func test_notificationsGroupedByPodcast() async {
        // GIVEN: 3 episodes from 2 podcasts
        let podcast1 = makePodcast(title: "Tech Today", url: "https://example.com/tech")
        let podcast2 = makePodcast(title: "News Daily", url: "https://example.com/news")
        let ep1 = makeEpisode(title: "Tech Ep 1", guid: "tech1", podcast: podcast1)
        let ep2 = makeEpisode(title: "Tech Ep 2", guid: "tech2", podcast: podcast1)
        let ep3 = makeEpisode(title: "News Ep 1", guid: "news1", podcast: podcast2)
        
        // WHEN
        await service.postNewEpisodeNotifications([ep1, ep2, ep3])
        
        // THEN: 2 notifications (1 per podcast)
        XCTAssertEqual(mockCenter.addedRequests.count, 2,
                       "Should post 1 notification per podcast, not per episode")
    }
    
    /// Thread identifier should be set for podcast grouping in notification center.
    func test_threadIdentifierSetForGrouping() async {
        let podcast = makePodcast(title: "Tech Today", url: "https://example.com/tech")
        let episode = makeEpisode(title: "Episode 1", guid: "ep1", podcast: podcast)
        
        await service.postNewEpisodeNotifications([episode])
        
        let request = mockCenter.addedRequests.first
        XCTAssertNotNil(request)
        XCTAssertEqual(request?.content.threadIdentifier, "https://example.com/tech",
                       "Thread identifier should be the podcast URL for grouping")
    }
    
    // MARK: - Content Formatting
    
    /// Single episode: title = podcast name, body = episode title.
    func test_singleEpisodeContentFormat() async {
        let podcast = makePodcast(title: "Tech Today", url: "https://example.com/tech")
        let episode = makeEpisode(title: "The Big Update", guid: "ep1", podcast: podcast)
        
        await service.postNewEpisodeNotifications([episode])
        
        let content = mockCenter.addedRequests.first?.content
        XCTAssertEqual(content?.title, "Tech Today",
                       "Notification title should be the podcast name")
        XCTAssertEqual(content?.body, "The Big Update",
                       "Notification body should be the episode title for a single episode")
    }
    
    /// Multiple episodes from same podcast: title = podcast name, body = "N new episodes".
    func test_multiEpisodeContentFormat() async {
        let podcast = makePodcast(title: "Tech Today", url: "https://example.com/tech")
        let ep1 = makeEpisode(title: "Episode 1", guid: "ep1", podcast: podcast)
        let ep2 = makeEpisode(title: "Episode 2", guid: "ep2", podcast: podcast)
        let ep3 = makeEpisode(title: "Episode 3", guid: "ep3", podcast: podcast)
        
        await service.postNewEpisodeNotifications([ep1, ep2, ep3])
        
        let content = mockCenter.addedRequests.first?.content
        XCTAssertEqual(content?.title, "Tech Today",
                       "Notification title should be the podcast name")
        XCTAssertEqual(content?.body, "3 new episodes",
                       "Notification body should show the count for multiple episodes")
    }

    /// EDGE: An episode whose podcast relationship is nil falls back to a
    /// localized placeholder title, not a raw English literal. Constructed
    /// directly — not via `makeEpisode`, which requires a real `Podcast` —
    /// because every other test in this file gives its episode a real
    /// podcast with a real title, so this path is never otherwise
    /// exercised end to end.
    func test_missingPodcastFallsBackToLocalizedPlaceholderTitle() async {
        let orphan = Episode(guid: "ep-orphan", title: "Some Episode", podcast: nil)
        context.insert(orphan)

        await service.postNewEpisodeNotifications([orphan])

        let content = mockCenter.addedRequests.first?.content
        XCTAssertEqual(content?.title, NewEpisodeNotificationCopy.podcastFallback,
                       "Notification title should fall back to the localized placeholder when the episode has no podcast")
    }

    // MARK: - Settings Default
    
    /// The notification setting must default to OFF (privacy-first).
    func test_settingDefaultsToOff() {
        XCTAssertFalse(settingsManager.newEpisodeNotificationsEnabled,
                       "New episode notifications must default to OFF")
    }
}

/// Adapter contract tests for frozen notification envelopes. Persistence/lease settlement belongs to
/// the pending-work drain tests; these tests prove that the system request reuses the frozen values.
@MainActor
final class FrozenEpisodeNotificationDeliveryTests: XCTestCase {
    private let eventA = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let eventB = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

    private func envelope(_ ids: [UUID]? = nil) -> FrozenEpisodeNotification {
        FrozenEpisodeNotification(
            requestID: UUID(uuidString: "10000000-0000-0000-0000-000000000001")!,
            memberEventIDs: ids ?? [eventA, eventB],
            podcastURL: "https://podcasts.example.test/feed.xml",
            title: "Frozen Podcast",
            body: "2 new episodes",
            categoryIdentifier: NewEpisodeNotificationService.categoryIdentifier
        )
    }

    func test_addSuccessUsesFrozenIdentifierAndContent_andReturnsExactMembers() async {
        let center = EnvelopeNotificationCenter()
        let service = NewEpisodeNotificationService()
        service.notificationCenter = center

        let batch = envelope()
        let result = await service.deliver(batch, isCurrent: { true })

        XCTAssertEqual(result.acceptedEventIDs, Set(batch.memberEventIDs))
        XCTAssertTrue(result.suppressedEventIDs.isEmpty)
        XCTAssertTrue(result.retryableEventIDs.isEmpty)
        let request = center.addedRequests.first
        XCTAssertEqual(request?.identifier, "new-episode-\(batch.requestID.uuidString)")
        XCTAssertEqual(request?.content.title, batch.title)
        XCTAssertEqual(request?.content.body, batch.body)
        XCTAssertEqual(request?.content.threadIdentifier, batch.podcastURL)
        XCTAssertEqual(request?.content.categoryIdentifier, batch.categoryIdentifier)
    }

    func test_addFailureReturnsOnlyFrozenMembersAsRetryable() async {
        let center = EnvelopeNotificationCenter()
        center.failAdds = true
        let service = NewEpisodeNotificationService()
        service.notificationCenter = center
        let batch = envelope()

        let result = await service.deliver(batch, isCurrent: { true })

        XCTAssertTrue(result.acceptedEventIDs.isEmpty)
        XCTAssertTrue(result.suppressedEventIDs.isEmpty)
        XCTAssertEqual(result.retryableEventIDs, Set(batch.memberEventIDs))
        let addCallCount = center.addCallCount
        XCTAssertEqual(addCallCount, 1)
    }

    func test_pendingOrDeliveredStableIdentifierRecoversWithoutSecondAdd() async {
        let batch = envelope()
        let identifier = "new-episode-\(batch.requestID.uuidString)"
        for evidence in ["pending", "delivered"] {
            let center = EnvelopeNotificationCenter()
            if evidence == "pending" {
                center.pendingIDs = [identifier]
            } else {
                center.deliveredIDs = [identifier]
            }
            let service = NewEpisodeNotificationService()
            service.notificationCenter = center

            let result = await service.deliver(batch, isCurrent: { true })

            XCTAssertEqual(result.acceptedEventIDs, Set(batch.memberEventIDs), evidence)
            let addCallCount = center.addCallCount
            XCTAssertEqual(addCallCount, 0, evidence)
        }
    }

    func test_dismissedRequestMayRepeatButReusesExactFrozenEnvelope() async {
        let center = EnvelopeNotificationCenter()
        let service = NewEpisodeNotificationService()
        service.notificationCenter = center
        let batch = envelope()

        _ = await service.deliver(batch, isCurrent: { true })
        center.pendingIDs = []
        center.deliveredIDs = [] // Notification Center no longer has a record after dismissal.
        let retry = await service.deliver(batch, isCurrent: { true })

        XCTAssertEqual(retry.acceptedEventIDs, Set(batch.memberEventIDs))
        XCTAssertEqual(center.addedRequests.map(\.identifier), [
            "new-episode-\(batch.requestID.uuidString)", "new-episode-\(batch.requestID.uuidString)"
        ])
        XCTAssertEqual(center.addedRequests.map(\.content.body), [batch.body, batch.body])
        XCTAssertEqual(center.addedRequests.map(\.content.threadIdentifier), [batch.podcastURL, batch.podcastURL])
    }

    func testPermissionDeniedSuppressesWithoutPrompting() async {
        let center = EnvelopeNotificationCenter()
        center.authorizationGranted = false
        let service = NewEpisodeNotificationService()
        service.notificationCenter = center
        let batch = envelope()

        let result = await service.deliver(batch, isCurrent: { true })

        XCTAssertEqual(result.suppressedEventIDs, Set(batch.memberEventIDs))
        XCTAssertTrue(result.acceptedEventIDs.isEmpty)
        XCTAssertTrue(result.retryableEventIDs.isEmpty)
        XCTAssertEqual(center.authorizationRequestCount, 0)
        XCTAssertEqual(center.addCallCount, 0)
    }

    func test_cancellationOrOldLeaseBeforeSendMakesNoSystemCall() async {
        let center = EnvelopeNotificationCenter()
        let service = NewEpisodeNotificationService()
        service.notificationCenter = center
        let batch = envelope()

        let result = await service.deliver(batch, isCurrent: { false })

        XCTAssertEqual(result.retryableEventIDs, Set(batch.memberEventIDs))
        let addCallCount = center.addCallCount
        XCTAssertEqual(addCallCount, 0)
    }

    func test_policyChangePreventsNewAddButDoesNotEraseSystemEvidence() async {
        let center = EnvelopeNotificationCenter()
        let service = NewEpisodeNotificationService()
        service.notificationCenter = center
        let batch = envelope()

        let deferred = await service.deliver(batch, isCurrent: { true }, mayAdd: { false })
        XCTAssertEqual(deferred.retryableEventIDs, Set(batch.memberEventIDs))
        center.deliveredIDs = ["new-episode-\(batch.requestID.uuidString)"]
        let recovered = await service.deliver(batch, isCurrent: { true }, mayAdd: { false })
        XCTAssertEqual(recovered.acceptedEventIDs, Set(batch.memberEventIDs))
        XCTAssertEqual(center.addCallCount, 0)
    }
}

private final class EnvelopeNotificationCenter: NotificationCenterProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [UNNotificationRequest] = []
    private var pending: Set<String> = []
    private var delivered: Set<String> = []
    private var calls = 0
    private var shouldFailAdds = false
    private var granted = true
    private var authorizationRequests = 0

    var addedRequests: [UNNotificationRequest] { lock.withLock { requests } }
    var addCallCount: Int { lock.withLock { calls } }
    var pendingIDs: Set<String> {
        get { lock.withLock { pending } }
        set { lock.withLock { pending = newValue } }
    }
    var deliveredIDs: Set<String> {
        get { lock.withLock { delivered } }
        set { lock.withLock { delivered = newValue } }
    }
    var failAdds: Bool {
        get { lock.withLock { shouldFailAdds } }
        set { lock.withLock { shouldFailAdds = newValue } }
    }
    var authorizationGranted: Bool {
        get { lock.withLock { granted } }
        set { lock.withLock { granted = newValue } }
    }
    var authorizationRequestCount: Int { lock.withLock { authorizationRequests } }

    func add(_ request: UNNotificationRequest) async throws {
        let fail = lock.withLock { calls += 1; return shouldFailAdds }
        if fail { throw NSError(domain: "NotificationTest", code: 1) }
        lock.withLock {
            requests.append(request)
            pending.remove(request.identifier)
            pending.insert(request.identifier)
        }
    }
    func pendingNotificationRequests() async -> [UNNotificationRequest] {
        lock.withLock {
            pending.map { UNNotificationRequest(identifier: $0, content: UNMutableNotificationContent(), trigger: nil) }
        }
    }
    func deliveredNotificationIdentifiers() async -> Set<String> { lock.withLock { delivered } }
    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        lock.withLock { authorizationRequests += 1; return granted }
    }
    func isAuthorized() async -> Bool { lock.withLock { granted } }
}
