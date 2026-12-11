import XCTest
import SwiftData
@testable import YourPods

/// The foreground scenePhase-active handler used to build a
/// guid → policy dictionary by walking EVERY episode of every override
/// podcast on every foreground, even though `DownloadManager.cleanupExpiredDownloads`
/// only ever consults the handful of guids in `playedDates`
/// (see `YourPodsApp.swift` and `DownloadManager.swift:242-249`).
///
/// `PodcastManager.downloadCleanupPolicyOverrides(forGuids:)` replaces that
/// walk: it resolves ONLY the requested guids (typically
/// `downloadManager.playedDates.keys` — a small set), and skips all episode
/// work entirely when no subscription carries an override (the overwhelmingly
/// common case).
///
/// A closure-based per-guid fetch (the obvious alternative) is
/// rejected: `Episode.guid` is not indexed, so each such fetch is an
/// unindexed full-table scan — a per-guid closure would run one scan PER
/// played-download guid, which is strictly worse than the single batched
/// fetch here.
@MainActor
final class DownloadCleanupPolicyResolutionTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!

    private let testProfileId = "test-profile-cleanup-policy"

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
            "episodeActionMap",
            "syncConflictCounts",
            "serverProfiles"
        ]
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Helpers

    /// Insert a podcast (optionally with a per-podcast download-cleanup
    /// override) and associate it with the active test profile.
    @discardableResult
    private func insertSubscribedPodcast(
        url: String,
        title: String = "Test Podcast",
        overridePolicy: DownloadCleanupPolicy? = nil,
        episodeGuids: [String]
    ) -> Podcast {
        let podcast = Podcast(url: url, title: title)
        if let overridePolicy {
            var settings = PodcastSettings()
            settings.downloadCleanupPolicy = overridePolicy
            podcast.settings = settings
        }
        context.insert(podcast)

        for guid in episodeGuids {
            let episode = Episode(guid: guid, title: "Episode \(guid)", podcast: podcast)
            context.insert(episode)
        }

        try! context.save()
        manager.associateWithCurrentProfile(url: url)
        manager.loadSubscriptions()
        return podcast
    }

    /// Insert a podcast WITHOUT associating it with the active profile —
    /// simulates a Podcast row that exists in the store but belongs to a
    /// different profile (or was left behind by a profile switch).
    @discardableResult
    private func insertUnassociatedPodcast(
        url: String,
        title: String = "Other-Profile Podcast",
        overridePolicy: DownloadCleanupPolicy? = nil,
        episodeGuids: [String]
    ) -> Podcast {
        let podcast = Podcast(url: url, title: title)
        if let overridePolicy {
            var settings = PodcastSettings()
            settings.downloadCleanupPolicy = overridePolicy
            podcast.settings = settings
        }
        context.insert(podcast)

        for guid in episodeGuids {
            let episode = Episode(guid: guid, title: "Episode \(guid)", podcast: podcast)
            context.insert(episode)
        }

        try! context.save()
        // Deliberately: no associateWithCurrentProfile, no loadSubscriptions.
        return podcast
    }

    // MARK: - Fast path: no override anywhere

    func test_returnsEmpty_whenNoSubscriptionHasOverride() {
        insertSubscribedPodcast(url: "https://a.example/feed", episodeGuids: ["ep-1", "ep-2", "ep-3"])
        insertSubscribedPodcast(url: "https://b.example/feed", episodeGuids: ["ep-4", "ep-5"])

        let result = manager.downloadCleanupPolicyOverrides(forGuids: ["ep-1", "ep-4"])

        XCTAssertEqual(result, [:], "No podcast has an override — every guid should fall back to the global policy")
    }

    func test_returnsEmpty_whenRequestedGuidsIsEmpty() {
        insertSubscribedPodcast(
            url: "https://a.example/feed",
            overridePolicy: .oncePlayed,
            episodeGuids: ["ep-1"]
        )

        let result = manager.downloadCleanupPolicyOverrides(forGuids: [])

        XCTAssertEqual(result, [:], "Empty guid request must short-circuit to no work")
    }

    // MARK: - Slow path: resolves only the requested guids

    func test_resolvesOverride_forRequestedGuidBelongingToOverridePodcast() {
        insertSubscribedPodcast(
            url: "https://override.example/feed",
            overridePolicy: .oncePlayed,
            episodeGuids: ["played-1", "played-2"]
        )

        let result = manager.downloadCleanupPolicyOverrides(forGuids: ["played-1"])

        XCTAssertEqual(result, ["played-1": .oncePlayed])
    }

    func test_omitsGuid_belongingToNonOverridePodcast_evenWhenAnotherPodcastHasOverride() {
        insertSubscribedPodcast(
            url: "https://override.example/feed",
            overridePolicy: .oncePlayed,
            episodeGuids: ["override-ep"]
        )
        insertSubscribedPodcast(
            url: "https://plain.example/feed",
            episodeGuids: ["plain-ep"]
        )

        let result = manager.downloadCleanupPolicyOverrides(forGuids: ["override-ep", "plain-ep"])

        XCTAssertEqual(result, ["override-ep": .oncePlayed], "plain-ep's podcast has no override — must fall back to global, i.e. be absent from the dict")
    }

    func test_resolvesOnlyRequestedGuids_notEveryEpisodeOfTheOverridePodcast() {
        // A large override podcast — regression guard for the O(episodes) walk
        // this fix removes: only the two requested guids may appear, never the
        // other 48 episodes that happen to share the override policy.
        let manyGuids = (1...50).map { "bulk-ep-\($0)" }
        insertSubscribedPodcast(
            url: "https://bulk.example/feed",
            overridePolicy: .afterOneWeek,
            episodeGuids: manyGuids
        )

        let result = manager.downloadCleanupPolicyOverrides(forGuids: ["bulk-ep-3", "bulk-ep-40"])

        XCTAssertEqual(result, ["bulk-ep-3": .afterOneWeek, "bulk-ep-40": .afterOneWeek])
    }

    // MARK: - Profile scoping parity (the trap: episodes(withGuids:) is store-wide, not profile-scoped)

    func test_ignoresOverride_fromPodcastOutsideActiveProfile() {
        // Active-profile podcast DOES have an override (so the fast-path guard
        // doesn't short-circuit before we can prove the profile filter works).
        insertSubscribedPodcast(
            url: "https://active.example/feed",
            overridePolicy: .oncePlayed,
            episodeGuids: ["active-ep"]
        )
        // This podcast is NOT part of the active profile's subscriptions, but
        // its episode's guid is still requested (e.g. a lingering downloaded
        // file from before a profile switch). The old code, which only ever
        // walked `podcastManager.subscriptions`, would never have seen this
        // podcast's override — parity requires the same here.
        insertUnassociatedPodcast(
            url: "https://other-profile.example/feed",
            overridePolicy: .never,
            episodeGuids: ["foreign-ep"]
        )

        let result = manager.downloadCleanupPolicyOverrides(forGuids: ["active-ep", "foreign-ep"])

        XCTAssertEqual(result, ["active-ep": .oncePlayed], "foreign-ep belongs to a podcast outside the active profile — its override must not apply")
    }

    // MARK: - Tie-break parity (cross-podcast guid collision)

    /// `Episode.guid` has no uniqueness constraint, and RSS `<guid>` is only
    /// guaranteed unique WITHIN a single feed — the same guid can legitimately
    /// exist under two different `Podcast` rows (e.g. two rows for the same
    /// show mid-URL-migration). `DownloadManager.playedDates`/`downloadedFiles`
    /// are keyed by bare guid, so only one policy can win for a shared guid.
    ///
    /// The OLD algorithm was last-writer-wins over `subscriptions` order.
    /// This proves the new one resolves the same winner — not just "probably
    /// fine" but empirically checked against the actual runtime order of
    /// `manager.subscriptions`, whichever podcast that happens to be.
    func test_resolvesLastPodcastInSubscriptionsOrder_whenSameGuidExistsUnderTwoOverridePodcasts() {
        insertSubscribedPodcast(url: "https://dup-a.example/feed", overridePolicy: .never, episodeGuids: ["dup-ep"])
        insertSubscribedPodcast(url: "https://dup-b.example/feed", overridePolicy: .oncePlayed, episodeGuids: ["dup-ep"])

        // Determine the expected winner from the actual runtime order of
        // `subscriptions` — the same order the OLD algorithm iterated to
        // apply its own last-writer-wins tie-break — rather than assuming
        // insertion order is preserved.
        let order = manager.subscriptions.map(\.url)
        guard let indexA = order.firstIndex(of: "https://dup-a.example/feed"),
              let indexB = order.firstIndex(of: "https://dup-b.example/feed") else {
            return XCTFail("both podcasts must be present in subscriptions")
        }
        let expectedPolicy: DownloadCleanupPolicy = indexB > indexA ? .oncePlayed : .never

        let result = manager.downloadCleanupPolicyOverrides(forGuids: ["dup-ep"])

        XCTAssertEqual(result["dup-ep"], expectedPolicy, "must match the old algorithm's last-writer-wins-over-subscriptions-order tie-break")
    }
}
