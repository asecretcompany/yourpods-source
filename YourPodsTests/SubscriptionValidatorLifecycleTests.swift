import XCTest
import SwiftData
@testable import YourPods

/// Making the conditional-request validators survive a launch changed the blast
/// radius of a stale one from "this app session" to "thirty days".
///
/// `addSubscription` reads a 304 as `RSSError.emptyFeed` and throws — a comment on
/// that line said "304 on first fetch is unexpected", which was true only while the
/// cache died with the process. Once validators persist, unsubscribing from a podcast
/// leaves behind an ETag for a feed whose episodes have just been deleted, and
/// re-subscribing to it answers 304 and fails outright. The podcast simply cannot be
/// added back.
///
/// Two independent guards, because either alone leaves a hole: `removeSubscription`
/// drops the validator when the episodes go, and `addSubscription` fetches
/// unconditionally regardless of what it finds — covering an entry left by a crash, a
/// cancelled refresh, or another profile.
@MainActor
final class SubscriptionValidatorLifecycleTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!

    /// `loadSubscriptions()` short-circuits to an empty library when there is no active
    /// profile — "No active profile — show empty" — so a manager without one reports no
    /// subscriptions however well the subscribe worked.
    private let testProfileId = "test-validator-lifecycle"

    private static let feedURL = "https://example.com/lifecycle-feed.xml"
    private static let renamedURL = "https://example.com/lifecycle-feed-moved.xml"

    fileprivate nonisolated static let feedBody = """
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0"><channel><title>Lifecycle Show</title>
    <item><title>Episode One</title><guid>lifecycle-ep-1</guid>
    <enclosure url="https://example.com/lifecycle-ep-1.mp3" type="audio/mpeg"/></item>
    </channel></rss>
    """

    override func setUp() async throws {
        try await super.setUp()
        ConditionalStubProtocol.reset()
        await FeedValidatorStore.shared.removeAll()
        clearTestDefaults()
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
    }

    override func tearDown() async throws {
        ConditionalStubProtocol.reset()
        await FeedValidatorStore.shared.removeAll()
        clearTestDefaults()
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        for key in ["activeProfileId",
                    "subscriptionUrls_\(testProfileId)",
                    "pendingSubscriptionAdds_\(testProfileId)",
                    "pendingSubscriptionFetches_\(testProfileId)",
                    "pendingSubscriptionRemovals_\(testProfileId)"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func makeManager() -> PodcastManager {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ConditionalStubProtocol.self]
        return PodcastManager(
            modelContext: context,
            feedFetcher: RSSService(session: URLSession(configuration: config))
        )
    }

    /// `addSubscription` and `removeSubscription` persist through `guardedSave` /
    /// `safeSave`, whose raw-write probe and background-task assertion both target the
    /// real app-group store and are declined against an in-memory test container — so
    /// the write is skipped and the change stays pending, invisible to the fetch behind
    /// `loadSubscriptions()`. Commit it here: what these tests are about is the
    /// validator lifecycle, not the save path.
    private func commitAndReload(_ manager: PodcastManager) throws {
        try context.save()
        manager.loadSubscriptions()
    }

    // MARK: - The regression, end to end

    /// The whole user-visible failure in one test: subscribe, unsubscribe, subscribe
    /// again. The stub behaves like a real conditional server — 304 whenever the
    /// request carries the matching `If-None-Match`.
    func test_resubscribing_succeeds_afterUnsubscribing() async throws {
        ConditionalStubProtocol.body = Data(Self.feedBody.utf8)
        ConditionalStubProtocol.etag = "\"v1\""
        let manager = makeManager()

        try await manager.addSubscription(url: Self.feedURL)
        try commitAndReload(manager)
        let added = try XCTUnwrap(manager.subscriptions.first, "precondition: the first subscribe worked")
        XCTAssertEqual(added.episodes.count, 1, "precondition: episodes arrived")

        await manager.removeSubscription(added)
        try commitAndReload(manager)
        XCTAssertTrue(manager.subscriptions.isEmpty, "precondition: the podcast was removed")

        // Before the fix this threw `RSSError.emptyFeed`: the validator left over from
        // the first subscribe produced a 304, `fetchFeed` returned nil, and the guard
        // read that as an empty feed.
        try await manager.addSubscription(url: Self.feedURL)
        try commitAndReload(manager)

        let readded = try XCTUnwrap(manager.subscriptions.first,
                                    "re-subscribing must work — the podcast was unaddable for 30 days")
        XCTAssertEqual(readded.episodes.count, 1,
                       "a re-subscribe that answers 304 adds a podcast with no episodes at all")
    }

    /// The second guard on its own. A validator can outlive its episodes without
    /// `removeSubscription` ever running — a refresh cancelled by `BGAppRefreshTask`
    /// expiry, a store that refused the write, another profile's fetch of the same
    /// feed. A subscribe holds no episodes for the feed by definition, so it must
    /// never send a conditional request whatever it finds in the store.
    func test_addSubscription_fetchesUnconditionally_evenWithAStoredValidator() async throws {
        ConditionalStubProtocol.body = Data(Self.feedBody.utf8)
        ConditionalStubProtocol.etag = "\"v1\""

        // Earn a validator without going through `removeSubscription`.
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ConditionalStubProtocol.self]
        _ = try await RSSService(session: URLSession(configuration: config)).fetchFeed(url: Self.feedURL)
        XCTAssertEqual(ConditionalStubProtocol.requests.count, 1, "precondition: one fetch so far")

        try await makeManager().addSubscription(url: Self.feedURL)

        XCTAssertNil(ConditionalStubProtocol.requests.last?.value(forHTTPHeaderField: "If-None-Match"),
                     "a subscribe has no local copy to revalidate — it must ask for the body")
    }

    // MARK: - The invalidation calls themselves

    func test_removeSubscription_invalidatesTheFeedsValidator() async throws {
        let fetcher = RecordingFeedFetcher()
        let manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
        try await manager.addSubscription(url: Self.feedURL)
        try commitAndReload(manager)
        let podcast = try XCTUnwrap(manager.subscriptions.first)
        fetcher.reset()

        await manager.removeSubscription(podcast)

        XCTAssertEqual(fetcher.invalidated, [Self.feedURL], """
            The episodes this validator vouched for were just deleted. Left standing it \
            makes the next fetch conditional, and a 304 to a re-subscribe fails the \
            subscribe outright.
            """)
    }

    /// Order matters: invalidating *after* the fetch would leave the fetch itself
    /// conditional, which is the request that fails.
    func test_addSubscription_invalidatesBeforeItFetches() async throws {
        let fetcher = RecordingFeedFetcher()
        let manager = PodcastManager(modelContext: context, feedFetcher: fetcher)

        try await manager.addSubscription(url: Self.feedURL)

        XCTAssertEqual(fetcher.calls.first, .invalidate(Self.feedURL),
                       "the drop has to happen before the fetch it is protecting")
        XCTAssertEqual(fetcher.calls.count, 2)
        XCTAssertEqual(fetcher.calls.last, .fetch(Self.feedURL))
    }
    /// A server-accepted rename moves the podcast to a new URL and leaves the old URL's
    /// validator behind. Nothing fetches the old URL again, so the entry is never read
    /// and never refreshed — it just occupies the store for 30 days, once per feed that
    /// has ever moved.
    ///
    /// `refreshAllFeeds` reaches the same state from the feed's side
    /// (`itunes:new-feed-url`); that half is pinned in `FeedURLMigrationDurabilityTests`.
    func test_acceptUrlRewrite_invalidatesTheOldUrlsValidator() async throws {
        let fetcher = RecordingFeedFetcher()
        let manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
        try await manager.addSubscription(url: Self.feedURL)
        try commitAndReload(manager)
        XCTAssertEqual(manager.subscriptions.first?.url, Self.feedURL, "precondition: subscribed at the old URL")
        fetcher.reset()

        // No sync client is wired, so `acceptUrlRewrite` skips the server round-trip and
        // goes straight to the local rename — which is the half this asserts.
        let accepted = await manager.acceptUrlRewrite(
            URLRewriteConflict(oldUrl: Self.feedURL, newUrl: Self.renamedURL,
                               podcastTitle: "Lifecycle Show", artworkUrl: nil)
        )

        XCTAssertTrue(accepted, "precondition: the rewrite applied")
        XCTAssertEqual(fetcher.invalidated, [Self.feedURL], """
            The podcast moved to \(Self.renamedURL) and the old URL's validator was left \
            standing. It vouches for episodes now filed under a different key, and nothing \
            will read or refresh it again. Invalidated: \(fetcher.invalidated)
            """)
    }

    // MARK: - The server-driven twin

    /// The two guards this file already pins both live on the *local* entry points:
    /// `removeSubscription` and `addSubscription`. gPodder subscriptions do not arrive
    /// that way. `syncSubscriptions` applies the server's delta directly —
    /// `syncStore.deletePodcasts(urls:)` for removals and a bare `rssService.fetchFeed`
    /// for additions — so it calls neither guard, and `deletePodcasts` does not drop a
    /// validator itself.
    ///
    /// That is the same hole in a third path: unsubscribe on another device, and this
    /// device deletes the episodes while the validator that vouches for them stays for
    /// 30 days.
    func test_serverDrivenRemoval_invalidatesTheFeedsValidator() async throws {
        let fetcher = RecordingFeedFetcher()
        let manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
        try await manager.addSubscription(url: Self.feedURL)
        try commitAndReload(manager)
        XCTAssertEqual(manager.subscriptions.count, 1, "precondition: subscribed")
        // An earlier sync pushed the add and the server confirmed it. Still pending, the show would be a local re-add the
        // removal does not touch, which is a different case from "unsubscribed on another device".
        manager.clearPendingSubscriptionAdd(Self.feedURL)
        fetcher.reset()

        let client = MockSyncClientForServerDelta()
        await client.setDelta(add: [], remove: [Self.feedURL])
        manager.setSyncClient(client, deviceId: "test-device")
        _ = try await manager.syncSubscriptions()
        try commitAndReload(manager)

        XCTAssertEqual(fetcher.invalidated, [Self.feedURL], """
            A server-driven unsubscribe deletes this feed's episodes, so its validator \
            now vouches for content the store does not have. Left standing, the \
            re-subscribe that arrives from the server later answers 304 and is dropped \
            silently. Invalidated: \(fetcher.invalidated)
            """)
    }

    /// The addition half, and the one that actually loses the podcast. A server-driven
    /// add has no local copy of the feed by definition, so it must never send
    /// `If-None-Match` — whatever a previous subscription, a crash or another profile
    /// left in the validator store.
    func test_serverDrivenAddition_invalidatesBeforeItFetches() async throws {
        let fetcher = RecordingFeedFetcher()
        let manager = PodcastManager(modelContext: context, feedFetcher: fetcher)

        let client = MockSyncClientForServerDelta()
        await client.setDelta(add: [Self.feedURL], remove: [])
        manager.setSyncClient(client, deviceId: "test-device")
        _ = try await manager.syncSubscriptions()

        XCTAssertEqual(fetcher.calls.first, .invalidate(Self.feedURL), """
            The drop has to happen before the fetch it is protecting. A conditional \
            request here answers 304, `fetchFeed` returns nil, and the podcast is \
            skipped with nothing logged to the user. Calls: \(fetcher.calls)
            """)
    }
}

