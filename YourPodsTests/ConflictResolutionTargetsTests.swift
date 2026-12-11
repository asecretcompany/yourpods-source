import XCTest
import SwiftData
@testable import YourPods

/// A conflict is *detected* against one episode and *resolved* against another.
///
/// The pull loop resolves an action key through `buildEpisodeIndex()` +
/// `resolveEpisode(...)` — exact GUID, then case-insensitive GUID, then the key read
/// as an audio URL, then the action's own audio URL. `resolveConflict` did not: it
/// called `updateEpisodeProgressByGuid`, which compared `guid ==` and nothing else,
/// and `lookupEpisodeMetadata`, which walked `subscriptions` to the *first* match
/// while the index keeps the *last*.
///
/// Two user-visible consequences, both on the gPodder path:
///
/// 1. **The local write silently does nothing.** gpodder.net does not always echo the
///    feed's GUID casing, so a conflict routinely resolves on the case-insensitive
///    rung. `updateEpisodeProgressByGuid` found no episode, wrote nothing, and
///    returned — while steps 5 and 6 still reported the user's choice to the server.
///    The user picks a position, the server takes it, and the episode on this device
///    never moves.
/// 2. **Three answers to "which podcast".** Where one GUID is duplicated across two
///    subscribed podcasts — feed mirrors, a show republished under a network — the
///    sheet showed the index's episode, the local write landed on the first
///    subscription's, and `conflict.podcastUrl` pushed the index's podcast to the
///    server. Local and remote disagreed about which show the position belonged to.
///
/// These assert the invariant rather than a particular winner: whatever episode
/// detection resolves is the episode resolution writes to.
@MainActor
final class ConflictResolutionTargetsTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private let testProfileId = "test-conflict-targets"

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
        for key in ["activeProfileId",
                    "subscriptionUrls_\(testProfileId)",
                    "lastEpisodeActionSync_\(testProfileId)",
                    "episodeActionMap",
                    "syncConflictCounts"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Helpers

    @discardableResult
    private func insertPodcast(url: String, title: String, episodeGuid: String,
                               audioUrl: String, sortOrder: Int = 0) -> Podcast {
        let podcast = Podcast(url: url, title: title)
        // `loadSubscriptions()` sorts by `sortOrder`, and the whole point of the
        // duplicate-GUID case is which end of that order each side walks from — left
        // to chance, the two can coincide and the test proves nothing.
        podcast.sortOrder = sortOrder
        context.insert(podcast)
        let ep = Episode(
            guid: episodeGuid,
            title: "Episode in \(title)",
            audioUrl: audioUrl,
            pubDate: Date(),
            durationSeconds: 3600,
            podcast: podcast
        )
        context.insert(ep)
        try! context.save()
        reloadAllSubscriptions()
        return podcast
    }

    /// `loadSubscriptions()` adopts the whole store into the profile's URL set the
    /// first time it runs against an empty one, and filters by that set every time
    /// after. Inserting a second podcast therefore leaves it *outside* the set and
    /// invisible — which silently reduced the duplicate-GUID fixture below to a single
    /// subscription, where both resolution rules trivially agree. Clearing the set
    /// before each load re-adopts everything now in the store.
    private func reloadAllSubscriptions() {
        UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(testProfileId)")
        manager.loadSubscriptions()
    }

    private func conflict(guid: String, audioUrl: String?, chosen: Int) -> SyncConflict {
        SyncConflict(
            episodeGuid: guid,
            episodeTitle: nil,
            podcastTitle: nil,
            podcastUrl: nil,
            artworkUrl: nil,
            audioUrl: audioUrl,
            localPosition: 10,
            serverPosition: chosen,
            serverTimestamp: Int(Date().timeIntervalSince1970),
            totalDuration: 3600,
            occurrenceCount: 1
        )
    }

    // MARK: - 1. The local write must actually happen

    /// The gpodder.net shape. `resolveConflict` runs its local write, then returns at
    /// `guard let client = syncClient` — no network needed to observe the write.
    func test_resolveConflict_writesTheChosenPosition_whenTheServerGuidDiffersInCase() async {
        insertPodcast(url: "https://example.com/feed.xml", title: "Show",
                      episodeGuid: "abc-123-def", audioUrl: "https://example.com/ep.mp3")

        // `audioUrl: nil` on purpose — with a fallback URL present the audio-URL rung
        // would resolve this and the case-insensitive rung would never be exercised.
        _ = await manager.episodeActionSync.resolveConflict(
            conflict(guid: "ABC-123-DEF", audioUrl: nil, chosen: 1234),
            chosenPosition: 1234
        )

        let episode = try! context.fetch(FetchDescriptor<Episode>()).first
        XCTAssertEqual(episode?.listenedSeconds, 1234, """
            The conflict resolved on the case-insensitive GUID rung, so the exact-match \
            local write found nothing and did nothing — while the user's choice was still \
            reported to the server. The position they picked never reached this device.
            """)
    }

    /// The other rung gpodder.net produces: no usable GUID at all, so the key *is* the
    /// audio URL.
    func test_resolveConflict_writesTheChosenPosition_whenTheKeyIsAnAudioUrl() async {
        insertPodcast(url: "https://example.com/feed.xml", title: "Show",
                      episodeGuid: "guid-not-on-the-wire", audioUrl: "https://example.com/ep.mp3")

        _ = await manager.episodeActionSync.resolveConflict(
            conflict(guid: "https://example.com/ep.mp3", audioUrl: nil, chosen: 900),
            chosenPosition: 900
        )

        let episode = try! context.fetch(FetchDescriptor<Episode>()).first
        XCTAssertEqual(episode?.listenedSeconds, 900,
                       "a conflict keyed by audio URL must still move the episode it names")
    }

    func test_resolveConflict_writesTheChosenPosition_forAnExactGuid() async {
        insertPodcast(url: "https://example.com/feed.xml", title: "Show",
                      episodeGuid: "exact-guid", audioUrl: "https://example.com/ep.mp3")

        _ = await manager.episodeActionSync.resolveConflict(
            conflict(guid: "exact-guid", audioUrl: "https://example.com/ep.mp3", chosen: 555),
            chosenPosition: 555
        )

        let episode = try! context.fetch(FetchDescriptor<Episode>()).first
        XCTAssertEqual(episode?.listenedSeconds, 555, "the ordinary case must keep working")
    }

    // MARK: - 2. Detection and resolution must name the same episode

    /// One GUID, two subscribed podcasts. The assertion is agreement, not a winner:
    /// which of the two owns the duplicate is a pre-existing tie-break, but the sheet,
    /// the local write and the pushed `podcastUrl` all have to mean the same one.
    ///
    /// It also pins the two resolvers to each other. Detection resolves through the
    /// whole-library index; `resolveConflict` resolves through the bounded predicate
    /// ladder, because a single user-tapped conflict must not fault the library. The
    /// two only agree because `firstSubscribed` deliberately mirrors the index's
    /// last-subscribed-wins tie-break — if either side drifts, this goes red.
    func test_resolveConflict_writesToTheSameEpisodeDetectionResolves() async throws {
        insertPodcast(url: "https://a.example.com/feed.xml", title: "Mirror A",
                      episodeGuid: "duplicated-guid", audioUrl: "https://a.example.com/ep.mp3",
                      sortOrder: 0)
        insertPodcast(url: "https://b.example.com/feed.xml", title: "Mirror B",
                      episodeGuid: "duplicated-guid", audioUrl: "https://b.example.com/ep.mp3",
                      sortOrder: 1)

        // Spelled out: `episodeActionSync` is implicitly unwrapped, so binding it
        // without a type gives an Optional.
        let service: EpisodeActionSyncService = manager.episodeActionSync
        let detected = service.resolveEpisode(
            guid: "duplicated-guid",
            audioUrlFallback: nil,
            in: service.buildEpisodeIndex()
        )
        XCTAssertEqual(manager.subscriptions.count, 2,
                       "precondition: both mirrors are subscribed — one of them alone proves nothing")
        let expected = try XCTUnwrap(detected, "precondition: detection resolves the duplicate")

        _ = await service.resolveConflict(
            conflict(guid: "duplicated-guid", audioUrl: nil, chosen: 2000),
            chosenPosition: 2000
        )

        XCTAssertEqual(expected.episode.listenedSeconds, 2000, """
            The conflict sheet described \(expected.podcast.title ?? "?") and the push named \
            it too, but the local write walked subscriptions from the other end and moved \
            the other podcast's episode instead.
            """)

        let elsewhere = try! context.fetch(FetchDescriptor<Episode>())
            .filter { $0.persistentModelID != expected.episode.persistentModelID }
        XCTAssertTrue(elsewhere.allSatisfy { $0.listenedSeconds == 0 },
                      "only the resolved episode may move")
    }

    /// An episode nobody is subscribed to must not crash or write anything — the
    /// queue-only path `resolveConflict` still has to fall through to.
    func test_resolveConflict_writesNothing_whenNoSubscribedEpisodeMatches() async {
        insertPodcast(url: "https://example.com/feed.xml", title: "Show",
                      episodeGuid: "some-guid", audioUrl: "https://example.com/ep.mp3")

        _ = await manager.episodeActionSync.resolveConflict(
            conflict(guid: "totally-unknown-guid", audioUrl: nil, chosen: 777),
            chosenPosition: 777
        )

        let episode = try! context.fetch(FetchDescriptor<Episode>()).first
        XCTAssertEqual(episode?.listenedSeconds, 0,
                       "an unresolvable conflict must not move some other episode")
    }

    /// A conflict keyed by an audio URL, for an episode that exists only in Up Next (no subscription), takes its duration from
    /// the queue's row for it. A clip row shares that audio URL and carries the CLIP's duration, so the lookup must see the
    /// episode's own row only: the duration it files is the episode's, never the clip's.
    func test_resolveConflict_queueOnlyEpisode_takesItsDurationFromTheEpisodeRow_notFromAClipRowOfIt() async throws {
        let audio = "https://example.com/queue-only.mp3"
        let clip = try XCTUnwrap(QueueClip(id: "ultra-moment:m1", title: "A moment", startSec: 10, endSec: 121, parts: nil, episodeGuid: "queue-only"))
        // The clip row comes first, so a lookup that reached it would answer from it.
        let clipRow = QueueItem(id: clip.id, title: "Queue only", podcastTitle: "Show", audioUrl: audio, artworkUrl: nil,
                                durationSeconds: 111, positionSeconds: 0, podcastUrl: "https://example.com/feed", pubDate: nil,
                                queueClip: clip)
        let episodeRow = QueueItem(id: "queue-only", title: "Queue only", podcastTitle: "Show", audioUrl: audio, artworkUrl: nil,
                                   durationSeconds: 3600, positionSeconds: 0, podcastUrl: "https://example.com/feed", pubDate: nil)
        manager.episodeActionSync.setQueueItemsProvider { [clipRow, episodeRow] }
        let unknownDuration = SyncConflict(
            episodeGuid: audio, episodeTitle: nil, podcastTitle: nil, podcastUrl: nil, artworkUrl: nil, audioUrl: nil,
            localPosition: 10, serverPosition: 500, serverTimestamp: Int(Date().timeIntervalSince1970),
            totalDuration: nil, occurrenceCount: 1)

        _ = await manager.episodeActionSync.resolveConflict(unknownDuration, chosenPosition: 500)

        // The action the resolution files (a Vault profile has no outbox, but the action map records the same action).
        let uploaded = try XCTUnwrap(manager.episodeActionSync.actionMap.values.first)
        XCTAssertEqual(uploaded.total, 3600, "the episode row's duration, not the clip row's 111")
        XCTAssertEqual(uploaded.position, 500)
    }
}
