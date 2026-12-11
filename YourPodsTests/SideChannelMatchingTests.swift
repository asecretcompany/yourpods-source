import XCTest
import SwiftData
@testable import YourPods

/// The completed / uncompleted / hidden side-channels must find the episode they name.
///
/// `parseRecentResponse` keys every one of them as `episodeGuid ?? episodeUrl` — the URL
/// is the documented fallback for a row the server holds without a GUID, which is what web
/// and the gPodder bridge write. All three appliers then matched strictly on
/// `episode.guid == key`.
///
/// So for those rows the key is an **audio URL** being compared against local **GUIDs**,
/// which never matches. Not "sometimes": a NULL-guid completion is dropped **100%** of the
/// time, silently, and the server considers it delivered.
///
/// The repo already knows how to match these — `lookupDevicePosition` tries guid, then
/// lower-cased guid, then audio URL, and the case-insensitive step exists because
/// UUID-style GUIDs come back from some servers in a different case than the feed wrote
/// them (RFC 4122 says they are case-insensitive). The side-channels never got the same
/// treatment.
@MainActor
final class SideChannelMatchingTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var service: EpisodeActionSyncService!

    private var podcast: Podcast!

    private let guidEpisodeGuid = "4C2C0FCE-1E3D-4F6B-9A11-B0D2E3F4A5B6"
    private let guidEpisodeUrl = "https://cdn.example.com/guid-ep.mp3"
    private let urlOnlyGuid = "url-only-ep-guid"
    private let urlOnlyUrl = "https://cdn.example.com/url-only-ep.mp3"

    override func setUp() async throws {
        try await super.setUp()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext

        podcast = Podcast(url: "https://feeds.example.com/show.xml", title: "Show")
        context.insert(podcast)
        for (guid, url) in [(guidEpisodeGuid, guidEpisodeUrl), (urlOnlyGuid, urlOnlyUrl)] {
            let ep = Episode(guid: guid, title: "Episode", audioUrl: url,
                             pubDate: Date(), durationSeconds: 1800, podcast: podcast)
            ep.isPlayed = false
            context.insert(ep)
        }
        try! context.save()

        let pod = podcast!
        service = EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [pod] },
            syncClientProvider: { nil },
            profileIdProvider: { "test-side-channel" },
            deviceIdProvider: { "yourpods-iPhone-side" }
        )
    }

    override func tearDown() async throws {
        service = nil
        podcast = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func episode(guid: String) -> Episode? {
        podcast.episodes.first { $0.guid == guid }
    }

    // MARK: - The 100% case

    /// A completion the server holds without a GUID. The key is an audio URL, and matching
    /// it against local GUIDs cannot ever succeed.
    func test_completed_matchesByAudioUrl_whenTheServerHasNoGuid() {
        service.applyCompletedChanges([CompletedStateChange(guid: urlOnlyUrl)])

        XCTAssertEqual(
            episode(guid: urlOnlyGuid)?.isPlayed, true,
            "a NULL-guid completion is keyed by episodeUrl and was matched against local "
            + "GUIDs — dropped 100% of the time, silently, while the server counts it delivered"
        )
    }

    func test_uncompleted_matchesByAudioUrl_whenTheServerHasNoGuid() {
        episode(guid: urlOnlyGuid)?.isPlayed = true
        try! context.save()

        service.applyUncompletedChanges([UncompletedStateChange(guid: urlOnlyUrl)])

        XCTAssertEqual(episode(guid: urlOnlyGuid)?.isPlayed, false)
    }

    func test_hidden_matchesByAudioUrl_whenTheServerHasNoGuid() {
        service.applyHiddenChanges([HiddenStateChange(guid: urlOnlyUrl, hidden: true)], origin: .serverDelta)

        // Asserted through hidden-ness, not through `isPlayed`. Hiding used to
        // mark the episode played, which made the played flag a usable proxy for
        // "the key matched" — it no longer is, and hidden-ness is the state this
        // call actually owns. The key is normalized to the episode's own guid,
        // so every reader (and the un-hide path) can find it.
        XCTAssertTrue(service.isHidden(guid: urlOnlyGuid),
                      "a NULL-guid hide is keyed by episodeUrl; matching it against local "
                      + "GUIDs alone would drop it silently while the server counts it delivered")
        XCTAssertEqual(episode(guid: urlOnlyGuid)?.isPlayed, false,
                       "and it must not forge a play on the way through")
    }

    // MARK: - Case-insensitive GUIDs

    /// RFC 4122 UUIDs are case-insensitive, and some servers hand them back in a different
    /// case than the feed wrote them. `lookupEpisodeMetadata` already compensates; the
    /// side-channels did not, so a completion for a UUID-guid episode could vanish on the
    /// same account that resolves its conflicts correctly.
    func test_completed_matchesGuid_caseInsensitively() {
        service.applyCompletedChanges([CompletedStateChange(guid: guidEpisodeGuid.lowercased())])

        XCTAssertEqual(episode(guid: guidEpisodeGuid)?.isPlayed, true)
    }

    // MARK: - Exact matches still win

    func test_completed_stillMatchesAnExactGuid() {
        service.applyCompletedChanges([CompletedStateChange(guid: guidEpisodeGuid)])

        XCTAssertEqual(episode(guid: guidEpisodeGuid)?.isPlayed, true)
    }

    /// A key that names nothing must change nothing — the fallback widens matching, it does
    /// not make it guess.
    func test_completed_unknownKey_touchesNoEpisode() {
        service.applyCompletedChanges([CompletedStateChange(guid: "https://cdn.example.com/not-mine.mp3")])

        XCTAssertEqual(episode(guid: guidEpisodeGuid)?.isPlayed, false)
        XCTAssertEqual(episode(guid: urlOnlyGuid)?.isPlayed, false)
    }

    /// The URL fallback must not reach across episodes: matching is guid, then case-folded
    /// guid, then audio URL — never a partial or prefix match.
    func test_completed_urlOfOneEpisode_doesNotCompleteAnother() {
        service.applyCompletedChanges([CompletedStateChange(guid: urlOnlyUrl)])

        XCTAssertEqual(episode(guid: guidEpisodeGuid)?.isPlayed, false,
                       "the other episode was completed by a URL that is not its own")
    }

    // MARK: - A whole window at once

    /// Scenario: one pulled window mixes every key shape. Each key resolves on its own rung of the ladder, from the
    /// batched fetches, and a key that names nothing still changes nothing.
    func test_completed_oneWindowOfMixedKeys_resolvesEachOnItsOwnRung() {
        let other = Episode(guid: "plain-guid", title: "Episode", audioUrl: "https://cdn.example.com/plain.mp3",
                            pubDate: Date(), durationSeconds: 1800, podcast: podcast)
        let untouched = Episode(guid: "untouched-guid", title: "Episode", audioUrl: "https://cdn.example.com/untouched.mp3",
                                pubDate: Date(), durationSeconds: 1800, podcast: podcast)
        context.insert(other)
        context.insert(untouched)
        try! context.save()

        service.applyCompletedChanges([
            CompletedStateChange(guid: "plain-guid"),                    // exact GUID
            CompletedStateChange(guid: guidEpisodeGuid.lowercased()),    // case-folded GUID
            CompletedStateChange(guid: urlOnlyUrl),                      // audio URL
            CompletedStateChange(guid: "https://cdn.example.com/nothing.mp3"),
        ])

        XCTAssertEqual(other.isPlayed, true, "exact GUID")
        XCTAssertEqual(episode(guid: guidEpisodeGuid)?.isPlayed, true, "case-folded GUID")
        XCTAssertEqual(episode(guid: urlOnlyGuid)?.isPlayed, true, "audio URL")
        XCTAssertEqual(untouched.isPlayed, false, "a key that names nothing changes nothing")
    }

    /// The audio-URL rung of the batch is ONE set-membership fetch the store accepts. `nil` would mean the predicate
    /// threw and every URL-keyed row silently fell back to a fetch per key.
    func test_batchedAudioUrlFetch_isAcceptedByTheStore_andScopedToSubscriptions() throws {
        let stranger = Podcast(url: "https://feeds.example.com/unsubscribed.xml", title: "Unsubscribed")
        context.insert(stranger)
        context.insert(Episode(guid: "stranger-guid", title: "Episode", audioUrl: "https://cdn.example.com/stranger.mp3",
                               pubDate: Date(), durationSeconds: 1800, podcast: stranger))
        try context.save()

        let found = try XCTUnwrap(service.subscribedEpisodes(forAudioUrls: [
            urlOnlyUrl, "https://cdn.example.com/stranger.mp3", "https://cdn.example.com/nothing.mp3",
        ]), "the store rejected the set-membership predicate")

        XCTAssertEqual(found.mapValues(\.guid), [urlOnlyUrl: urlOnlyGuid],
                       "only an episode reached through `subscriptions` counts")
    }

    // MARK: - A GUID two subscribed shows share

    /// Scenario: shows A and B, subscribed in that order, both carry an episode with GUID "1" (feeds number their items;
    /// an ad-free feed repeats the free feed's GUIDs). A side-channel row keyed "1" belongs to the show that had it
    /// first: with last-wins, subscribing to B would move A's history onto B.
    func test_sharedGuid_appliesToTheFirstSubscribedShow_onEveryChannel() {
        let showA = Podcast(url: "https://feeds.example.com/a.xml", title: "A")
        let showB = Podcast(url: "https://feeds.example.com/b.xml", title: "B")
        context.insert(showA)
        context.insert(showB)
        let inA = Episode(guid: "1", title: "A1", audioUrl: "https://cdn.example.com/a1.mp3",
                          pubDate: Date(), durationSeconds: 1800, podcast: showA)
        let inB = Episode(guid: "1", title: "B1", audioUrl: "https://cdn.example.com/b1.mp3",
                          pubDate: Date(), durationSeconds: 1800, podcast: showB)
        context.insert(inA)
        context.insert(inB)
        try! context.save()
        let shared = EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [showA, showB] },
            syncClientProvider: { nil },
            profileIdProvider: { "test-side-channel-shared" },
            deviceIdProvider: { "yourpods-iPhone-side" }
        )

        XCTAssertEqual(shared.episodesForSideChannelKeys(["1"])["1"]?.title, "A1", "a window's keys: first subscribed wins")
        shared.applyCompletedChanges([CompletedStateChange(guid: "1")])

        XCTAssertEqual(inA.isPlayed, true, "the row lands on the show subscribed first")
        XCTAssertEqual(inB.isPlayed, false, "and never on the show subscribed after it")

        inB.isPlayed = true
        shared.applyUncompletedChanges([UncompletedStateChange(guid: "1")])
        XCTAssertEqual(inA.isPlayed, false, "un-completed: the first subscribed")
        XCTAssertEqual(inB.isPlayed, true, "un-completed: the later show is untouched")
    }
}
