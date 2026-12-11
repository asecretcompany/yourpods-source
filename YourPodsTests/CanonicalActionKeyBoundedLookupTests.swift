import XCTest
import SwiftData
@testable import YourPods

/// Semantics of the bounded canonical-key lookup that replaces the whole-library index
/// build on the single-action paths.
///
/// **Why this exists.** The 26.9.0 scene-create watchdog kill (0x8BADF00D)
/// came from `enqueueOutboxAction` building an index of the ENTIRE library to
/// canonicalize ONE action's key. `buildEpisodeIndex()` walks
/// `subscriptions × podcast.episodes`, and every `podcast.episodes` access is a SwiftData
/// to-many fault — one fetch per podcast, materializing every `Episode` row. That sits on
/// the highest-frequency push path in the app: a 5s timer calls
/// `PlayerManager.syncProgress()`, which pushes every `syncInterval` for the length of a
/// playback session. `EpisodeActionSyncService` is `@MainActor`, and an unstructured
/// `Task {}` inside a `@MainActor` method inherits the actor, so the whole traversal ran
/// on the main thread. After 18 hours of background playback the watchdog caught it
/// mid-fetch and killed the app.
///
/// **What these tests pin.** The SEMANTICS: the bounded lookup must agree with the
/// index-based one on every case, including the scoping subtlety that the index only ever
/// covers episodes reached through `subscriptions` — a bare `FetchDescriptor<Episode>`
/// also sees unsubscribed (and other-profile) episodes, the same hazard called out at
/// `EpisodeDetailSheetHelper.swift:109`.
///
/// `MainActorLibraryTraversalGuardTests` pins the STRUCTURE — that the hot paths no longer
/// call the index build at all. A unit test cannot reproduce a 30-second wall-clock
/// watchdog, so a source scan is the only enforcement that actually runs, same rationale
/// as `AVAssetSyncAccessGuardTests`.
@MainActor
final class CanonicalActionKeyBoundedLookupTests: XCTestCase {

    /// Box so the injected `subscriptionsProvider` can see podcasts appended after the
    /// service is constructed (the large-library scenario grows the list).
    private final class SubscriptionsBox {
        var podcasts: [Podcast] = []
    }

    private var container: ModelContainer!
    private var context: ModelContext!
    private var box: SubscriptionsBox!
    private var service: EpisodeActionSyncService!
    private var outboxURL: URL!

    private let subscribedGuid = "sub-ep-guid"
    private let subscribedUrl = "https://example.com/subscribed.mp3"
    private let unsubscribedGuid = "unsub-ep-guid"
    private let unsubscribedUrl = "https://example.com/unsubscribed.mp3"

