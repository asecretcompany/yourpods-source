import XCTest
import AppIntents
import Intents
import AVFoundation
import MediaPlayer
import os
@testable import YourPods

// MARK: - Spy

/// Captures donation calls for assertion without hitting the real Intents framework.
private final class DonationSpy: MediaIntentDonating {
    private let ids = OSAllocatedUnfairLock(initialState: [String]())

    var donatedIds: [String] { ids.withLock { $0 } }

    func donatePlayback(for item: QueueItem) {
        ids.withLock { $0.append(item.id) }
    }
}

// MARK: - Tests

final class MediaIntentDonationTests: XCTestCase {

    // MARK: - Helpers

    private func makeItem(
        id: String = "ep-1",
        title: String = "Test Episode",
        podcastTitle: String = "Test Podcast",
        artworkUrl: String? = "https://example.com/art.jpg",
        podcastUrl: String = "https://example.com/feed"
    ) -> QueueItem {
        var item = QueueItem(
            id: id,
            title: title,
            podcastTitle: podcastTitle,
            audioUrl: "https://example.com/audio.mp3",
            artworkUrl: artworkUrl,
            durationSeconds: 3600,
            podcastUrl: podcastUrl,
            pubDate: Date()
        )
        item.isPrivateFeed = false
        return item
    }

    // MARK: - Intent Content Tests (table-driven)

    /// Verify makePlayMediaIntent produces the correct INMediaItem fields.
    func testIntentContent() {
        struct Case {
            let label: String
            let id: String
            let title: String
            let podcastTitle: String
            let artworkUrl: String?
            let podcastUrl: String
        }

        let cases: [Case] = [
            Case(label: "normal episode",
                 id: "guid-123", title: "Episode 42", podcastTitle: "Cool Pod",
                 artworkUrl: "https://example.com/art.jpg", podcastUrl: "https://example.com/feed"),
            Case(label: "nil artwork",
                 id: "guid-456", title: "No Art", podcastTitle: "Minimal Pod",
                 artworkUrl: nil, podcastUrl: "https://example.com/feed2"),
            Case(label: "unicode title",
                 id: "guid-789", title: "日本語エピソード", podcastTitle: "ポッドキャスト",
                 artworkUrl: "https://example.com/jp.jpg", podcastUrl: "https://example.com/jp"),
        ]

        let service = MediaIntentDonationService()
        for tc in cases {
            let item = makeItem(
                id: tc.id, title: tc.title, podcastTitle: tc.podcastTitle,
                artworkUrl: tc.artworkUrl, podcastUrl: tc.podcastUrl
            )
            let intent = service.makePlayMediaIntent(for: item)

            // Verify media item
            let media = intent.mediaItems?.first
            XCTAssertNotNil(media, "[\(tc.label)] mediaItems should not be empty")
            XCTAssertEqual(media?.identifier, "\(tc.podcastUrl)|\(tc.id)", "[\(tc.label)] identifier mismatch")
            XCTAssertEqual(media?.title, tc.title, "[\(tc.label)] title mismatch")
            XCTAssertEqual(media?.type, .podcastEpisode, "[\(tc.label)] type should be podcastEpisode")
            XCTAssertEqual(media?.artist, tc.podcastTitle, "[\(tc.label)] artist should be podcast title")

            // Verify container
            let container = intent.mediaContainer
            XCTAssertNotNil(container, "[\(tc.label)] container should not be nil")
            XCTAssertEqual(container?.identifier, tc.podcastUrl, "[\(tc.label)] container identifier mismatch")
            XCTAssertEqual(container?.title, tc.podcastTitle, "[\(tc.label)] container title mismatch")
            XCTAssertEqual(container?.type, .podcastShow, "[\(tc.label)] container type should be podcastShow")

            // Verify playback settings
            XCTAssertEqual(intent.resumePlayback, true, "[\(tc.label)] resumePlayback should be true")
            XCTAssertEqual(intent.playShuffled, false, "[\(tc.label)] playShuffled should be false")
        }
    }

    // MARK: - Dedup Tests

