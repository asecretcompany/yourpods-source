import AppIntents
import XCTest
import Security
import SwiftData
import MediaPlayer
@testable import YourPods

@MainActor
final class FeedPrivacyRehydrationTests: XCTestCase {
    private var audio: AudioManager!
    private var savedDefaults: [String: Any] = [:]
    private var fixture: AudioPersistenceFixture!
    private var savedMetadata: [String: Any]?
    private let keys = ["savedQueue", "savedCurrentItem", "savedCurrentPosition", "savedPlaybackEventTime"]

    override func setUp() async throws {
        try await super.setUp()
        fixture = try AudioPersistenceFixture()
        for key in keys { savedDefaults[key] = fixture.defaults.object(forKey: key) }
        savedMetadata = MPNowPlayingInfoCenter.default().nowPlayingInfo
        clearAudioPersistenceDefaults()
        audio = AudioManager(queueDefaults: fixture.defaults)
        try await audio.awaitQueueRestoration()
    }

    override func tearDown() async throws {
        audio.feedPrivacyTask?.cancel()
        for _ in 0..<3 { await Task.yield() }
        audio.onQueueChanged = nil
        audio.onQueueMembershipChanged = nil
        _ = try await audio.flushQueuePersistence()
        audio = nil
        clearAudioPersistenceDefaults()
        for (key, value) in savedDefaults { fixture.defaults.set(value, forKey: key) }
        savedDefaults = [:]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = savedMetadata
        try fixture.cleanUp()
        fixture = nil
        try await super.tearDown()
    }

    private func item(id: String = "current", feed: String = "https://example.test/privacy") -> QueueItem {
        QueueItem(id: id, title: "Privacy fixture", podcastTitle: "Show", audioUrl: "",
                  artworkUrl: nil, durationSeconds: 600, podcastUrl: feed, pubDate: nil)
    }

    private func settle() async {
        do {
            try await audio.awaitQueueRestoration()
            await audio.feedPrivacyTask?.value
            _ = try await audio.flushQueuePersistence()
        } catch { XCTFail("Persistence did not settle: \(error)") }
    }

    func test_presenceOnlyNotFoundIsKnownAbsence() {
        let rows: [(OSStatus, FeedCredentialPresence)] = [
            (errSecSuccess, .present), (errSecItemNotFound, .absent),
            (errSecInteractionNotAllowed, .unknown), (errSecDecode, .unknown),
            (errSecAuthFailed, .unknown), (errSecNotAvailable, .unknown),
        ]
        for (status, want) in rows { XCTAssertEqual(FeedCredentialPresence(status: status), want) }
    }