    override func setUp() async throws {
        try await super.setUp()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        box = SubscriptionsBox()

        let subscribed = Podcast(url: "https://example.com/subscribed-feed", title: "Subscribed")
        context.insert(subscribed)
        context.insert(Episode(
            guid: subscribedGuid,
            title: "Subscribed episode",
            audioUrl: subscribedUrl,
            podcast: subscribed
        ))
        box.podcasts = [subscribed]

        // Present in the store, deliberately absent from `subscriptionsProvider`. The
        // index only indexes episodes reached through `subscriptions`, so a bounded
        // lookup that trusted a bare fetch would wrongly resolve this one.
        let unsubscribed = Podcast(url: "https://example.com/unsubscribed-feed", title: "Unsubscribed")
        context.insert(unsubscribed)
        context.insert(Episode(
            guid: unsubscribedGuid,
            title: "Unsubscribed episode",
            audioUrl: unsubscribedUrl,
            podcast: unsubscribed
        ))
        try! context.save()

        outboxURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("canonical-key-\(UUID().uuidString).json")

        let box = self.box!
        service = EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { box.podcasts },
            syncClientProvider: { nil },
            profileIdProvider: { "test-canonical-key" },
            deviceIdProvider: { "test-device-canonical-key" },
            outboxFileURL: outboxURL
        )
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: outboxURL)
        service = nil
        box = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func action(guid: String?, episodeUrl: String) -> EpisodeAction {
        EpisodeAction(
            podcast: "https://example.com/subscribed-feed",
            episode: episodeUrl,
            guid: guid,
            action: "play",
            timestamp: 1_700_000_000,
            position: 42,
            started: 0,
            total: 3600,
            device: "test-device-canonical-key"
        )
    }

    // MARK: - Equivalence with the index-based lookup

    /// The bounded lookup must return exactly what the index-based one returns, for every
    /// shape of action the push paths produce. Asserted as a differential test rather than
    /// only against hard-coded expectations: the index-based implementation is the
    /// contract, and this is what proves the cheap path did not quietly change behaviour.
    func test_boundedLookup_matchesIndexBasedLookup_acrossKeyResolutionCases() {
        let cases: [(name: String, guid: String?, url: String, expected: String)] = [
            ("guid of a subscribed episode resolves to that guid",
             subscribedGuid, "https://example.com/unrelated.mp3", subscribedGuid),

            ("no guid, audio URL of a subscribed episode resolves to that episode's guid",
             nil, subscribedUrl, subscribedGuid),

            ("a known guid wins over a URL pointing at a different episode",
             subscribedGuid, unsubscribedUrl, subscribedGuid),

            ("EDGE: an episode in the store but NOT subscribed is not a local match",
             nil, unsubscribedUrl, unsubscribedUrl),

            ("EDGE: unknown guid and unknown URL falls back to the guid",
             "no-such-guid", "https://example.com/unknown.mp3", "no-such-guid"),

            ("EDGE: no guid and unknown URL falls back to the URL",
             nil, "https://example.com/unknown.mp3", "https://example.com/unknown.mp3"),
        ]

        for testCase in cases {
            let action = action(guid: testCase.guid, episodeUrl: testCase.url)
            let viaIndex = service.canonicalActionKey(for: action, index: service.buildEpisodeIndex())
            let bounded = service.canonicalActionKey(for: action)

            XCTAssertEqual(bounded, testCase.expected, "bounded lookup — \(testCase.name)")
            XCTAssertEqual(bounded, viaIndex,
                           "bounded lookup must agree with the index-based one — \(testCase.name)")
        }
    }

    /// EDGE: two episodes share an audio URL, only one of them subscribed.
    ///
    /// The unsubscribed row is inserted FIRST, deliberately: fetch order follows insertion,
    /// so an unscoped lookup that simply took the first candidate would return the shadow
    /// here. Written the other way round this test passes whether or not the scoping works
    /// — verified by mutation: with the subscription filter dropped, the reversed
    /// version stayed green and only this ordering caught it.
    func test_boundedLookup_ignoresUnsubscribedEpisodeSharingAnAudioUrl() {
        let sharedUrl = "https://example.com/shared-audio.mp3"

        let shadow = Podcast(url: "https://example.com/shadow-feed", title: "Shadow")
        context.insert(shadow)
        context.insert(Episode(
            guid: "shadow-guid",
            title: "Unsubscribed episode sharing the URL",
            audioUrl: sharedUrl,
            podcast: shadow
        ))
        try! context.save()

        let owner = box.podcasts[0]
        context.insert(Episode(
            guid: "owner-guid",
            title: "Subscribed episode sharing the URL",
            audioUrl: sharedUrl,
            podcast: owner
        ))
        try! context.save()

        let action = action(guid: nil, episodeUrl: sharedUrl)
        XCTAssertEqual(service.canonicalActionKey(for: action), "owner-guid",
                       "the subscribed episode owns the URL — the unsubscribed shadow must not win")
        XCTAssertEqual(service.canonicalActionKey(for: action),
                       service.canonicalActionKey(for: action, index: service.buildEpisodeIndex()))
    }

    // MARK: - Scale

    /// Scenario: resolution still works in a library big enough that walking it is the bug.
    /// The episode looked up lives in the last podcast of the list, so a lookup that
    /// depended on traversal order rather than a fetch would surface here.
    func test_Scenario_resolvesKeyInALargeLibrary() {
        let podcastCount = 25
        let episodesPerPodcast = 40

        for podcastIndex in 0..<podcastCount {
            let podcast = Podcast(url: "https://example.com/bulk-\(podcastIndex)", title: "Bulk \(podcastIndex)")
            context.insert(podcast)
            for episodeIndex in 0..<episodesPerPodcast {
                context.insert(Episode(
                    guid: "bulk-\(podcastIndex)-\(episodeIndex)",
                    title: "Bulk episode \(podcastIndex)-\(episodeIndex)",
                    audioUrl: "https://example.com/bulk-\(podcastIndex)-\(episodeIndex).mp3",
                    podcast: podcast
                ))
            }
            box.podcasts.append(podcast)
        }
        try! context.save()

        let lastGuid = "bulk-\(podcastCount - 1)-\(episodesPerPodcast - 1)"
        let lastUrl = "https://example.com/\(lastGuid).mp3"

        XCTAssertEqual(service.canonicalActionKey(for: action(guid: lastGuid, episodeUrl: lastUrl)),
                       lastGuid)
        XCTAssertEqual(service.canonicalActionKey(for: action(guid: nil, episodeUrl: lastUrl)),
                       lastGuid,
                       "URL-only resolution must find an episode deep in a large library")
    }

    // MARK: - The call sites that caused the crash

    /// `enqueueOutboxAction` is the function the watchdog caught. It must still file the
    /// action under the canonical key — the bounded lookup is a cost change, not a
    /// behaviour change.
    func test_enqueueOutboxAction_filesUnderCanonicalKey_whenActionCarriesNoGuid() {
        let key = service.enqueueOutboxAction(action(guid: nil, episodeUrl: subscribedUrl))

        XCTAssertEqual(key, subscribedGuid,
                       "a URL-only action must be filed under the local episode's guid")
        XCTAssertEqual(service.getLatestAction(for: subscribedGuid)?.position, 42)
    }

    /// The other single-action call site, same contract.
    func test_sendActionLocally_filesUnderCanonicalKey_whenActionCarriesNoGuid() {
        service.sendActionLocally(action(guid: nil, episodeUrl: subscribedUrl))

        XCTAssertEqual(service.getLatestAction(for: subscribedGuid)?.position, 42,
                       "a URL-only action must be filed under the local episode's guid")
    }
}