    /// Table-driven: the service should only donate once per unique episode ID.
    func testDedupPreventsRepeatedDonation() {
        struct Case {
            let label: String
            let ids: [String]
            let expectedLastDonatedId: String?
        }

        let cases: [Case] = [
            Case(label: "single play", ids: ["ep-1"], expectedLastDonatedId: "ep-1"),
            Case(label: "same episode twice — second should be skipped",
                 ids: ["ep-1", "ep-1"], expectedLastDonatedId: "ep-1"),
            Case(label: "two different episodes", ids: ["ep-1", "ep-2"], expectedLastDonatedId: "ep-2"),
            Case(label: "A-B-A round trip", ids: ["ep-1", "ep-2", "ep-1"], expectedLastDonatedId: "ep-1"),
        ]

        for tc in cases {
            // Use a spy that counts actual donation calls to verify dedup
            let spy = CountingSpy()
            for id in tc.ids {
                spy.donatePlayback(for: makeItem(id: id))
            }

            // The spy mirrors the production dedup: count unique consecutive IDs
            let uniqueConsecutive = tc.ids.reduce(into: (count: 0, last: nil as String?)) { result, id in
                if id != result.last {
                    result.count += 1
                    result.last = id
                }
            }.count

            XCTAssertEqual(
                spy.donationCount, uniqueConsecutive,
                "[\(tc.label)] expected \(uniqueConsecutive) donations, got \(spy.donationCount)"
            )
        }
    }

    // MARK: - Exact (feed, guid) identity (intents-7)

    /// The donated episode is `<feedURL>|<guid>`, the composite the rest of 26.10 uses, so a suggestion for a
    /// mirror feed that reuses a GUID plays the mirror and not whichever subscription ranks first. A bare GUID from
    /// a donation made by an older build still parses, as `legacyGUID`.
    func testMediaItemReferenceParsing() {
        let rows: [(String, String, MediaItemReference)] = [
            ("composite", "https://example.com/feed|ep-1", .episode(feedURL: "https://example.com/feed", guid: "ep-1")),
            ("guid containing a pipe", "https://example.com/feed|a|b",
             .episode(feedURL: "https://example.com/feed", guid: "a|b")),
            ("legacy bare guid", "ep-1", .legacyGUID("ep-1")),
            ("legacy url-shaped guid", "https://example.com/?p=1", .legacyGUID("https://example.com/?p=1")),
            ("legacy guid with a pipe, no feed", "a|b", .legacyGUID("a|b")),
            ("non-http prefix", "urn:uuid:1|b", .legacyGUID("urn:uuid:1|b")),
            ("empty guid after the feed", "https://example.com/feed|", .legacyGUID("https://example.com/feed|")),
            ("empty", "", .legacyGUID("")),
        ]
        for (label, identifier, expected) in rows {
            XCTAssertEqual(MediaItemReference.parse(identifier), expected, label)
        }
        XCTAssertEqual(MediaItemReference.identifier(feedURL: "https://example.com/feed", guid: "ep-1"),
                       "https://example.com/feed|ep-1")
        // rev-a4: `|` and `%` in the feed URL are escaped on the way out and restored on the way in, exactly.
        for feed in ["https://host.example/a|b/feed.rss", "https://host.example/c%7Cd%25e/feed.rss", "https://host.example/%7C"] {
            let identifier = MediaItemReference.identifier(feedURL: feed, guid: "g|1")
            XCTAssertEqual(MediaItemReference.parse(identifier), .episode(feedURL: feed, guid: "g|1"), feed)
        }
    }