    func test_restoredPublicIsUnknownBeforeInitialPublication() async throws {
        guard #available(iOS 27, *) else { throw XCTSkip("Publication requires iOS 27") }
        for prior in [nil, false, true] as [Bool?] {
            var current = item(); current.isPrivateFeed = prior
            var queued = item(id: "queued"); queued.isPrivateFeed = prior
            fixture.defaults.set(try JSONEncoder().encode(current), forKey: "savedCurrentItem")
            fixture.defaults.set(try JSONEncoder().encode([queued]), forKey: "savedQueue")
            fixture.defaults.set(73.0, forKey: "savedCurrentPosition")
            audio = AudioManager(queueDefaults: fixture.defaults)
            try await audio.restoreQueue()
            XCTAssertEqual(audio.currentItem?.isPrivateFeed, prior == true ? true : nil)
            XCTAssertEqual(audio.queue.first?.isPrivateFeed, prior == true ? true : nil)
            XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyAppEntityIdentifiers])
            XCTAssertEqual(audio.currentPosition, 73)
            XCTAssertEqual(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "Privacy fixture")
            XCTAssertNil(audio.testablePlayerItemUrl, "Privacy resolution must not delay/load playback")
        }
    }

    func test_feedURLCacheResolvesWithoutEpisodeTwin_andRepublishesWithoutMembershipPush() async throws {
        guard #available(iOS 27, *) else { throw XCTSkip("Publication requires iOS 27") }
        audio.currentItem = item()
        audio.appendToQueue([item(id: "queued")])
        var membershipChanges = 0
        audio.onQueueMembershipChanged = { membershipChanges += 1 }
        audio.feedCredentialPresenceResolver = { _ in
            XCTAssertFalse(Thread.isMainThread)
            return .absent
        }
        audio.rehydrateFeedPrivacy(subscriptions: ["https://example.test/privacy": false], binding: "A")
        await settle()
        XCTAssertEqual(audio.currentItem?.isPrivateFeed, false)
        XCTAssertEqual(audio.queue.first?.isPrivateFeed, false)
        XCTAssertEqual(membershipChanges, 0)
        XCTAssertEqual((MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyAppEntityIdentifiers] as? [MPAppEntityIdentifier])?.count, 2)
        let saved = try XCTUnwrap(fixture.defaults.data(forKey: "savedCurrentItem"))
        XCTAssertEqual(try JSONDecoder().decode(QueueItem.self, from: saved).isPrivateFeed, false)
    }

    func test_localClassificationRepairPersistsWithoutQueueTransportOrMembershipNotifications() async throws {
        audio.currentItem = item()
        audio.appendToQueue([item(id: "queued")])
        var queueChanges = 0, membershipChanges = 0
        audio.onQueueChanged = { queueChanges += 1 }
        audio.onQueueMembershipChanged = { membershipChanges += 1 }
        for privateFeed in [false, true, false] {
            audio.feedCredentialPresenceResolver = { _ in .absent }
            audio.rehydrateFeedPrivacy(subscriptions: ["https://example.test/privacy": privateFeed], binding: "A")
            await settle()
            XCTAssertEqual(audio.currentItem?.isPrivateFeed, privateFeed)
            XCTAssertEqual(audio.queue.first?.isPrivateFeed, privateFeed)
            XCTAssertEqual(queueChanges, 0, "The marker is local-only and changes no queue transport/display payload")
            XCTAssertEqual(membershipChanges, 0)
            XCTAssertFalse(audio.testIsQueueDirty(), "Explicit repair persistence leaves no transport/timer work")
            let saved = try XCTUnwrap(fixture.defaults.data(forKey: "savedQueue"))
            XCTAssertEqual(try JSONDecoder().decode([QueueItem].self, from: saved).first?.isPrivateFeed, privateFeed)
        }
        audio.appendToQueue([item(id: "another")])
        await settle()
        XCTAssertEqual(queueChanges, 1, "A real append still reports exactly one queue change")
        XCTAssertEqual(membershipChanges, 1)
        XCTAssertEqual(audio.queue.map(\.id), ["queued", "another"])
    }

    func test_flagsCredentialsAndReadErrors_failClosedForCurrentAndQueue() async {
        let rows: [(Bool, FeedCredentialPresence, Bool?)] = [
            (true, .absent, true), (false, .present, true),
            (false, .unknown, nil), (false, .absent, false),
        ]
        for (requiresAuth, presence, want) in rows {
            // A fresh player per row: the rows stand for different launches. Within one launch an unchanged snapshot
            // does not re-read the Keychain (hotpath-6), and a credential change arrives as a notification.
            audio = AudioManager()
            audio.currentItem = item()
            audio.replaceQueueWithoutMembershipChange([item(id: "queued")])
            audio.feedCredentialPresenceResolver = { _ in presence }
            audio.rehydrateFeedPrivacy(subscriptions: ["https://example.test/privacy": requiresAuth], binding: "A")
            await settle()
            XCTAssertEqual(audio.currentItem?.isPrivateFeed, want)
            XCTAssertEqual(audio.queue.first?.isPrivateFeed, want)
            XCTAssertEqual(NowPlayingEntityIdentifiers.entityIdentifiers(for: audio.currentItem!).count, want == false ? 2 : 0)
        }
    }

    func test_orphanCredentialOverridesPreviouslyPublicRestore() async throws {
        var current = item(); current.isPrivateFeed = false
        fixture.defaults.set(try JSONEncoder().encode(current), forKey: "savedCurrentItem")
        audio = AudioManager(queueDefaults: fixture.defaults)
        try await audio.restoreQueue()
        audio.feedCredentialPresenceResolver = { _ in .present }
        audio.rehydrateFeedPrivacy(subscriptions: [:], binding: "A")
        await settle()
        XCTAssertEqual(audio.currentItem?.isPrivateFeed, true, "Removed subscription has no Episode/model twin; stored credential still makes it private")
        XCTAssertTrue(NowPlayingEntityIdentifiers.entityIdentifiers(for: audio.currentItem!).isEmpty)
    }

    func test_credentialSaveAndRemovalInvalidatePersistAndRepublish() async throws {
        guard #available(iOS 27, *) else { throw XCTSkip("Publication requires iOS 27") }
        // Not a UUID path segment: a UUID-shaped path reads as a token URL (`FeedURLPrivacy`) and is private on its own.
        let feed = "https://example.test/privacy/show-" + UUID().uuidString.prefix(8).lowercased()
        defer { KeychainHelper.shared.deleteFeedCredentials(forPodcastUrl: feed) }
        audio.currentItem = item(feed: feed)
        audio.appendToQueue([item(id: "queued", feed: feed)])
        audio.rehydrateFeedPrivacy(subscriptions: [feed: false], binding: "A")
        await settle()
        XCTAssertEqual(audio.currentItem?.isPrivateFeed, false)
        XCTAssertTrue(KeychainHelper.shared.saveFeedCredentials(username: "fixture", password: "fixture", forPodcastUrl: feed))
        XCTAssertNotEqual(audio.currentItem?.isPrivateFeed, false, "Invalidate before save returns")
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyAppEntityIdentifiers])
        await settle()
        XCTAssertEqual(audio.currentItem?.isPrivateFeed, true)
        XCTAssertEqual(audio.queue.first?.isPrivateFeed, true)
        KeychainHelper.shared.deleteFeedCredentials(forPodcastUrl: feed)
        await settle()
        XCTAssertEqual(audio.currentItem?.isPrivateFeed, false)
        XCTAssertEqual(audio.queue.first?.isPrivateFeed, false)
        XCTAssertEqual((MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyAppEntityIdentifiers] as? [MPAppEntityIdentifier])?.count, 2)
    }

    private actor DelayedPresence {
        var waiting: [CheckedContinuation<FeedCredentialPresence, Never>] = []
        var started: [XCTestExpectation] = []
        init(_ started: [XCTestExpectation]) { self.started = started }
        func read() async -> FeedCredentialPresence {
            await withCheckedContinuation { continuation in
                waiting.append(continuation)
                if !started.isEmpty { started.removeFirst().fulfill() }
            }
        }
        func finish(_ index: Int, with result: FeedCredentialPresence) { waiting[index].resume(returning: result) }
    }

    func test_latePublicResultCannotOverrideCredentialGenerationBindingOrFeedState() async throws {
        for (binding, requiresAuth) in [("A", false), ("B", false), ("A", true)] {
            audio = AudioManager()
            try await audio.awaitQueueRestoration()
            let first = expectation(description: "old read"), second = expectation(description: "new read")
            let gate = DelayedPresence([first, second])
            audio.currentItem = item()
            audio.feedCredentialPresenceResolver = { _ in await gate.read() }
            audio.rehydrateFeedPrivacy(subscriptions: ["https://example.test/privacy": false], binding: "A")
            let oldTask = audio.feedPrivacyTask
            XCTAssertNotNil(oldTask)
            guard oldTask != nil else { return }
            await fulfillment(of: [first], timeout: 3)
            if binding == "A", !requiresAuth {
                // The same snapshot again is a no-op now (hotpath-6); what starts a newer generation for an
                // unchanged snapshot is a credential change.
                NotificationCenter.default.post(name: KeychainHelper.feedCredentialsDidChange,
                                                object: "https://example.test/privacy")
            } else {
                audio.rehydrateFeedPrivacy(subscriptions: ["https://example.test/privacy": requiresAuth], binding: binding)
            }
            await fulfillment(of: [second], timeout: 3)
            await gate.finish(1, with: .present)
            await settle()
            await gate.finish(0, with: .absent)
            await oldTask?.value
            XCTAssertEqual(audio.currentItem?.isPrivateFeed, true)
            XCTAssertTrue(NowPlayingEntityIdentifiers.entityIdentifiers(for: audio.currentItem!).isEmpty)
        }
    }

    func test_configuredRestoreCannotErasePersistedUpcomingQueue() async throws {
        audio.feedCredentialPresenceResolver = { _ in .absent }
        audio.rehydrateFeedPrivacy(subscriptions: ["https://example.test/privacy": false], binding: "A")
        await settle()
        fixture.defaults.set(try JSONEncoder().encode(item()), forKey: "savedCurrentItem")
        fixture.defaults.set(try JSONEncoder().encode([item(id: "one"), item(id: "two")]), forKey: "savedQueue")
        audio = AudioManager(queueDefaults: fixture.defaults)
        audio.feedCredentialPresenceResolver = { _ in .absent }
        audio.rehydrateFeedPrivacy(subscriptions: ["https://example.test/privacy": false], binding: "A")
        try await audio.restoreQueue()
        await settle()
        XCTAssertEqual(audio.queue.map(\.id), ["one", "two"], "Privacy repair must wait until restore has read both snapshots")
    }

    func test_loadedSubscriptionCacheRepairsNoEpisodeTwin_andUsernameSignalsPrivate() async throws {
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                          configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcasts = PodcastManager(modelContext: container.mainContext)
        let player = PlayerManager(audioManager: audio)
        let feed = "https://example.test/privacy"
        let podcast = Podcast(url: feed, title: "Show")
        podcast.feedUsername = "fixture"
        podcasts.subscriptions = [podcast]
        audio.feedCredentialPresenceResolver = { _ in .absent }
        podcasts.playerManager = player
        audio.currentItem = item()
        await settle()
        XCTAssertTrue(podcast.episodes.isEmpty)
        XCTAssertEqual(audio.currentItem?.isPrivateFeed, true)
        podcast.feedUsername = nil
        podcasts.subscriptions = [podcast]
        await settle()
        XCTAssertEqual(audio.currentItem?.isPrivateFeed, false)
    }

    /// gap7-1: the secret is a path segment, so there is no flag, username, header or Keychain item to find.
    /// Both layers must still call the feed private: the podcast-side map (`PodcastManager.feedPrivacyMap`)
    /// and the player's own classification of a queued item whose feed is not subscribed at all.
    func test_tokenURLFeedIsPrivate_withNoFlagUsernameHeaderOrCredential() async {
        let feed = "https://host.example/private/AbCdEf123.rss"
        audio.feedCredentialPresenceResolver = { _ in .absent }
        // 1. Not subscribed (no model evidence either way): the URL alone decides.
        audio.currentItem = item(feed: feed)
        audio.appendToQueue([item(id: "queued", feed: feed)])
        audio.rehydrateFeedPrivacy(subscriptions: [:], binding: "A")
        await settle()
        XCTAssertEqual(audio.currentItem?.isPrivateFeed, true)
        XCTAssertEqual(audio.queue.first?.isPrivateFeed, true)
        XCTAssertEqual(NowPlayingEntityIdentifiers.entityIdentifiers(for: audio.currentItem!), [])
        // 2. Subscribed with every auth signal off: the podcast-side map must say private too.
        let podcast = Podcast(url: feed, title: "Show")
        XCTAssertFalse(podcast.requiresAuth)
        XCTAssertNil(podcast.feedUsername)
        let open = Podcast(url: "https://feeds.example.com/the-daily", title: "Open")
        XCTAssertEqual(PodcastManager.feedPrivacyMap([podcast, open]), [feed: true, open.url: false])
    }

    // MARK: - Change-driven resolution (hotpath-6)

    private func countingAudio() throws -> (AudioManager, QueueWriteCountingDefaults, cleanup: () -> Void) {
        let suite = "FeedPrivacyHotPath.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(QueueWriteCountingDefaults(suiteName: suite))
        let manager = AudioManager(queueDefaults: defaults)
        return (manager, defaults, { defaults.removePersistentDomain(forName: suite) })
    }

    /// The library hands over its snapshot at every `loadSubscriptions()`, i.e. during every sync. With the same
    /// binding and subscriptions and every verdict resolved, that must cost nothing: no reschedule, no queue
    /// persist, no Now Playing rewrite (each of which also bumps the artwork-load token and cancels an in-flight load).
    func test_aSnapshotThatChangedNothing_persistsNothingAndRewritesNoNowPlaying() async throws {
        let (manager, defaults, cleanup) = try countingAudio()
        defer { cleanup() }
        audio = manager
        try await audio.awaitQueueRestoration()
        audio.feedCredentialPresenceResolver = { _ in .absent }
        audio.currentItem = item()
        audio.appendToQueue([item(id: "queued")])
        let subscriptions = ["https://example.test/privacy": false]
        audio.rehydrateFeedPrivacy(subscriptions: subscriptions, binding: "A")
        await settle()
        XCTAssertEqual(audio.currentItem?.isPrivateFeed, false)
        let writes = defaults.queueWrites, token = audio.testableNowPlayingLoadToken, task = audio.feedPrivacyTask
        for _ in 0..<3 {
            audio.rehydrateFeedPrivacy(subscriptions: subscriptions, binding: "A")
            await settle()
        }
        XCTAssertEqual(defaults.queueWrites, writes, "an unchanged snapshot must not re-encode the queue")
        XCTAssertEqual(audio.testableNowPlayingLoadToken, token, "an unchanged snapshot must not rewrite Now Playing")
        XCTAssertEqual(audio.feedPrivacyTask, task, "an unchanged snapshot must not reschedule a resolution")
        XCTAssertEqual(audio.currentItem?.isPrivateFeed, false)
        XCTAssertEqual(audio.queue.first?.isPrivateFeed, false)
    }

    /// A queue edit used to drop every public verdict to unknown for the length of a Keychain read: Now Playing lost
    /// its entity IDs, the relevance channel was cleared and re-sent, and a Siri request landing in the gap found no
    /// identity. A verdict this epoch's resolver already produced must never go to nil on an unrelated edit, and an
    /// item of a feed already read is resolved in the same write that adds it (one persist, not two).
    func test_aQueueEditNeverDemotesAResolvedVerdict_andANewItemOfAKnownFeedIsWrittenOnce() async throws {
        let (manager, defaults, cleanup) = try countingAudio()
        defer { cleanup() }
        audio = manager
        try await audio.awaitQueueRestoration()
        audio.feedCredentialPresenceResolver = { _ in .absent }
        audio.currentItem = item()
        audio.appendToQueue([item(id: "queued")])
        audio.rehydrateFeedPrivacy(subscriptions: ["https://example.test/privacy": false], binding: "A")
        await settle()
        let relevance = NowPlayingRelevanceLifecycle(sink: NullRelevanceSink())
        audio.nowPlayingRelevance = relevance
        relevance.setCurrent(audio.currentItem)
        let selected = try XCTUnwrap(relevance.selected, "a public current item is selected for relevance")
        let token = audio.testableNowPlayingLoadToken
        var observedCurrent: [Bool?] = [], observedSelected: [NowPlayingRelevanceSnapshot?] = []
        audio.onQueueChanged = {
            observedCurrent.append(self.audio.currentItem?.isPrivateFeed)
            observedSelected.append(relevance.selected)
        }
        let before = defaults.queueWrites

        audio.appendToQueue([item(id: "third")])
        _ = try await audio.flushQueuePersistence()
        XCTAssertEqual(audio.queue.last?.isPrivateFeed, false, "an item of an already-read feed resolves in the write that adds it")
        XCTAssertEqual(defaults.queueWrites, before + 1, "one persist for the append, verdict included")
        let saved = try JSONDecoder().decode([QueueItem].self, from: try XCTUnwrap(defaults.data(forKey: "savedQueue")))
        XCTAssertEqual(saved.last?.isPrivateFeed, false)

        audio.insertNext([item(id: "fourth")])
        audio.removeFromQueue(audio.queue[1])
        await settle()
        XCTAssertEqual(defaults.queueWrites, before + 3, "each edit persists exactly once")
        XCTAssertEqual(observedCurrent.count, 3)
        XCTAssertTrue(observedCurrent.allSatisfy { $0 == false }, "the current item's verdict was never unknown during an edit")
        XCTAssertTrue(observedSelected.allSatisfy { $0 == selected }, "relevance stayed selected through every edit")
        XCTAssertEqual(audio.testableNowPlayingLoadToken, token, "no edit rewrote Now Playing")
    }

    /// Withholding is change-driven too: a snapshot that arrives while the Keychain read is in flight must not
    /// restart it, and a read that failed (`.unknown`, the verdict stays unresolved) is retried by the next snapshot.
    func test_anInFlightResolutionIsNotRestarted_andAnUnresolvedFeedIsRetried() async {
        let started = expectation(description: "first read")
        let gate = DelayedPresence([started])
        audio.feedCredentialPresenceResolver = { _ in await gate.read() }
        audio.currentItem = item()
        let subscriptions = ["https://example.test/privacy": false]
        audio.rehydrateFeedPrivacy(subscriptions: subscriptions, binding: "A")
        let first = audio.feedPrivacyTask
        await fulfillment(of: [started], timeout: 3)
        audio.rehydrateFeedPrivacy(subscriptions: subscriptions, binding: "A")
        XCTAssertEqual(audio.feedPrivacyTask, first, "an unchanged snapshot must not cancel and restart a read in flight")
        await gate.finish(0, with: .unknown)
        await settle()
        XCTAssertNil(audio.currentItem?.isPrivateFeed, "a failed read leaves the verdict unresolved")
        audio.feedCredentialPresenceResolver = { _ in .absent }
        audio.rehydrateFeedPrivacy(subscriptions: subscriptions, binding: "A")
        XCTAssertNotEqual(audio.feedPrivacyTask, first, "an unresolved feed is read again by the next snapshot")
        await settle()
        XCTAssertEqual(audio.currentItem?.isPrivateFeed, false)
    }

    /// The credential cache is keyed by feed, not by what the player currently holds. Credentials added while no item of
    /// that feed was queued must still invalidate the remembered answer, or the next episode of the feed would be
    /// resolved public from a stale `.absent`.
    func test_aCredentialChangeForAFeedNothingHolds_stillInvalidatesItsRememberedAnswer() async {
        final class PresenceBox: @unchecked Sendable {
            private let lock = NSLock()
            private var stored = FeedCredentialPresence.absent
            var value: FeedCredentialPresence { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
        }
        let box = PresenceBox()
        let feed = "https://example.test/privacy"
        audio.feedCredentialPresenceResolver = { _ in box.value }
        audio.currentItem = item()
        audio.rehydrateFeedPrivacy(subscriptions: [feed: false], binding: "A")
        await settle()
        XCTAssertEqual(audio.currentItem?.isPrivateFeed, false, "scaffolding: the feed is read and remembered as public")
        audio.currentItem = nil                      // nothing of the feed is held any more

        box.value = .present                         // credentials are saved for it meanwhile
        NotificationCenter.default.post(name: KeychainHelper.feedCredentialsDidChange, object: feed)

        audio.currentItem = item()                   // its next episode starts
        await settle()
        XCTAssertEqual(audio.currentItem?.isPrivateFeed, true, "a stale `.absent` must not decide it")
    }

    func test_episodeConstructorMarksAuthRequiredOrUsernamePrivate_withoutAssumingPublic() throws {
        for (requiresAuth, username, want) in [(true, nil, true), (false, "fixture", true), (false, nil, nil)] as [(Bool, String?, Bool?)] {
            let podcast = Podcast(url: "https://example.test/" + UUID().uuidString, title: "Show", requiresAuth: requiresAuth)
            podcast.feedUsername = username
            let episode = Episode(guid: "episode", title: "Episode", audioUrl: "https://example.test/audio", podcast: podcast)
            let queued = try XCTUnwrap(QueueItem.from(episode: episode))
            XCTAssertEqual(queued.isPrivateFeed, want)
        }
    }

    func test_newItemsResolveAfterStartup_andHeaderChangeRemovesIDs() async {
        audio.feedCredentialPresenceResolver = { _ in .absent }
        audio.rehydrateFeedPrivacy(subscriptions: ["https://example.test/privacy": false], binding: "A")
        await settle()
        audio.currentItem = item()
        audio.appendToQueue([item(id: "queued")])
        await settle()
        XCTAssertEqual(audio.currentItem?.isPrivateFeed, false)
        XCTAssertEqual(audio.queue.first?.isPrivateFeed, false)
        audio.currentItem?.authHeaders = ["Authorization": "fixture"]
        await settle()
        XCTAssertEqual(audio.currentItem?.isPrivateFeed, true)
    }
}

/// Counts the writes `AudioManager.persistQueue` makes of the queue (its first key), through the injected defaults.
final class QueueWriteCountingDefaults: UserDefaults, @unchecked Sendable {
    private(set) var queueWrites = 0
    override func set(_ value: Any?, forKey defaultName: String) {
        if defaultName == "savedQueue" { queueWrites += 1 }
        super.set(value, forKey: defaultName)
    }
}

private actor NullRelevanceSinkState { var calls = 0; func record() { calls += 1 } }
private struct NullRelevanceSink: NowPlayingRelevanceSink {
    let state = NullRelevanceSinkState()
    func update(_ snapshot: NowPlayingRelevanceSnapshot) async throws { await state.record() }
    func clear() async throws { await state.record() }
}
