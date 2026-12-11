import XCTest
import SwiftData
@testable import YourPods

/// `itunes:new-feed-url` migration, and the one way it can lose a podcast.
///
/// When a feed declares a new URL, `refreshAllFeeds` renames the local `Podcast`
/// and then pushed the rename to the server from a detached, unawaited
/// `Task { _ = try? await client.pushSubscriptions(...) }`. `try?` swallows the
/// failure and nothing retries it, so a push that loses — offline, an expired
/// token, a `BGAppRefreshTask` cancelled a moment later — leaves the two sides
/// permanently disagreeing: the server still lists the old URL, the device lists
/// the new one.
///
/// The next subscription sync then reads that as a deletion from another device.
/// `newUrl` is local, absent from the server, and not a pending add — so it is
/// disassociated from the profile and the podcast disappears from the library.
///
/// The pending-add / pending-removal queues already exist for exactly this: they
/// are durable, retried every cycle, cleared only on a confirmed push, and they
/// are what Step 5b consults before deleting anything.
@MainActor
final class FeedURLMigrationDurabilityTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var fetcher: MigratingFeedFetcher!

    private let testProfileId = "test-profile-feed-migration"
    private let oldUrl = "https://old-host.example.com/feed"
    private let newUrl = "https://new-host.example.com/feed"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")

        fetcher = MigratingFeedFetcher(from: oldUrl, to: newUrl)
        manager = PodcastManager(modelContext: context, feedFetcher: fetcher)

        let podcast = Podcast(url: oldUrl, title: "Moving Show")
        context.insert(podcast)
        try! context.save()
        manager.associateWithCurrentProfile(url: oldUrl)
        manager.loadSubscriptions()
        XCTAssertEqual(manager.subscriptions.count, 1, "precondition")
    }

    override func tearDown() async throws {
        clearTestDefaults()
        manager = nil
        fetcher = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        for key in ["activeProfileId",
                    "subscriptionUrls_\(testProfileId)",
                    "pendingSubscriptionAdds_\(testProfileId)",
                    "pendingSubscriptionFetches_\(testProfileId)",
                    "pendingSubscriptionRemovals_\(testProfileId)",
                    "automaticGroupAssignments_\(testProfileId)", "podcastGroups_\(testProfileId)"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    func test_refreshAllFeeds_whenAFeedDeclaresANewUrl_queuesTheRenameDurably() async {
        _ = await manager.refreshAllFeeds()

        XCTAssertEqual(manager.subscriptions.first?.url, newUrl,
                       "precondition: the local rename still happens")

        XCTAssertTrue(
            manager.pendingSubscriptionAdds().contains(newUrl),
            """
            The new URL has to sit in the pending-add queue until the server confirms it. \
            Until it does, Step 5b of subscription sync sees a local URL the server does \
            not have and treats it as a deletion from another device — the podcast vanishes.
            """
        )
        XCTAssertTrue(
            manager.pendingSubscriptionRemovals().contains(oldUrl),
            """
            The old URL has to be queued for removal and retried. A fire-and-forget push \
            that failed left the server advertising a feed this device no longer has, and \
            the bounce-back guard is what stops it being re-added.
            """
        )
    }

    func test_refreshAllFeeds_movesTheStarterTokenAndRecentLimitWithTheFeed() async throws {
        let suite = "FeedURLMigrationDurabilityTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        manager.settingsManager = settings
        settings.setRecentlyUpdatedLimitOverride(5, for: oldUrl)
        let show = try XCTUnwrap(manager.subscriptions.first)
        show.categories = ["Science"]
        XCTAssertTrue(manager.fileNewPodcast(show))
        let marker = try XCTUnwrap(starterAssignments()[oldUrl])

        _ = await manager.refreshAllFeeds()

        XCTAssertEqual(manager.subscriptions.first?.url, newUrl)
        XCTAssertEqual(try starterAssignments()[newUrl], marker, "this is the same automatic assignment and token")
        XCTAssertNil(try starterAssignments()[oldUrl])
        XCTAssertEqual(settings.recentlyUpdatedLimitOverride(for: newUrl), 5)
        XCTAssertNil(settings.recentlyUpdatedLimitOverride(for: oldUrl))
    }

    private func starterAssignments() throws -> [String: [String: String]] {
        let data = UserDefaults.standard.data(forKey: "automaticGroupAssignments_\(testProfileId)")
        guard let data else { return [:] }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: [String: String]])
    }

    /// The server's batched add fails a whole chunk on an address over `FeedURLLimit`, and
    /// `pushSubscriptions` leaves such an address out. Queued anyway, the rename would count as pushed and Step 5b
    /// would then drop the podcast from the library. So a feed that moves to one stays at its old address.
    func test_refreshAllFeeds_whenTheNewUrlIsOverTheLimit_keepsTheOldUrlAndQueuesNothing() async {
        let overLimit = "https://new-host.example.com/" + String(repeating: "a", count: FeedURLLimit.maxBytes)
        XCTAssertFalse(FeedURLLimit.isAcceptable(overLimit), "precondition")
        fetcher = MigratingFeedFetcher(from: oldUrl, to: overLimit)
        manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
        manager.loadSubscriptions()
        XCTAssertEqual(manager.subscriptions.first?.url, oldUrl, "precondition")

        _ = await manager.refreshAllFeeds()

        XCTAssertEqual(manager.subscriptions.first?.url, oldUrl, "the podcast keeps its old address")
        XCTAssertTrue(manager.pendingSubscriptionAdds().isEmpty, "no pending add: \(manager.pendingSubscriptionAdds())")
        XCTAssertTrue(manager.pendingSubscriptionRemovals().isEmpty, "no pending removal: \(manager.pendingSubscriptionRemovals())")
        XCTAssertFalse(fetcher.invalidated.contains(oldUrl), "no migration happened, so the old validator stays")
    }

    /// A rename leaves the old URL's conditional validator behind.
    ///
    /// Harmless while the cache died with the process; a 30-day resident once it is
    /// persisted. Nothing fetches `oldUrl` again, so the entry is never read and never
    /// refreshed — it simply occupies the store until it ages out, and it does so for
    /// every feed that has ever moved. The same create/destroy question the re-subscribe
    /// regression turned on: the episodes this validator vouched for now live under a
    /// different key, so the claim about them is stale the moment the rename lands.
    func test_refreshAllFeeds_whenAFeedDeclaresANewUrl_dropsTheOldUrlsValidator() async {
        _ = await manager.refreshAllFeeds()

        XCTAssertEqual(manager.subscriptions.first?.url, newUrl, "precondition: the rename landed")
        XCTAssertTrue(fetcher.invalidated.contains(oldUrl), """
            The feed moved and the old URL's validator was left standing. It vouches for \
            episodes that are now filed under \(newUrl), and nothing will ever read or \
            refresh it again — it just sits in the store for 30 days. Invalidated: \
            \(fetcher.invalidated)
            """)
    }

}

// MARK: - Fake

/// Returns a feed that declares `itunes:new-feed-url`.
private final class MigratingFeedFetcher: FeedFetching, @unchecked Sendable {
    private let oldUrl: String
    private let newUrl: String

    /// Recorded rather than inherited from the protocol extension's no-op: if the
    /// production signature ever drifts from the requirement, the call silently falls to
    /// the default and this stays empty — a red test instead of a silent leak.
    private(set) var invalidated: [String] = []

    init(from oldUrl: String, to newUrl: String) {
        self.oldUrl = oldUrl
        self.newUrl = newUrl
    }

    func invalidateValidators(for urls: [String]) async {
        invalidated.append(contentsOf: urls)
    }

    func fetchFeed(
        url feedUrl: String,
        authHeader: String?
    ) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
        var parsed = ParsedPodcast()
        parsed.title = "Moving Show"
        if feedUrl == oldUrl { parsed.newFeedUrl = newUrl }

        var episode = ParsedEpisode()
        episode.guid = "moving-show-ep-1"
        episode.title = "Episode One"
        episode.audioUrl = "https://cdn.example.com/moving-show-1.mp3"
        return (podcast: parsed, episodes: [episode])
    }
}