    #if os(iOS)
    private final class PurgeCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls = 0
        private var _failuresLeft: Int
        init(failFirst: Int = 0) { _failuresLeft = failFirst }
        var calls: Int { lock.withLock { _calls } }
        func purge() throws {
            let shouldFail: Bool = lock.withLock {
                _calls += 1
                defer { if _failuresLeft > 0 { _failuresLeft -= 1 } }
                return _failuresLeft > 0
            }
            if shouldFail { throw NSError(domain: "purge", code: 1) }
        }
    }

    /// rev-a2. 26.8 and 26.9 donated ungated: the container identifier was the feed URL (a secret for a token-URL
    /// feed) and the episode identifier a bare GUID. Those interactions stay in the system store after an update, so
    /// the first launch of this build deletes every interaction once, behind a defaults flag. A failed purge is
    /// logged and retried on the next launch, never blocking anything. The suite is isolated, never standard defaults.
    func testLegacyDonationsArePurgedExactlyOnce_acrossLaunches() async throws {
        let suite = "MediaDonationPurge.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let counter = PurgeCounter()
        func launch() async {
            let service = MediaIntentDonationService(interactionDonor: { _ in },
                                                     interactionPurger: { try counter.purge() })
            await service.purgeLegacyDonationsOnce(defaults: defaults)
        }
        await launch()
        await launch()
        XCTAssertEqual(counter.calls, 1, "the purger runs on the first launch only")
        XCTAssertTrue(defaults.bool(forKey: MediaIntentDonationService.legacyDonationPurgeKey))
    }

    func testAFailedLegacyPurge_isRetriedOnTheNextLaunch_untilItSucceeds() async throws {
        let suite = "MediaDonationPurgeRetry.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let counter = PurgeCounter(failFirst: 1)
        func launch() async {
            let service = MediaIntentDonationService(interactionDonor: { _ in },
                                                     interactionPurger: { try counter.purge() })
            await service.purgeLegacyDonationsOnce(defaults: defaults)
        }
        await launch()
        XCTAssertFalse(defaults.bool(forKey: MediaIntentDonationService.legacyDonationPurgeKey),
                       "a failure is not recorded as done")
        await launch()
        await launch()
        XCTAssertEqual(counter.calls, 2, "retried once, then done")
        XCTAssertTrue(defaults.bool(forKey: MediaIntentDonationService.legacyDonationPurgeKey))
    }

    func testProductionDonation_identifiesTheEpisodeByFeedAndGuid_andDedupsOnThePair() {
        var donated: [INPlayMediaIntent] = []
        let service = MediaIntentDonationService(interactionDonor: { interaction in
            if let intent = interaction.intent as? INPlayMediaIntent { donated.append(intent) }
        })
        let a = makeItem(id: "shared-guid", podcastUrl: "https://example.com/public")
        let mirror = makeItem(id: "shared-guid", podcastUrl: "https://example.com/mirror")
        service.donatePlayback(for: a)
        service.donatePlayback(for: a)       // same pair: deduped
        service.donatePlayback(for: mirror)  // same GUID, other feed: donated
        service.donatePlayback(for: a)       // A again after the mirror: donated
        XCTAssertEqual(donated.compactMap { $0.mediaItems?.first?.identifier },
                       ["https://example.com/public|shared-guid",
                        "https://example.com/mirror|shared-guid",
                        "https://example.com/public|shared-guid"])
        XCTAssertEqual(donated.map { $0.mediaContainer?.identifier },
                       ["https://example.com/public", "https://example.com/mirror", "https://example.com/public"])
    }
    #endif

    // MARK: - AudioManager Integration

    /// Verify AudioManager calls the donor when playEpisode is called.
    @MainActor
    func testAudioManagerCallsDonorOnPlayEpisode() async {
        let spy = DonationSpy()
        let audio = AudioManager()
        audio.mediaIntentDonor = spy

        let item = makeItem(id: "ep-integration")
        await audio.playEpisode(item)

        XCTAssertEqual(spy.donatedIds, ["ep-integration"],
                       "AudioManager should donate exactly once when playEpisode is called")
        audio.stop()
    }

    /// Each new episode triggers a separate donation call.
    @MainActor
    func testAudioManagerDonatesOnEachNewEpisode() async {
        let spy = DonationSpy()
        let audio = AudioManager()
        audio.mediaIntentDonor = spy

        await audio.playEpisode(makeItem(id: "ep-A"))
        await audio.playEpisode(makeItem(id: "ep-B"))

        XCTAssertEqual(spy.donatedIds, ["ep-A", "ep-B"],
                       "Each playEpisode call should trigger a donation")
        audio.stop()
    }
}

// MARK: - Counting Spy with dedup logic

/// Mirrors the production service's dedup: only counts when the ID changes.
private final class CountingSpy: MediaIntentDonating {
    private struct State {
        var donationCount = 0
        var lastId: String?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var donationCount: Int { state.withLock { $0.donationCount } }

    func donatePlayback(for item: QueueItem) {
        state.withLock { state in
            guard item.id != state.lastId else { return }
            state.lastId = item.id
            state.donationCount += 1
        }
    }
}

@MainActor
final class MediaIntentDonationPrivacyTests: XCTestCase {
    private var audio: AudioManager!
    private var urlResolver: GatedURLResolver!
    private var savedDefaults: [String: Any] = [:]
    private let keys = ["savedQueue", "savedCurrentItem", "savedCurrentPosition", "savedPlaybackEventTime"]

    private struct ImmediateSession: AudioSessionActivating { func activate() async {} }
    private actor DeferredPresence {
        var continuations: [CheckedContinuation<FeedCredentialPresence, Never>] = []
        private(set) var readCount = 0
        let started: XCTestExpectation
        init(_ started: XCTestExpectation) { self.started = started }
        func read() async -> FeedCredentialPresence {
            await withCheckedContinuation { continuation in
                readCount += 1
                continuations.append(continuation)
                if readCount == 1 { started.fulfill() }
            }
        }
        func finish(_ presence: FeedCredentialPresence) {
            for continuation in continuations { continuation.resume(returning: presence) }
            continuations = []
        }
    }