// MARK: - Server-delta stub

/// `MockSyncClientForDeletion` hardcodes `remove: []`, so these tests need a client that
/// can express both halves of a delta.
actor MockSyncClientForServerDelta: SyncClient {
    private var add: [String] = []
    private var remove: [String] = []

    func setDelta(add: [String], remove: [String]) {
        self.add = add
        self.remove = remove
    }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }

    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: add, remove: remove, timestamp: 1000)
    }

    // MARK: Unused protocol stubs
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    var supportsQueueSync: Bool { false }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    var supportsSettingsSync: Bool { false }
}

// MARK: - Stubs

/// A `FeedFetching` that records the order of what it was asked to do.
///
/// `invalidateValidators` is implemented here rather than inherited from the
/// protocol extension's no-op, which is the point: if the production signature ever
/// drifts from the requirement, the call falls to the default and `invalidated`
/// stays empty — the `syncclient-witness-signatures-must-match` failure, caught as a
/// red test instead of as feeds that quietly stop updating.
private final class RecordingFeedFetcher: FeedFetching, @unchecked Sendable {
    enum Call: Equatable {
        case fetch(String)
        case invalidate(String)
    }

    private let lock = NSLock()
    private var _calls: [Call] = []

    var calls: [Call] {
        lock.lock(); defer { lock.unlock() }
        return _calls
    }