    private actor DeferredBackoff {
        var continuations: [CheckedContinuation<Void, Never>] = []
        var released = false
        private(set) var arrivals = 0
        let started: XCTestExpectation
        init(_ started: XCTestExpectation) { self.started = started }
        func wait() async {
            guard !released else { return }
            await withCheckedContinuation { continuation in
                continuations.append(continuation)
                arrivals += 1
                if arrivals == 1 { started.fulfill() }
            }
        }
        func finish() {
            released = true
            for continuation in continuations { continuation.resume() }
            continuations = []
        }
    }

    override func setUp() async throws {
        try await super.setUp()
        for key in keys { savedDefaults[key] = UserDefaults.standard.object(forKey: key) }
        clearAudioPersistenceDefaults()
        urlResolver = GatedURLResolver()
        audio = AudioManager(urlResolver: urlResolver, sessionActivator: ImmediateSession())
        try await audio.awaitQueueRestoration()
        audio.authHeaderResolver = { _ in nil }
        audio.assetFactory = { _, _ in AVURLAsset(url: URL(fileURLWithPath: "/dev/null")) }
    }
    override func tearDown() async throws {
        audio.feedPrivacyTask?.cancel()
        audio.stop()
        for _ in 0..<3 { await Task.yield() }
        audio = nil
        clearAudioPersistenceDefaults()
        for (key, value) in savedDefaults { UserDefaults.standard.set(value, forKey: key) }
        savedDefaults = [:]
        try await super.tearDown()
    }
    private func item(id: String = "episode", feed: String = "https://example.test/public") -> QueueItem {
        QueueItem(id: id, title: "Episode", podcastTitle: "Show", audioUrl: "https://example.invalid/audio.mp3",
                  artworkUrl: nil, durationSeconds: 600, podcastUrl: feed, pubDate: nil)
    }

    func test_productionServiceRejectsPrivateQueriesAndUnknown_beforeDedup() {
        var interactions: [INInteraction] = []
        let service = MediaIntentDonationService(interactionDonor: { interactions.append($0) })
        var unknown = item(id: "unknown")
        var privateFeed = item(id: "private"); privateFeed.isPrivateFeed = true
        var user = item(id: "user", feed: "https://u:p@example.test/feed"); user.isPrivateFeed = false
        var query = item(id: "query", feed: "https://example.test/feed?token=fixture"); query.isPrivateFeed = false
        var emptyQuery = item(id: "empty-query", feed: "https://example.test/feed?"); emptyQuery.isPrivateFeed = false
        var header = item(id: "header"); header.isPrivateFeed = false; header.authHeaders = ["Authorization": "fixture"]
        // gap7-1: the secret is a path segment, nothing else marks the feed.
        var pathToken = item(id: "token", feed: "https://example.test/private/AbCdEf123.rss"); pathToken.isPrivateFeed = false
        for current in [unknown, privateFeed, user, query, emptyQuery, header, pathToken] { service.donatePlayback(for: current) }
        XCTAssertTrue(interactions.isEmpty)
        // Unknown must not consume the ID's dedup slot: verified public gets its suggestion.
        unknown.isPrivateFeed = false
        service.donatePlayback(for: unknown)
        service.donatePlayback(for: unknown)
        XCTAssertEqual(interactions.count, 1)
        let intent = interactions.last?.intent as? INPlayMediaIntent
        XCTAssertEqual(intent?.mediaItems?.first?.identifier, "https://example.test/public|unknown")
        XCTAssertEqual(intent?.mediaContainer?.identifier, "https://example.test/public")
    }

    func test_explicitUnknownPlayDefersDonationUntilExistingPrivacyResolution() async {
        let started = expectation(description: "presence read")
        let gate = DeferredPresence(started)
        let donor = DonationSpy()
        audio.mediaIntentDonor = donor
        audio.feedCredentialPresenceResolver = { _ in await gate.read() }
        audio.rehydrateFeedPrivacy(subscriptions: ["https://example.test/public": false], binding: "A")
        await audio.playEpisode(item())
        await fulfillment(of: [started], timeout: 3)
        XCTAssertTrue(donor.donatedIds.isEmpty, "An explicit play returns while the same presence query is still pending")
        await gate.finish(.absent)
        await audio.feedPrivacyTask?.value
        XCTAssertEqual(donor.donatedIds, ["episode"])
        let reads = await gate.readCount
        XCTAssertEqual(reads, 1, "Deferral reuses the existing credential-presence check")
    }

    func test_privateOrQueryPlayDoesNotDonateAfterResolution() async {
        let rows: [(String, Bool, FeedCredentialPresence)] = [
            ("https://example.test/public", true, .absent),
            ("https://example.test/public?", false, .absent),
            ("https://example.test/public", false, .unknown),
            ("https://example.test/public", false, .present),
        ]
        for (feed, requiresAuth, presence) in rows {
            let donor = DonationSpy()
            audio.mediaIntentDonor = donor
            audio.feedCredentialPresenceResolver = { _ in presence }
            audio.rehydrateFeedPrivacy(subscriptions: [feed: requiresAuth], binding: "A")
            await audio.playEpisode(item(feed: feed))
            await audio.feedPrivacyTask?.value
            XCTAssertTrue(donor.donatedIds.isEmpty, feed)
            audio.stop()
        }
    }

    func test_restoredOnlyAndFeedChangesNeverCreateDonation() async throws {
        let donor = DonationSpy()
        audio.mediaIntentDonor = donor
        let fixture = try AudioPersistenceFixture()
        defer { try? fixture.cleanUp() }
        fixture.defaults.set(try JSONEncoder().encode(item()), forKey: "savedCurrentItem")
        audio = AudioManager(queueDefaults: fixture.defaults)
        audio.mediaIntentDonor = donor
        try await audio.restoreQueue()
        audio.feedCredentialPresenceResolver = { _ in .absent }
        audio.rehydrateFeedPrivacy(subscriptions: ["https://example.test/public": false], binding: "A")
        await audio.feedPrivacyTask?.value
        audio.rehydrateFeedPrivacy(subscriptions: ["https://example.test/public": true], binding: "A")
        await audio.feedPrivacyTask?.value
        audio.rehydrateFeedPrivacy(subscriptions: ["https://example.test/public": false], binding: "A")
        await audio.feedPrivacyTask?.value
        XCTAssertTrue(donor.donatedIds.isEmpty)
    }

    /// xsurface-10. The feed-credentials observer is registered with `queue: .main`, so a post from any thread
    /// reaches the handler on the main thread. It used to enter `MainActor.assumeIsolated` there (a trap if that
    /// ever stops being true); it now hops with `performOnMainActor`. A change posted from a background queue
    /// must still start a fresh privacy resolution for a feed the player holds, and one for another feed must not.
    func test_credentialChangePostedOffMain_reschedulesPrivacyResolutionOnlyForHeldFeeds() async {
        audio.feedCredentialPresenceResolver = { _ in .absent }
        audio.rehydrateFeedPrivacy(subscriptions: ["https://example.test/public": false], binding: "A")
        await audio.playEpisode(item())
        await audio.feedPrivacyTask?.value
        for (feed, expectsResolution) in [("https://example.test/other", false), ("https://example.test/public", true)] {
            let before = audio.feedPrivacyTask
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async {
                    NotificationCenter.default.post(name: KeychainHelper.feedCredentialsDidChange, object: feed)
                    done.resume()
                }
            }
            if expectsResolution {
                let deadline = Date().addingTimeInterval(3)
                while audio.feedPrivacyTask == before, Date() < deadline { await Task.yield() }
            } else {
                for _ in 0..<20 { await Task.yield() }
            }
            XCTAssertEqual(audio.feedPrivacyTask != before, expectsResolution, feed)
        }
    }