    var invalidated: [String] {
        calls.compactMap { if case .invalidate(let url) = $0 { return url } else { return nil } }
    }

    func reset() {
        lock.lock(); _calls = []; lock.unlock()
    }

    func invalidateValidators(for urls: [String]) async {
        lock.withLock { _calls.append(contentsOf: urls.map { .invalidate($0) }) }
    }

    func fetchFeed(
        url feedUrl: String,
        authHeader: String?
    ) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
        lock.withLock { _calls.append(.fetch(feedUrl)) }
        return try RSSService.parseFeedData(Data(SubscriptionValidatorLifecycleTests.feedBody.utf8))
    }
}

/// Behaves like a real conditional server: answers 304 when the request carries the
/// matching `If-None-Match`, 200 with the body otherwise. `RSSStubProtocol` always
/// answers 200, which is exactly the case that cannot reproduce this bug.
final class ConditionalStubProtocol: URLProtocol {
    nonisolated(unsafe) static var body = Data()
    nonisolated(unsafe) static var etag: String?
    nonisolated(unsafe) static var requests: [URLRequest] = []

    static func reset() {
        body = Data()
        etag = nil
        requests = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requests.append(request)

        let matched = Self.etag != nil && request.value(forHTTPHeaderField: "If-None-Match") == Self.etag
        let status = matched ? 304 : 200
        var headers: [String: String] = [:]
        if !matched, let etag = Self.etag { headers["ETag"] = etag }

        let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                       httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !matched { client?.urlProtocol(self, didLoad: Self.body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