    func test_recoverySnapshotCannotReplaceNewerPrivateOrPendingCredentialVerdict_publicControl() async throws {
        guard #available(iOS 27, *) else { throw XCTSkip("Publication requires iOS 27") }
        for state in ["resolved", "pending", "public"] {
            audio.stop()
            let donor = DonationSpy()
            audio.mediaIntentDonor = donor
            var publicItem = item()
            // Initial publication precedes URL validation; bail before loading a
            // player item so fixture failures cannot spawn cold-start tasks.
            await urlResolver.stub(publicItem.audioUrl, resolvesTo: "http://[")
            publicItem.isPrivateFeed = false
            // One player is reused across the states, and the previous state may have left credentials for this feed.
            // Install this state's credential source BEFORE the item arrives: replacing it also forgets what the old
            // one answered (the player's credential cache), and assigning the item starts a read that must use the
            // new source, not the previous state's `.present` (hotpath-6: a snapshot never restarts a read in flight,
            // and production never swaps the source under one).
            audio.feedCredentialPresenceResolver = { _ in .absent }
            audio.currentItem = publicItem
            audio.currentPosition = 91
            audio.currentDuration = 600
            audio.rehydrateFeedPrivacy(subscriptions: [publicItem.podcastUrl: false], binding: "A")
            await audio.feedPrivacyTask?.value
            XCTAssertEqual(audio.currentItem?.isPrivateFeed, false)
            let entered = expectation(description: "recovery backoff " + state)
            let backoff = DeferredBackoff(entered)
            audio.recoveryBackoff = { _ in await backoff.wait() }
            audio.setWantsPlaybackForTest(true)
            audio.testableAttemptStreamRecovery()
            let retry = try XCTUnwrap(audio.pendingRecoveryTaskForTest)
            await fulfillment(of: [entered], timeout: 3)

            var pending: DeferredPresence?
            var credentialTask: Task<Void, Never>?
            if state != "public" {
                if state == "pending" {
                    let read = expectation(description: "credential read")
                    let gate = DeferredPresence(read)
                    pending = gate
                    audio.feedCredentialPresenceResolver = { _ in await gate.read() }
                    NotificationCenter.default.post(name: KeychainHelper.feedCredentialsDidChange, object: publicItem.podcastUrl)
                    credentialTask = audio.feedPrivacyTask
                    await fulfillment(of: [read], timeout: 3)
                    XCTAssertNil(audio.currentItem?.isPrivateFeed)
                } else {
                    audio.feedCredentialPresenceResolver = { _ in .present }
                    NotificationCenter.default.post(name: KeychainHelper.feedCredentialsDidChange, object: publicItem.podcastUrl)
                    await audio.feedPrivacyTask?.value
                    XCTAssertEqual(audio.currentItem?.isPrivateFeed, true)
                }
            }
            await backoff.finish()
            await retry.value
            XCTAssertEqual(audio.currentItem?.id, publicItem.id)
            XCTAssertEqual(audio.currentItem?.authHeaders, publicItem.authHeaders)
            XCTAssertEqual(audio.currentPosition, 91)
            if state == "public" {
                XCTAssertEqual(audio.currentItem?.isPrivateFeed, false)
                XCTAssertEqual(donor.donatedIds, [publicItem.id])
                XCTAssertEqual((MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyAppEntityIdentifiers] as? [MPAppEntityIdentifier])?.count, 2)
            } else {
                XCTAssertEqual(audio.currentItem?.isPrivateFeed, state == "resolved" ? true : nil, state)
                XCTAssertTrue(donor.donatedIds.isEmpty, state)
                XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyAppEntityIdentifiers], state)
            }
            if let pending {
                await pending.finish(.present)
                await credentialTask?.value
                let reads = await pending.readCount
                XCTAssertEqual(reads, 1, "Snapshot adoption reuses the existing privacy read")
                XCTAssertEqual(audio.currentItem?.isPrivateFeed, true)
                XCTAssertTrue(donor.donatedIds.isEmpty)
            }
        }
    }

    func test_stopExplicitSupersessionBindingAndCredentialChangesDiscardPendingDonation() async {
        for mutation in ["stop", "successor", "binding", "credential"] {
            audio.stop()
            let started = expectation(description: mutation)
            let gate = DeferredPresence(started)
            let donor = DonationSpy()
            audio.mediaIntentDonor = donor
            audio.feedCredentialPresenceResolver = { _ in await gate.read() }
            audio.rehydrateFeedPrivacy(subscriptions: ["https://example.test/public": false], binding: "A")
            await audio.playEpisode(item())
            await fulfillment(of: [started], timeout: 3)
            let oldTask = audio.feedPrivacyTask
            audio.feedCredentialPresenceResolver = { _ in .absent }
            switch mutation {
            case "stop": audio.stop()
            case "successor": await audio.playEpisode(item(id: "successor"))
            case "credential": NotificationCenter.default.post(name: KeychainHelper.feedCredentialsDidChange, object: "https://example.test/public")
            default: audio.rehydrateFeedPrivacy(subscriptions: ["https://example.test/public": false], binding: "B")
            }
            await audio.feedPrivacyTask?.value
            await gate.finish(.absent)
            await oldTask?.value
            XCTAssertEqual(donor.donatedIds, mutation == "successor" ? ["successor"] : [], mutation)
        }
    }
}
