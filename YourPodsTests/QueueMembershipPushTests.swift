// YourPodsTests/QueueMembershipPushTests.swift
import XCTest
import SwiftData
@testable import YourPods

/// Up Next edits push the Pro queue on every platform. The Mac used to install
/// this only inside the iOS block, so a Mac queue edit reached the server only at
/// `.background` or at the next sync. These run on iOS against the shared install, which
/// the Mac calls too: `YourPodsMacTests/MacLaunchWiringTests` pins that it does.
@MainActor
final class QueueMembershipPushTests: XCTestCase {
    private var audio: AudioManager!
    private var player: PlayerManager!

    /// The Pro and queue-sync state the pull and the 402 gate write. The queue's own launch-restore
    /// keys are cleared by `clearAudioPersistenceDefaults()`.
    private static let stateKeys = [
        "proQueueSyncCompleted", "proQueueVersion", "hasCompletedInitialQueuePull",
        "proQueueReadGated", "proQueueServerVerdict", "proSettingsReadGated",
        SettingsManager.proTierAccountKey, PlayerManager.proQueueSyncServerGuidsKey, PlayerManager.proQueueStateAccountKey,
    ]

    override func setUp() async throws {
        try await super.setUp()
        clearAudioPersistenceDefaults()
        Self.stateKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        audio = AudioManager()
        try await audio.awaitQueueRestoration()
        player = PlayerManager(audioManager: audio)
        player.queuePushDebounce = .zero
    }

    override func tearDown() async throws {
        clearAudioPersistenceDefaults()
        Self.stateKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        player = nil
        audio = nil
        try await super.tearDown()
    }

    private func item(_ id: String) -> QueueItem {
        QueueItem(id: id, title: id, podcastTitle: "Podcast", audioUrl: "https://example.com/\(id).mp3",
                  artworkUrl: nil, durationSeconds: 3600, positionSeconds: 0,
                  podcastUrl: "https://example.com/feed.xml", pubDate: nil)
    }

    /// A Pro client that has completed a queue pull: the versionless-push guard lets a device push only after one.
    private func proClientAfterAPull() async -> SpySyncClientForQueueSync {
        let spy = SpySyncClientForQueueSync()
        await spy.setSupportsQueue(true)
        player.setSyncClient(spy, deviceId: "test-device")
        // `setSyncClient` starts the launch pull as an unstructured task; let it finish so it
        // can't race the queue pull or outlive the test.
        await player.playbackSyncTask?.value
        _ = await player.syncQueueWithServer()
        return spy
    }

    func test_anUpNextEdit_sendsOneQueueWrite() async throws {
        let spy = await proClientAfterAPull()
        let before = await spy.syncQueueCallCount
        player.installQueueMembershipPush()

        audio.appendToQueue([item("next-1")])
        let push = try XCTUnwrap(player.queuePushTask, "the edit didn't schedule a push")
        await push.value

        let calls = await spy.syncQueueCallCount
        XCTAssertEqual(calls, before + 1)
        let pushed = await spy.syncedQueueItems.map(\.episodeGuid)
        XCTAssertEqual(pushed, ["next-1"])
    }

    /// The 402 gate: an account whose tier doesn't include queue sync never
    /// writes the server queue, wherever the edit comes from.
    func test_EDGE_aFreeTierAccount_sendsNoQueueWrite() async throws {
        let spy = await proClientAfterAPull()
        // A settings-read 402 closes the account's one Pro-write gate without dropping this
        // device's queue-pull state, so the versionless-push guard can't stop the push
        // first: only `queueWritesBlocked` does (`test_aSettingsRead402_alsoStopsQueueUploads`).
        let settings = SettingsManager.withTestAccounts()
        player.settingsManager = settings
        settings.proSettingsReadGated = true
        XCTAssertTrue(player.queueWritesBlocked, "precondition: the account's queue writes are blocked")
        let before = await spy.syncQueueCallCount
        player.installQueueMembershipPush()

        audio.appendToQueue([item("next-1")])
        let push = try XCTUnwrap(player.queuePushTask, "the edit didn't schedule a push")
        await push.value

        let calls = await spy.syncQueueCallCount
        XCTAssertEqual(calls, before, "a free-tier account wrote the server queue")
    }

    /// Next from an episode heard for 30 s or more returns it to the top of Up Next, and
    /// the server hears the new order through the same debounced, versioned `/queue/sync` every Up Next edit sends. The load
    /// is not awaited: the queue write happens when the next episode is adopted, and offline the load makes no HEAD request.
    func test_nextThatLeavesAnEpisode_pushesItAtTheTopOfTheServerQueue() async throws {
        let spy = await proClientAfterAPull()
        audio.networkMonitor = MockNetworkMonitor(isConnected: false)
        audio.currentItem = item("A")
        audio.appendToQueue([item("B1"), item("B2")])
        await player.queuePushTask?.value
        player.installQueueMembershipPush()
        audio.testableSetPlaybackState(position: 30, duration: 3600)
        audio.setHeardSinceStartForTest(45)
        let before = await spy.syncQueueCallCount

        audio.skipToNext(autoPlay: false, intent: .byPosition)
        await waitUntil("the Up Next push") { await spy.syncQueueCallCount >= before + 1 }

        let calls = await spy.syncQueueCallCount
        XCTAssertEqual(calls, before + 1, "one Up Next push for the Next")
        let pushed = await spy.syncedQueueItems.map(\.episodeGuid)
        XCTAssertEqual(pushed, ["A", "B2"],
                       "the episode Next left reaches the server at the top, through the existing debounced, versioned /queue/sync")
        audio.stop()
    }

    // Catches uploading an intermediate order or double-firing the canonical membership observer.
    func test_mixedEpisodeDrop_sendsOneFinalCanonicalProQueueWrite() async throws {
        try await assertMixedDropQueuePush(isPro: true)
    }

    // Catches treating the free drop affordance as permission to write a Sync-tier queue.
    func test_mixedEpisodeDrop_onSyncTier_sendsNoQueueWrite() async throws {
        try await assertMixedDropQueuePush(isPro: false)
    }

    private func assertMixedDropQueuePush(isPro: Bool) async throws {
        let profile = "membership-drop-\(UUID().uuidString)"
        let oldProfile = UserDefaults.standard.object(forKey: "activeProfileId")
        let favoriteKeys = [FavoriteEpisodesPersistence.guidsKey, FavoriteEpisodesPersistence.snapshotsKey]
        let oldFavorites = favoriteKeys.reduce(into: [String: Any]()) { values, key in
            values[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
        UserDefaults.standard.set(profile, forKey: "activeProfileId")
        let suite = "QueueMembershipPushTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = SettingsManager.withTestAccounts(defaults: defaults)
        let container = try ModelContainer(for: Podcast.self, Episode.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let podcasts = PodcastManager(modelContext: context)
        player.podcastManager = podcasts
        player.settingsManager = settings
        podcasts.settingsManager = settings
        defer {
            podcasts.clearProfileData(profileId: profile)
            player.podcastManager = nil
            defaults.removePersistentDomain(forName: suite)
            favoriteKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
            oldFavorites.forEach { UserDefaults.standard.set($0.value, forKey: $0.key) }
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
            if let oldProfile { UserDefaults.standard.set(oldProfile, forKey: "activeProfileId") }
        }
        let spy = await proClientAfterAPull()
        player.recordQueueEntitlement(isPro: isPro)
        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Podcast")
        context.insert(podcast)
        let local = Episode(guid: "local", title: "Local", audioUrl: "https://example.com/local.mp3",
                            durationSeconds: 3600, podcast: podcast)
        context.insert(local)
        try context.save()
        podcasts.associateWithCurrentProfile(url: podcast.url)
        podcasts.subscriptions = [podcast]
        podcasts.episodeActionSync.setFavorite(guid: "star", favorited: true,
            snapshot: FavoriteEpisodeSnapshot(title: "Star", podcastUrl: podcast.url,
                                             episodeUrl: "https://example.com/star.mp3"))
        audio.currentItem = item("current")
        let current = audio.currentItem
        var twin = item("c")
        twin.positionSeconds = 222
        audio.replaceQueue([item("a"), item("b"), twin])
        let before = await spy.syncQueueCallCount
        var changes = 0
        audio.onQueueChanged = { changes += 1 }
        player.installQueueMembershipPush()

        XCTAssertTrue(player.acceptEpisodeDrop([
            .preview(item("c")), .episode(local), .preview(item("preview")), .favorite(guid: "star")
        ], before: "b"))
        XCTAssertEqual(audio.queue.map(\.id), ["a", "c", "local", "preview", "star", "b"])
        XCTAssertEqual(audio.queue[1], twin)
        XCTAssertEqual(audio.currentItem, current)
        XCTAssertEqual(changes, 1)
        let push = try XCTUnwrap(player.queuePushTask, "the accepted drop didn't schedule a canonical push")
        await push.value
        let calls = await spy.syncQueueCallCount
        XCTAssertEqual(calls, before + (isPro ? 1 : 0))
        if isPro {
            let pushed = await spy.syncedQueueItems
            XCTAssertEqual(pushed.map(\.episodeGuid), ["a", "c", "local", "preview", "star", "b"])
            XCTAssertEqual(pushed.map(\.sortOrder), [1, 2, 3, 4, 5, 6])
            XCTAssertEqual(pushed[1].positionSec, 222)
        }
        audio.onQueueChanged = nil
    }

    // A debounce is not a barrier: middle insertion and a front batch must both
    // send the complete order only after every additive relisten has completed.
    func test_playedMiddleDrop_waitsForAdditiveWriteThenUploadsFinalOrder() async throws {
        try await assertHeldPlayedDrop(ids: ["played"], before: "b", expected: ["a", "played", "b"])
    }

    func test_playedFrontBatch_waitsForEveryAdditiveWriteThenUploadsFinalOrder() async throws {
        try await assertHeldPlayedDrop(ids: ["played-1", "played-2"], before: "a",
                                     expected: ["played-1", "played-2", "a", "b"])
    }

    func test_heldPlayedDrop_rechecksCancellationTierProfileAndClientBeforeUpload() async throws {
        for invalidation in ["cancel", "tier", "profile", "client"] {
            try await assertHeldPlayedDrop(ids: ["played"], before: "b",
                                         expected: ["a", "played", "b"], invalidation: invalidation)
        }
    }

    func test_heldPlayedDrop_reentrantQueueEditUploadsOnlyLiveFinalOrder() async throws {
        try await assertHeldPlayedDrop(ids: ["played"], before: "b",
                                     expected: ["a", "played", "b", "later"], invalidation: "queue")
    }

    func test_heldPlayedDrop_removingHeldSourceStillWaitsBeforeUploadingLiveOrder() async throws {
        try await assertHeldPlayedDrop(ids: ["played"], before: "b",
                                     expected: ["a", "b"], invalidation: "remove")
    }

    func test_playedDropsDuringFullSync_waitForAdditivesBeforeStepThreeUpload() async throws {
        try await assertHeldPlayedDrop(ids: ["played"], before: "b", expected: ["a", "played", "b"], duringFullSync: true)
        try await assertHeldPlayedDrop(ids: ["played-1", "played-2"], before: "a",
                                     expected: ["played-1", "played-2", "a", "b"], duringFullSync: true)
    }

    func test_fullSyncRelistenFence_rechecksGuardsAndUsesLiveQueueEdits() async throws {
        for invalidation in ["cancel", "tier", "profile", "client", "queue", "remove"] {
            let expected = invalidation == "remove" ? ["a", "b"] :
                invalidation == "queue" ? ["a", "played", "b", "later"] : ["a", "played", "b"]
            try await assertHeldPlayedDrop(ids: ["played"], before: "b", expected: expected,
                                         invalidation: invalidation, duringFullSync: true)
        }
    }

    func test_sharedAudioURLPlayedBatch_waitsForBothRequestsAndKeepsCanonicalURLDeduplication() async throws {
        for duringFullSync in [false, true] {
            try await assertHeldPlayedDrop(ids: ["played-1", "played-2"], before: "a",
                expected: ["played-1", "played-2", "a", "b"], duringFullSync: duringFullSync,
                sharedAudioURL: true, expectedUploadIDs: ["played-1", "a", "b"], expectedSortOrders: [1, 3, 4])
        }
    }

    func test_newPlayedDropDuringFenceWait_isIncludedBeforeEitherCanonicalUpload() async throws {
        for duringFullSync in [false, true] {
            try await assertHeldPlayedDrop(ids: ["played"], before: "b",
                expected: ["a", "played", "later-played", "b"], duringFullSync: duringFullSync,
                newPlayedDuringWait: true)
        }
    }

    func test_completedAddBeforeDebounce_retainsAcknowledgement() async throws {
        try await assertHeldPlayedDrop(ids: ["played"], before: "b", expected: ["a", "played", "b"], earlyCompletion: true)
    }

    func test_fullSyncAfterCompletedAdd_preservesProvenLocalPlacement() async throws {
        try await assertHeldPlayedDrop(ids: ["played"], before: "b", expected: ["a", "played", "b"], earlyCompletion: true, syncAfterAdd: true)
    }

    func test_otherDeviceInterleaves_fallsBackToServerOrder() async throws {
        try await assertHeldPlayedDrop(ids: ["played"], before: "b", expected: ["a", "b", "remote", "played"], otherWriter: true)
    }

    func test_missingAddAcknowledgement_fallsBackToServerOrder() async throws {
        try await assertHeldPlayedDrop(ids: ["played"], before: "b", expected: ["a", "b", "played"], missingAck: true)
    }

    func test_cancelledLifecycleFlush_returnsBeforeSharedRelistenCompletes() async throws {
        let spy = await proClientAfterAPull()
        let gate = CASDropQueueClient()
        await gate.resetAndHold()
        player.sendRelistenWrite(episodeUrl: "https://example.com/held.mp3") {
            _ = try? await gate.addToQueue(item: QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                episodeUrl: "https://example.com/held.mp3", episodeGuid: "held", sortOrder: 1, positionSec: 0), addToTop: false)
        }
        await waitUntil("held user write") { await gate.addedIDs == ["held"] }
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        let podcasts = PodcastManager(modelContext: container.mainContext)
        audio.currentItem = item("held")
        var returned = false
        let flush = Task { await LifecycleSaves.pushPendingState(player: self.player, podcast: podcasts); returned = true }
        await waitUntil("lifecycle fence") { self.player.episodesWaitingForRelistenWrite.contains("https://example.com/held.mp3") }
        flush.cancel()
        let deadline = Date().addingTimeInterval(0.5)
        while !returned && Date() < deadline { await Task.yield() }
        XCTAssertTrue(returned, "cancelled lifecycle flush must exit promptly without waiting for shared relisten")
        let cancelled = await gate.cancelledIDs
        XCTAssertTrue(cancelled.isEmpty, "flush cancellation must not cancel a shared user-intent write")
        await gate.release("held")
        await flush.value
        let calls = await spy.syncQueueCallCount
        XCTAssertEqual(calls, 1, "cancelled flush must not upload")
    }

    /// The relisten fence has no timeout of its own, and the `.background` / Quit flush awaits the queue
    /// push first and the episode-action outbox and stats after it. A relisten stalled on a dead
    /// connection (up to the 60 s request timeout) therefore ran the flush past its ~30 s
    /// background assertion, and the position outbox never went out before suspension. The
    /// flush gives the fence a deadline, then moves on without pushing the queue.
    func test_lifecycleFlush_stopsWaitingForAStalledRelistenAfterItsDeadline() async throws {
        let spy = await proClientAfterAPull()
        let before = await spy.syncQueueCallCount
        let gate = CASDropQueueClient()
        await gate.resetAndHold()
        player.lifecycleRelistenFenceTimeout = .milliseconds(50)
        player.sendRelistenWrite(episodeUrl: "https://example.com/held.mp3") {
            _ = try? await gate.addToQueue(item: QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                episodeUrl: "https://example.com/held.mp3", episodeGuid: "held", sortOrder: 1, positionSec: 0), addToTop: false)
        }
        await waitUntil("held user write") { await gate.addedIDs == ["held"] }
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcasts = PodcastManager(modelContext: container.mainContext)
        var returned = false
        let flush = Task { await LifecycleSaves.pushPendingState(player: self.player, podcast: podcasts); returned = true }
        let deadline = Date().addingTimeInterval(5)
        while !returned && Date() < deadline { await Task.yield() }
        let gaveUp = returned
        await gate.release("held")
        await flush.value
        XCTAssertTrue(gaveUp, "the lifecycle flush kept waiting on a stalled relisten, so the outbox and stats never ran")
        let calls = await spy.syncQueueCallCount
        XCTAssertEqual(calls, before, "the queue must not be pushed while a relisten is unresolved")
        XCTAssertEqual(player.relistenWaiterCount, 0, "the timed-out waiter leaked")
        let cancelled = await gate.cancelledIDs
        XCTAssertTrue(cancelled.isEmpty, "giving up on the fence must not cancel the user's relisten")
    }

    func test_uncompleteOnlyBatch_keepsUnchangedCanonicalSignatureAndVersion() async throws {
        let spy = await proClientAfterAPull()
        let before = await spy.syncQueueCallCount
        let version = UserDefaults.standard.object(forKey: "proQueueVersion") as? NSNumber
        let gate = CASDropQueueClient()
        player.sendRelistenWrite(episodeUrl: "https://example.com/shared.mp3") { await gate.waitOnly("uncomplete") }
        await waitUntil("uncomplete") { await gate.addedIDs == ["uncomplete"] }
        let push = Task { await self.player.pushQueueToProServer() }
        await waitUntil("uncomplete fence") { self.player.relistenWaiterCount == 1 }
        await gate.release("uncomplete")
        await push.value
        let after = await spy.syncQueueCallCount
        XCTAssertEqual(after, before, "an uncomplete-only batch must retain normal unchanged-queue skip")
        XCTAssertEqual(UserDefaults.standard.object(forKey: "proQueueVersion") as? NSNumber, version)
    }

    func test_clipDropIsRejectedBeforeAnyEpisodeAddOrVersionAdoption() async throws {
        let spy = CASDropQueueClient()
        player.setSyncClient(spy, deviceId: "test")
        await player.playbackSyncTask?.value
        _ = await player.syncQueueWithServer()
        let version = UserDefaults.standard.object(forKey: "proQueueVersion") as? NSNumber
        var clip = item("clip")
        clip.startSec = 30; clip.endSec = 60
        player.installQueueMembershipPush()
        XCTAssertFalse(player.acceptEpisodeDrop([.preview(clip)], before: nil))
        let added = await spy.addedIDs
        XCTAssertTrue(added.isEmpty)
        XCTAssertNil(player.queuePushTask)
        XCTAssertEqual(UserDefaults.standard.object(forKey: "proQueueVersion") as? NSNumber, version)
    }

    func test_removedRelistenFromPreviouslyConfirmedQueue_stillUploadsCanonicalMembership() async throws {
        try await assertHeldPlayedDrop(ids: ["played"], before: "b", expected: ["a", "b"],
            invalidation: "remove", confirmInitialQueue: true)
    }

    func test_fullSync_earlyCompletedAddRemovedLocally_isNotReintroduced() async throws {
        for empty in [false, true] {
            try await assertHeldPlayedDrop(ids: ["played"], before: empty ? nil : "b", expected: empty ? [] : ["a", "b"],
                earlyCompletion: true, syncAfterAdd: true, removeBeforePull: true, emptyQueueBeforeDrop: empty)
        }
    }

    func test_provenLocalOrder_preservesExistingOneSidedMembershipTies() async throws {
        try await assertHeldPlayedDrop(ids: ["played"], before: "b", expected: ["a", "local", "remote", "played", "b"],
            earlyCompletion: true, syncAfterAdd: true, oneSidedMembership: true)
    }

    func test_fullSync_rememberedFreeTierWithRetainedAckStillPullsToRecoverPro() async throws {
        try await assertHeldPlayedDrop(ids: ["played"], before: "b", expected: ["a", "b", "played"],
            earlyCompletion: true, syncAfterAdd: true, rememberedFreeBeforePull: true)
    }

    func test_fullSync_provenLocalPlacementIsUsedOnlyOnce() async throws {
        try await assertHeldPlayedDrop(ids: ["played"], before: "b", expected: ["a", "played", "b"],
            earlyCompletion: true, syncAfterAdd: true, verifyProofConsumed: true)
    }

    func test_failedLostAndInvalidAddResults_neverAdoptAnUnprovenVersion() async throws {
        for response in ["lost", "negative", "wrong", "failed"] {
            let expected = response == "failed" ? ["a", "played", "b"] : ["a", "b", "played"]
            try await assertHeldPlayedDrop(ids: ["played"], before: "b", expected: expected, responsePolicy: response)
        }
    }

    func test_duplicateVersionAcknowledgements_rejectTheEntireBatch() async throws {
        try await assertHeldPlayedDrop(ids: ["played-1", "played-2"], before: "a", expected: ["played-2", "played-1", "a", "b"],
            responsePolicy: "duplicate")
    }

    func test_frontBatch_outOfOrderAcknowledgementsStillPreserveUserOrder() async throws {
        try await assertHeldPlayedDrop(ids: ["played-1", "played-2"], before: "a",
            expected: ["played-1", "played-2", "a", "b"], reverseRelease: true)
    }

    func test_fullSync_externalWriteBeforeOrDuringPullUsesNormalMerge() async throws {
        for duringPull in [false, true] {
            try await assertHeldPlayedDrop(ids: ["played"], before: "b", expected: ["a", "b", "played", "remote"],
                earlyCompletion: true, syncAfterAdd: true, externalBeforePull: !duringPull, externalDuringPull: duringPull)
        }
    }

    func test_fullSync_localVersionAdvanceDuringPullInvalidatesOneUseProof() async throws {
        try await assertHeldPlayedDrop(ids: ["played"], before: "b", expected: ["a", "b", "played"],
            earlyCompletion: true, syncAfterAdd: true, localAdvanceDuringPull: true)
    }

    func test_fullSync_pullAlreadyIncludesNewAddsUsesConservativeMerge() async throws {
        try await assertHeldPlayedDrop(ids: ["played"], before: "b", expected: ["a", "b", "played"],
            duringFullSync: true, addLandsDuringPull: true)
    }

    func test_sharedWaitCancellation_beforeRegistrationHeldAndCompletionRace_neverLeaks() async throws {
        _ = await proClientAfterAPull()
        for timing in ["before", "held", "race"] {
            for _ in 0..<8 {
                let gate = CASDropQueueClient()
                await gate.resetAndHold()
                player.sendRelistenWrite(episodeUrl: "https://example.com/shared.mp3") {
                    await gate.waitOnly("shared")
                }
                await waitUntil("shared request registered") { await gate.addedIDs == ["shared"] }
                var returned = false
                let call = Task { await self.player.pushQueueToProServer(); returned = true }
                if timing != "before" { await waitUntil("registered waiter") { self.player.relistenWaiterCount == 1 } }
                call.cancel()
                if timing == "race" { await gate.release("shared") }
                let deadline = Date().addingTimeInterval(0.5)
                while !returned && Date() < deadline { await Task.yield() }
                XCTAssertTrue(returned, "\(timing): canceled shared wait did not exit promptly")
                if timing != "race" { await gate.release("shared") }
                await call.value
                await waitUntil("shared user write completed") { !self.player.hasPendingRelistenWrite(episodeUrl: "https://example.com/shared.mp3") }
                XCTAssertEqual(player.relistenWaiterCount, 0, "\(timing): waiter leaked")
                let cancellations = await gate.cancelledIDs
                XCTAssertTrue(cancellations.isEmpty, "\(timing): user action was canceled by its waiter")
            }
        }
    }

    func test_independentFullSync_cancelsHeldDebounceWithoutCancelingRelisten() async throws {
        _ = await proClientAfterAPull()
        let gate = CASDropQueueClient()
        await gate.resetAndHold()
        player.sendRelistenWrite(episodeUrl: "https://example.com/shared.mp3") { await gate.waitOnly("shared") }
        await waitUntil("shared write") { await gate.addedIDs == ["shared"] }
        player.installQueueMembershipPush()
        audio.appendToQueue([item("later")])
        let prior = try XCTUnwrap(player.queuePushTask)
        await waitUntil("debounce waiter") { self.player.relistenWaiterCount == 1 }
        var priorReturned = false
        let priorObserver = Task { await prior.value; priorReturned = true }
        let independent = Task { _ = await self.player.syncQueueWithServer() }
        let deadline = Date().addingTimeInterval(0.5)
        while !priorReturned && Date() < deadline { await Task.yield() }
        XCTAssertTrue(priorReturned, "independent full sync must cancel its prior debounce promptly")
        XCTAssertTrue(prior.isCancelled)
        XCTAssertNil(player.queuePushTask)
        await gate.release("shared")
        await independent.value; await priorObserver.value
        XCTAssertEqual(player.relistenWaiterCount, 0)
        let cancellations = await gate.cancelledIDs
        XCTAssertTrue(cancellations.isEmpty)
    }

    private func waitUntil(_ what: String, _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !(await condition()) {
            if Date() > deadline { XCTFail("timed out waiting for \(what)"); return }
            await Task.yield()
        }
    }

    private func assertHeldPlayedDrop(ids: [String], before: String?, expected: [String],
                                      invalidation: String? = nil, duringFullSync: Bool = false,
                                      sharedAudioURL: Bool = false, expectedUploadIDs: [String]? = nil,
                                      expectedSortOrders: [Int]? = nil, newPlayedDuringWait: Bool = false,
                                      earlyCompletion: Bool = false, syncAfterAdd: Bool = false, otherWriter: Bool = false, missingAck: Bool = false,
                                      responsePolicy: String? = nil, reverseRelease: Bool = false,
                                      externalBeforePull: Bool = false, externalDuringPull: Bool = false,
                                      localAdvanceDuringPull: Bool = false, addLandsDuringPull: Bool = false,
                                      confirmInitialQueue: Bool = false, rememberedFreeBeforePull: Bool = false, verifyProofConsumed: Bool = false, oneSidedMembership: Bool = false,
                                      removeBeforePull: Bool = false, emptyQueueBeforeDrop: Bool = false) async throws {
        let profile = "held-drop-\(UUID().uuidString)"
        let oldProfile = UserDefaults.standard.object(forKey: "activeProfileId")
        UserDefaults.standard.set(profile, forKey: "activeProfileId")
        let suite = "QueueMembershipPushTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = SettingsManager.withTestAccounts(defaults: defaults)
        settings.activeProfileId = profile
        let container = try ModelContainer(for: Podcast.self, Episode.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        context.autosaveEnabled = false
        let podcasts = PodcastManager(modelContext: context)
        player.podcastManager = podcasts
        player.settingsManager = settings
        podcasts.settingsManager = settings
        defer {
            audio.onQueueChanged = nil
            audio.onQueueMembershipChanged = nil
            podcasts.clearProfileData(profileId: profile)
            player.podcastManager = nil
            player.cancelInFlightPlaybackSync()
            defaults.removePersistentDomain(forName: suite)
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
            if let oldProfile { UserDefaults.standard.set(oldProfile, forKey: "activeProfileId") }
        }
        // Each table row starts from an empty local queue before its initial pull,
        // so the previously confirmed signature cannot suppress this row's push.
        audio.replaceQueue([])
        audio.currentItem = nil
        let spy = CASDropQueueClient()
        player.setSyncClient(spy, deviceId: "test-device")
        await player.playbackSyncTask?.value
        _ = await player.syncQueueWithServer()
        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Podcast")
        context.insert(podcast)
        let episodes = ids.map { id in
            let episode = Episode(guid: id, title: id, audioUrl: "https://example.com/\(sharedAudioURL ? "shared" : id).mp3",
                                  durationSeconds: 3600, podcast: podcast)
            episode.isPlayed = true
            context.insert(episode)
            return episode
        }
        let laterPlayed: Episode?
        if newPlayedDuringWait {
            let episode = Episode(guid: "later-played", title: "Later played",
                audioUrl: "https://example.com/later-played.mp3", durationSeconds: 3600, podcast: podcast)
            episode.isPlayed = true
            context.insert(episode)
            laterPlayed = episode
        } else { laterPlayed = nil }
        try context.save()
        podcasts.associateWithCurrentProfile(url: podcast.url)
        podcasts.subscriptions = [podcast]
        audio.currentItem = emptyQueueBeforeDrop ? nil : item("current")
        let current = audio.currentItem
        audio.replaceQueue(emptyQueueBeforeDrop ? [] : [item("a"), item("b")])
        if confirmInitialQueue { await player.pushQueueToProServer() }
        await spy.resetAndHold()
        if emptyQueueBeforeDrop { await spy.seedEmptyKnownQueue() }
        if oneSidedMembership {
            audio.replaceQueue([item("a"), item("local"), item("b")])
            await spy.seedRemoteAtMiddle()
        }
        await spy.setMissingAck(missingAck)
        await spy.setResponsePolicy(responsePolicy)
        if earlyCompletion { player.queuePushDebounce = .seconds(60) }
        var changes = 0
        audio.onQueueChanged = { changes += 1 }
        player.installQueueMembershipPush()
        let fullSync: Task<Void, Never>?
        if duringFullSync {
            await spy.holdNextPull()
            fullSync = Task { _ = await self.player.syncQueueWithServer() }
            await waitUntil("full sync pull parked") { await spy.pullIsHeld }
            XCTAssertTrue(player.isSyncingQueue)
        } else { fullSync = nil }
        var initialDropOrder = audio.queue.map(\.id)
        let dropIndex = before.flatMap { initialDropOrder.firstIndex(of: $0) } ?? initialDropOrder.count
        initialDropOrder.insert(contentsOf: ids, at: dropIndex)
        let initialBase = (UserDefaults.standard.object(forKey: "proQueueVersion") as? NSNumber)?.int64Value
        XCTAssertTrue(player.acceptEpisodeDrop(episodes.map { .episode($0) }, before: before))
        XCTAssertEqual(audio.queue.map(\.id), initialDropOrder)
        XCTAssertEqual(audio.currentItem, current)
        XCTAssertEqual(changes, 1, "local queue commits immediately and exactly once")
        var push: Task<Void, Never>
        if let fullSync {
            XCTAssertNil(player.queuePushTask, "active full sync owns the existing canonical upload")
            push = fullSync
        } else { push = try XCTUnwrap(player.queuePushTask) }
        await waitUntil("all additive requests sent") { await spy.addedIDs.count == ids.count }
        if earlyCompletion {
            for id in ids { await spy.release(id) }
            await waitUntil("completed early relisten cleanup") { !self.player.hasPendingRelistenWrite(episodeUrl: "https://example.com/played.mp3") }
            push.cancel()
            await push.value
            if removeBeforePull { audio.removeFromQueue(item("played")) }
            if rememberedFreeBeforePull { settings.proSettingsReadGated = true }
            if externalBeforePull { await spy.writeFromOtherDevice() }
            if externalDuringPull || localAdvanceDuringPull { await spy.holdNextPull() }
            if syncAfterAdd { push = Task { _ = await self.player.syncQueueWithServer() } }
            else { push = Task { await self.player.pushQueueToProServer() } }
        }
        if externalDuringPull || localAdvanceDuringPull {
            await waitUntil("pull after proven add") { await spy.pullIsHeld }
            if externalDuringPull { await spy.writeFromOtherDevice() }
            if localAdvanceDuringPull { UserDefaults.standard.set(99, forKey: "proQueueVersion") }
            await spy.releasePull()
        }
        if addLandsDuringPull {
            for id in ids { await spy.release(id) }
            await waitUntil("add completes inside held pull") { !self.player.hasPendingRelistenWrite(episodeUrl: "https://example.com/played.mp3") }
        }
        if duringFullSync { await spy.releasePull() }
        await waitUntil("canonical upload running or waiting for held relistens") {
            let uploads = await spy.uploads
            return !uploads.isEmpty || ids.allSatisfy {
                player.episodesWaitingForRelistenWrite.contains("https://example.com/\(sharedAudioURL ? "shared" : $0).mp3")
            }
        }
        let early = await spy.uploads
        if !earlyCompletion && !addLandsDuringPull { XCTAssertTrue(early.isEmpty, "canonical membership upload overtook held additive relisten") }
        let flags = await spy.addedFlags
        XCTAssertEqual(flags, Array(repeating: dropIndex == 0, count: ids.count))
        switch invalidation {
        case "cancel": push.cancel()
        case "tier": settings.proSettingsReadGated = true
        case "profile": settings.activeProfileId = "another-profile"
        case "client":
            player.setSyncClient(nil, deviceId: "test-device")
            await player.playbackSyncTask?.value
        case "remove":
            audio.removeFromQueue(item("played"))
            if !duringFullSync { push = try XCTUnwrap(player.queuePushTask) }
        case "queue":
            audio.appendToQueue([item("later")])
            if !duringFullSync { push = try XCTUnwrap(player.queuePushTask) }
        default: break
        }
        if let laterPlayed {
            XCTAssertTrue(player.acceptEpisodeDrop([.episode(laterPlayed)], before: "b"))
            await waitUntil("new additive sent during fence") { await spy.addedIDs.contains("later-played") }
            if !duringFullSync { push = try XCTUnwrap(player.queuePushTask) }
        }
        // Release one at a time: no final upload may escape while the other is held.
        let allWriteIDs = ids + (newPlayedDuringWait ? ["later-played"] : [])
        let releaseOrder = (sharedAudioURL || reverseRelease) ? Array(allWriteIDs.reversed()) : allWriteIDs
        if otherWriter { await spy.writeFromOtherDevice() }
        for (index, id) in releaseOrder.enumerated() {
            await spy.release(id)
            if index < releaseOrder.count - 1 {
                await waitUntil("released additive completed") { await spy.landedIDs.contains(id) }
                if newPlayedDuringWait {
                    await waitUntil("new additive fenced or canonical upload") {
                        let uploads = await spy.uploads
                        return !uploads.isEmpty || player.episodesWaitingForRelistenWrite.contains("https://example.com/later-played.mp3")
                    }
                }
                let partial = await spy.uploads
                XCTAssertTrue(partial.isEmpty)
            }
        }
        await push.value
        let uploads = await spy.uploads
        if let invalidation, invalidation != "queue", invalidation != "remove" {
            XCTAssertTrue(uploads.isEmpty, "\(invalidation): stale upload escaped after await")
        } else {
            XCTAssertEqual(uploads.count, 1)
            let attempts = await spy.attemptedBases
            XCTAssertEqual(attempts.count, otherWriter || missingAck || (responsePolicy != nil && responsePolicy != "failed") ? 2 : 1, "gapless acknowledgements must avoid stale-base409; uncertain batches must use fallback")
            if otherWriter || missingAck || responsePolicy != nil {
                XCTAssertEqual(attempts.first ?? nil, initialBase, "uncertain acknowledgements must not advance the captured baseline")
            }
            if let payload = uploads.last {
                XCTAssertEqual(payload.map(\.episodeGuid), expectedUploadIDs ?? expected)
                XCTAssertEqual(payload.map(\.sortOrder), expectedSortOrders ?? (0..<expected.count).map { $0 + 1 })
            }
            let events = await spy.events
            XCTAssertEqual(events.last, "queue.sync")
            XCTAssertEqual(Set(events.dropLast().filter { $0 != "remote.write" }),
                responsePolicy == "failed" ? [] : Set(allWriteIDs.map { "add.landed:\($0)" }))
        }
        let invalidated = invalidation != nil && invalidation != "queue" && invalidation != "remove"
        // Full sync retains its existing merge/adopt assignments; the drop itself was
        // asserted above to issue exactly one notification before the pull resumed.
        // The existing full-sync restore also retains the second GUID sharing a
        // deduplicated URL, producing one additional existing assignment.
        let syncAssignments = otherWriter || missingAck || syncAfterAdd || (responsePolicy != nil && responsePolicy != "failed") ? 2 : duringFullSync ? (invalidated ? 1 : sharedAudioURL ? 3 : 2) : 0
        XCTAssertEqual(changes, (invalidation == "queue" || invalidation == "remove" || newPlayedDuringWait || removeBeforePull ? 2 : 1) + syncAssignments,
                       "the fence adds no membership notification")
        XCTAssertEqual(audio.currentItem, current)
        if rememberedFreeBeforePull { XCTAssertFalse(player.queueWritesBlocked, "authoritative PULL must recover a remembered free verdict") }
        if verifyProofConsumed {
            await spy.reverseServerOrder()
            _ = await player.syncQueueWithServer()
            XCTAssertEqual(audio.queue.map(\.id), Array(expected.reversed()), "the prior add proof must never override a later remote reorder")
        }
    }

}


/// Owns server membership/order and CAS rather than mirroring what the player sends.
actor CASDropQueueClient: SyncClient {
    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { false }
    private var held = false
    private var parked: [String: CheckedContinuation<Void, any Error>] = [:]
    private(set) var addedIDs: [String] = []
    private(set) var addedFlags: [Bool] = []
    private(set) var landedIDs: [String] = []
    private(set) var cancelledIDs: [String] = []
    private(set) var uploads: [[QueueSyncItem]] = []
    private(set) var attemptedBases: [Int64?] = []
    private(set) var events: [String] = []
    private(set) var version: Int64 = 40
    private(set) var serverItems: [QueueSyncItem] = []
    private var missingAck = false
    private var responsePolicy: String?
    func setResponsePolicy(_ value: String?) { responsePolicy = value }
    func setMissingAck(_ value: Bool) { missingAck = value }
    func resetAndHold() {
        held = true; uploads = []; attemptedBases = []; events = []
        let seedIDs: [String] = ["a", "b"]
        serverItems = seedIDs.enumerated().map { index, id in
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml", episodeUrl: "https://example.com/\(id).mp3",
                          episodeGuid: id, sortOrder: index + 1, positionSec: 0)
        }
    }
    func release(_ id: String) { parked.removeValue(forKey: id)?.resume(); plainParked.removeValue(forKey: id)?.resume() }
    func waitOnly(_ id: String) async {
        addedIDs.append(id)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            // This user-action gate is deliberately independent of waiter cancellation.
            plainParked[id] = continuation
        }
        landedIDs.append(id)
    }
    private var plainParked: [String: CheckedContinuation<Void, Never>] = [:]
    private func cancel(_ id: String) {
        cancelledIDs.append(id)
        parked.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }
    func addToQueue(item: QueueSyncItem, addToTop: Bool) async throws -> Int? {
        let id = item.episodeGuid ?? ""
        addedIDs.append(id); addedFlags.append(addToTop)
        if held {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                    else { parked[id] = continuation }
                }
            } onCancel: { Task { await self.cancel(id) } }
        }
        try Task.checkCancellation()
        if responsePolicy == "failed" { throw URLError(.timedOut) }
        serverItems.removeAll { $0.episodeUrl == item.episodeUrl }
        if addToTop { serverItems.insert(item, at: 0) } else { serverItems.append(item) }
        version += 1
        landedIDs.append(id); events.append("add.landed:\(id)")
        if responsePolicy == "lost" { throw URLError(.networkConnectionLost) }
        if responsePolicy == "negative" { return -1 }
        if responsePolicy == "wrong" { return Int.max }
        if responsePolicy == "duplicate" { return Int(exactly: version - Int64(landedIDs.count - 1)) }
        return missingAck ? nil : Int(exactly: version)
    }
    func seedEmptyKnownQueue() { serverItems = [] }
    func seedRemoteAtMiddle() {
        serverItems.insert(QueueSyncItem(podcastUrl: "https://example.com/feed.xml", episodeUrl: "https://example.com/remote.mp3",
            episodeGuid: "remote", sortOrder: 2, positionSec: 0), at: 1)
    }
    func reverseServerOrder() { serverItems.reverse(); version += 1 }
    func writeFromOtherDevice() {
        serverItems.append(QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/remote.mp3", episodeGuid: "remote", sortOrder: serverItems.count + 1, positionSec: 0))
        version += 1; events.append("remote.write")
    }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        try await syncQueue(items: items, baseVersion: nil)
    }
    func syncQueue(items: [QueueSyncItem], baseVersion: Int64?) async throws -> QueueSyncResult {
        attemptedBases.append(baseVersion)
        if let baseVersion, baseVersion != version { throw YourPodsProError.conflict }
        serverItems = items; version += 1
        uploads.append(items); events.append("queue.sync")
        return QueueSyncResult(items: serverItems, droppedItems: [], version: version)
    }
    private var holdPull = false
    private var parkedPull: CheckedContinuation<Void, Never>?
    var pullIsHeld: Bool { parkedPull != nil }
    func holdNextPull() { holdPull = true }
    func releasePull() { holdPull = false; parkedPull?.resume(); parkedPull = nil }
    func getQueue() async throws -> [QueueSyncItem] { try await getQueueWithVersion().items }
    func getQueueWithVersion() async throws -> QueueSyncPullResult {
        if holdPull { await withCheckedContinuation { parkedPull = $0 } }
        return QueueSyncPullResult(items: serverItems, version: version)
    }
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
}

/// Answers "not modified" for every feed, so the orchestrators' feed refresh runs with no network.
// Concurrency-safety: stateless; every method returns a constant.
private final class QueueFenceUnchangedFeedFetcher: FeedFetching, @unchecked Sendable {
    func invalidateValidators(for urls: [String]) async {}
    func fetchFeed(url feedUrl: String,
                   authHeader: String?) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? { nil }
}

/// Shared evidence for per-profile, factory and public-entry regressions. It runs the
/// actual player and orchestrator against the same CAS server used by drop tests.
@MainActor
func assertRelistenQueueFenceProfile(_ type: ProfileType?, publicEntry: Bool,
                                    file: StaticString = #filePath, line: UInt = #line) async throws {
    let profileID = "queue-fence-orch-\(UUID().uuidString)"
    let keys = ["activeProfileId", "serverProfiles", "proQueueVersion", "hasCompletedInitialQueuePull",
                PlayerManager.proQueueSyncServerGuidsKey, PlayerManager.proQueueStateAccountKey, "episodeActionMap"]
    let previous = keys.reduce(into: [String: Any]()) { values, key in
        values[key] = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
    }
    let suite = "QueueFenceFactory.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite), file: file, line: line)
    let settings = SettingsManager.withTestAccounts(defaults: defaults)
    let profile = ServerProfile(id: profileID, name: "Fence", baseUrl: "https://example.com",
        username: "queue-fence@example.com", deviceId: "test", profileType: type ?? .gpodder)
    let encoded = try JSONEncoder().encode([profile])
    UserDefaults.standard.set(profileID, forKey: "activeProfileId")
    UserDefaults.standard.set(encoded, forKey: "serverProfiles")
    defaults.set(encoded, forKey: "serverProfiles"); settings.activeProfileId = profileID
    let container = try ModelContainer(for: Podcast.self, Episode.self,
        configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    container.mainContext.autosaveEnabled = false
    let manager = PodcastManager(modelContext: container.mainContext, feedFetcher: QueueFenceUnchangedFeedFetcher())
    let audio = AudioManager()
    try await audio.awaitQueueRestoration()
    audio.replaceQueue([]); audio.currentItem = nil
    let player = PlayerManager(audioManager: audio)
    let download = DownloadManager()
    manager.settingsManager = settings; manager.downloadManager = download
    player.settingsManager = settings; player.podcastManager = manager
    let client = CASDropQueueClient()
    // Seed the same known server baseline on every profile. Dispatch, rather than
    // a capability gate, must keep gPodder/Vault away from the canonical fence.
    player.setSyncClient(client, deviceId: "test")
    await player.playbackSyncTask?.value
    _ = await player.syncQueueWithServer()
    await client.resetAndHold()
    let syncClient: (any SyncClient)? = type == nil ? nil : client
    manager.setSyncClient(syncClient, deviceId: "test")
    let podcast = Podcast(url: "https://example.com/feed.xml", title: "Podcast")
    let played = Episode(guid: "played", title: "Played", audioUrl: "https://example.com/played.mp3", podcast: podcast)
    played.isPlayed = true
    container.mainContext.insert(podcast); container.mainContext.insert(played)
    try container.mainContext.save()
    let makeItem: (String) -> QueueItem = { id in
        QueueItem(id: id, title: id, podcastTitle: "Podcast", audioUrl: "https://example.com/\(id).mp3",
            artworkUrl: nil, durationSeconds: 3600, positionSeconds: 0, podcastUrl: podcast.url, pubDate: nil)
    }
    audio.replaceQueue([makeItem("a"), makeItem("b")])
    manager.associateWithCurrentProfile(url: podcast.url)
    manager.subscriptions = [podcast]
    XCTAssertTrue(player.acceptEpisodeDrop([.episode(played)], before: "b"), file: file, line: line)
    // The profile evidence has no RSS network dependency. A Pro or gPodder pass re-adopts the podcast (recovery) and
    // refreshes its feed, so the fetcher answers "unchanged": with the real one, a slow `example.com` under load held the
    // pass past the 3-second deadline below.
    manager.subscriptions = []
    var deadline = Date().addingTimeInterval(10)
    while !(await client.addedIDs.contains("played")) && Date() < deadline { await Task.yield() }
    if type == .yourpodsPro {
        await client.release("played")
        deadline = Date().addingTimeInterval(10)
        while player.hasPendingRelistenWrite(episodeUrl: "https://example.com/played.mp3") && Date() < deadline { await Task.yield() }
    }
    var returned = false
    let call = Task {
        if publicEntry {
            _ = await manager.refreshAndSync(playerManager: player, downloadManager: download,
                settingsManager: settings, strategy: .serverWins)
        } else {
            let orchestrator = SyncOrchestratorFactory.make(profile: type == nil ? nil : profile,
                podcastManager: manager, syncClient: syncClient)
            _ = await orchestrator.sync(podcastManager: manager, playerManager: player,
                downloadManager: download, settingsManager: settings, conflictStrategy: .serverWins)
        }
        returned = true
    }
    deadline = Date().addingTimeInterval(3)
    while !returned && Date() < deadline { await Task.yield() }
    XCTAssertTrue(returned, "non-Pro dispatch must never wait at the queue fence", file: file, line: line)
    if !returned { call.cancel() }
    await client.release("played")
    await call.value
    let uploads = await client.uploads
    if type == .yourpodsPro {
        XCTAssertEqual(uploads.count, 1, file: file, line: line)
        XCTAssertEqual(uploads.last?.map(\.episodeGuid), ["a", "played", "b"], file: file, line: line)
        let attempts = await client.attemptedBases
        XCTAssertEqual(attempts.count, 1, file: file, line: line)
    } else {
        XCTAssertTrue(uploads.isEmpty, "only Pro may run the canonical queue fence/upload", file: file, line: line)
    }
    deadline = Date().addingTimeInterval(10)
    while player.hasPendingRelistenWrite(episodeUrl: "https://example.com/played.mp3") && Date() < deadline { await Task.yield() }
    await player.playbackSyncTask?.value
    manager.clearProfileData(profileId: profileID)
    defaults.removePersistentDomain(forName: suite)
    for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition", "savedPlaybackEventTime"] {
        UserDefaults.standard.removeObject(forKey: key)
    }
    for key in keys { UserDefaults.standard.removeObject(forKey: key) }
    for (key, value) in previous { UserDefaults.standard.set(value, forKey: key) }
}

// MARK: - The playlist lane

/// A playlist run's `/queue/add`s go through their own paced lane: one at a
/// time, in the order enqueued. Every other add (a hand relisten, a parked return, a search preview, a shared link, a drop) goes out
/// at once, as before. In the lane: a 429 waits its `Retry-After` with no cap, and the wait ends early on an account change; a 5xx
/// or network failure backs off 2, 4, 8, 16, then 32 s, and the sixth drains the lane; any other answer is definite; each attempt
/// first re-checks the account, the row and whether the episode was marked played here since (an event, never a store read).
/// Each add is fenced at enqueue: the queue push and the playback push wait for it only up to
/// `playlistLaneFenceDeadline`, and a full sync skips its queue step while lane adds are still pending past it, then the drained
/// lane asks for a push. Each add notes a relisten while it is pending. The waits are injected: nothing here really sleeps.
@MainActor
final class PlaylistLaneTests: XCTestCase {
    private var audio: AudioManager!
    private var player: PlayerManager!
    private var sleeps: SleepLog!

    /// The waits the lane asked for, in order. None is really slept.
    actor SleepLog {
        private(set) var waits: [Duration] = []
        func record(_ wait: Duration) { waits.append(wait) }
    }

    /// A wait that never ends by itself: it ends only when its task is cancelled. Never sleeps.
    actor ParkedWait {
        private var parked: [CheckedContinuation<Void, any Error>] = []
        var count: Int { parked.count }
        func wait() async throws {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    parked.append(continuation)
                }
            } onCancel: { Task { await self.cancelAll() } }
        }
        func cancelAll() { parked.forEach { $0.resume(throwing: CancellationError()) }; parked = [] }
    }

    private static let stateKeys = [
        "proQueueSyncCompleted", "proQueueVersion", "hasCompletedInitialQueuePull",
        "proQueueReadGated", "proQueueServerVerdict", "proSettingsReadGated",
        SettingsManager.proTierAccountKey, PlayerManager.proQueueSyncServerGuidsKey, PlayerManager.proQueueStateAccountKey,
    ]

    override func setUp() async throws {
        try await super.setUp()
        clearAudioPersistenceDefaults()
        Self.stateKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        audio = AudioManager()
        try await audio.awaitQueueRestoration()
        player = PlayerManager(audioManager: audio)
        player.queuePushDebounce = .zero
        let sleeps = SleepLog()
        self.sleeps = sleeps
        player.queueAddSleep = { wait in await sleeps.record(wait) }
    }

    override func tearDown() async throws {
        audio.onQueueMembershipChanged = nil
        clearAudioPersistenceDefaults()
        Self.stateKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        player = nil
        audio = nil
        sleeps = nil
        try await super.tearDown()
    }

    private func url(_ id: String) -> String { "https://example.com/\(id).mp3" }

    private func item(_ id: String) -> QueueItem {
        QueueItem(id: id, title: id, podcastTitle: "Podcast", audioUrl: url(id), artworkUrl: nil, durationSeconds: 3600,
                  positionSeconds: 0, podcastUrl: "https://example.com/feed.xml", pubDate: nil)
    }

    /// One playlist add per id, through the entry point a run uses for an episode the library does not hold.
    private func laneAdds(_ ids: [String]) {
        for id in ids {
            XCTAssertTrue(player.enqueueExternalItem(item(id), playNext: false, playlistLane: true), "\(id) joined Up Next")
        }
    }

    private func wire(_ client: any SyncClient) async {
        player.setSyncClient(client, deviceId: "test-device")
        await player.playbackSyncTask?.value
    }

    /// Polls until no playlist add of `ids` is in the lane any more. Never sleeps.
    private func waitUntilSettled(_ ids: [String], file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(10)
        while ids.contains(where: { player.hasPendingRelistenWrite(episodeUrl: url($0)) }) && Date() < deadline {
            await Task.yield()
        }
        XCTAssertFalse(ids.contains { player.hasPendingRelistenWrite(episodeUrl: url($0)) }, "the adds never settled",
                       file: file, line: line)
    }

    private func waitUntil(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !(await condition()) {
            if Date() > deadline { XCTFail("timed out waiting for \(what)", file: file, line: line); return }
            await Task.yield()
        }
    }

    // MARK: - One lane, for playlist runs only

    func test_playlistAdds_goOneAtATime_inOrder() async {
        let spy = ScriptedQueueAddClient()
        await wire(spy)
        let ids = (1...20).map { "e\($0)" }

        laneAdds(ids)
        await waitUntilSettled(ids)

        let sent = await spy.addedUrls
        XCTAssertEqual(sent, ids.map(url), "every add is sent once, in the order enqueued")
        let most = await spy.maxInFlight
        XCTAssertEqual(most, 1, "one add at a time: never two in flight")
        let waits = await sleeps.waits
        XCTAssertEqual(waits, [], "nothing failed, so nothing waited")
        XCTAssertEqual(player.episodeAddAcknowledgementCount, 20,
                       "each landed add keeps its acknowledgement for the next canonical queue push")
    }

    /// The lane paces a playlist run only. A single add (here a search preview's) goes out at once, ahead of 20 playlist
    /// adds still waiting.
    func test_aSingleAdd_whilePlaylistAddsArePending_goesOutAtOnce() async {
        let spy = ScriptedQueueAddClient()
        await spy.holdEveryAdd()
        await wire(spy)
        let ids = (1...20).map { "e\($0)" }
        laneAdds(ids)
        await waitUntil("the first playlist add in flight") { await spy.parkedCount == 1 }

        XCTAssertTrue(player.enqueueExternalItem(item("single"), playNext: false))
        await waitUntil("the single add sent") { await spy.addedUrls.contains(self.url("single")) }

        let sent = await spy.addedUrls
        XCTAssertEqual(sent, [url("e1"), url("single")], "the single add did not wait for the 19 playlist adds still queued")
        await spy.releaseAll()
        await waitUntilSettled(ids)
        await waitUntil("the single add landed") { !self.player.hasPendingRelistenWrite(episodeUrl: self.url("single")) }
    }

    // MARK: - Retries

    func test_playlistAdd_429_waitsRetryAfter_withNoCap() async {
        let spy = ScriptedQueueAddClient()
        await spy.setScript(Array(repeating: .fail(YourPodsProError.rateLimited(retryAfterSec: 7)), count: 8))
        await wire(spy)

        laneAdds(["e1", "e2"])
        await waitUntilSettled(["e1", "e2"])

        let sent = await spy.addedUrls
        XCTAssertEqual(sent, Array(repeating: url("e1"), count: 9) + [url("e2")],
                       "eight 429s, each followed by the same add again: 429s count toward no cap")
        let waits = await sleeps.waits
        XCTAssertEqual(waits, Array(repeating: .seconds(7), count: 8), "each 429's Retry-After")
    }

    /// The sixth 5xx or network failure gives up on the add and drains the lane: the adds still queued are dropped, unsent,
    /// and their fences released. An add enqueued afterwards goes out.
    func test_playlistAdd_5xx_backsOffSixTimes_thenTheLaneDrains() async {
        let rows: [(why: String, error: any Error)] = [
            ("a 5xx", YourPodsProError.serverError(503)),
            ("the network, as the Pro client reports it", YourPodsProError.connectionFailed(host: "example.com", reason: "offline")),
            ("the network, as a bare URLError", URLError(.notConnectedToInternet)),
        ]
        for row in rows {
            let spy = ScriptedQueueAddClient()
            await spy.setScript(Array(repeating: .fail(row.error), count: 6))
            await wire(spy)
            let sleeps = SleepLog()
            player.queueAddSleep = { wait in await sleeps.record(wait) }
            audio.replaceQueue([])

            laneAdds(["e1", "e2", "e3"])
            await waitUntilSettled(["e1", "e2", "e3"])

            let sent = await spy.addedUrls
            XCTAssertEqual(sent, Array(repeating: url("e1"), count: 6), "\(row.why): six attempts, then e2 and e3 are dropped unsent")
            let waits = await sleeps.waits
            XCTAssertEqual(waits, [.seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(32)],
                           "\(row.why): 2, 4, 8, 16, then 32 s between the six attempts")
            XCTAssertEqual(player.episodeAddAcknowledgementCount, 1, "\(row.why): only the add that was sent keeps an acknowledgement")

            laneAdds(["e4"])
            await waitUntilSettled(["e4"])
            let after = await spy.addedUrls
            XCTAssertEqual(after.last, url("e4"), "\(row.why): an add enqueued after the drain goes out")
            _ = await player.syncQueueWithServer()   // the canonical batch consumes the acknowledgements
        }
    }

    func test_playlistAdd_429sAndBackoffs_countOnlyTheBackoffsTowardTheCap() async {
        let spy = ScriptedQueueAddClient()
        await spy.setScript([.fail(YourPodsProError.rateLimited(retryAfterSec: 3)), .fail(YourPodsProError.serverError(500)),
                             .fail(YourPodsProError.rateLimited(retryAfterSec: 5))]
                            + Array(repeating: .fail(YourPodsProError.serverError(502)), count: 5))
        await wire(spy)

        laneAdds(["e1"])
        await waitUntilSettled(["e1"])

        let sent = await spy.addedUrls
        XCTAssertEqual(sent.count, 8, "two 429s and six 5xx: the sixth 5xx gives up")
        let waits = await sleeps.waits
        XCTAssertEqual(waits, [.seconds(3), .seconds(2), .seconds(5), .seconds(4), .seconds(8), .seconds(16), .seconds(32)],
                       "a 429 waits its Retry-After; a 5xx waits the backoff for its own count")
    }

    func test_playlistAdd_definite4xx_isNotRetried_andTheLaneGoesOn() async {
        let rows: [any Error] = [
            YourPodsProError.httpError(404), YourPodsProError.httpError(400), YourPodsProError.unauthorized,
            YourPodsProError.forbidden, YourPodsProError.subscriptionRequired(nil), YourPodsProError.conflict,
        ]
        for error in rows {
            let spy = ScriptedQueueAddClient()
            await spy.setScript([.fail(error)])
            await wire(spy)
            audio.replaceQueue([])

            laneAdds(["e1", "e2"])
            await waitUntilSettled(["e1", "e2"])

            let sent = await spy.addedUrls
            XCTAssertEqual(sent, [url("e1"), url("e2")], "\(error): definite, so sent once, and the next add follows")
            let waits = await sleeps.waits
            XCTAssertEqual(waits, [], "\(error): nothing waited")
        }
    }

    /// The three retry classes, over every way an add can fail.
    func test_queueAddRetry_classifiesEveryAnswer() {
        let rows: [(error: any Error, expected: PlayerManager.QueueAddRetry)] = [
            (YourPodsProError.rateLimited(retryAfterSec: 7), .after(seconds: 7)),
            (YourPodsProError.serverError(500), .backoff),
            (YourPodsProError.serverError(503), .backoff),
            (YourPodsProError.connectionFailed(host: "h", reason: "r"), .backoff),
            (YourPodsProError.sessionRefreshFailed(host: "h", reason: "r"), .backoff),
            (YourPodsProError.requestCancelled, .backoff),
            (YourPodsProError.invalidResponse, .backoff),
            (URLError(.timedOut), .backoff),
            (URLError(.networkConnectionLost), .backoff),
            (YourPodsProError.httpError(400), .never),
            (YourPodsProError.httpError(404), .never),
            (YourPodsProError.httpError(422), .never),
            (YourPodsProError.unauthorized, .never),
            (YourPodsProError.forbidden, .never),
            (YourPodsProError.accountLocked, .never),
            (YourPodsProError.subscriptionRequired(nil), .never),
            (YourPodsProError.conflict, .never),
            (YourPodsProError.conflictStale, .never),
            (YourPodsProError.invalidURL, .never),
            (CancellationError(), .never),
            (EncodingError.invalidValue(0, .init(codingPath: [], debugDescription: "")), .never),
        ]
        for row in rows {
            XCTAssertEqual(PlayerManager.queueAddRetry(after: row.error), row.expected, "\(row.error)")
        }
    }

    // MARK: - An account change

    /// The old account's adds still in the lane are dropped, unsent: when the client is replaced, and when the active profile's
    /// tier account changes under the same client.
    func test_playlistAdd_accountChange_dropsTheOldAccountsRemainingAdds() async throws {
        for change in ["the client", "the tier account"] {
            audio.replaceQueue([])
            let suite = "PlaylistLaneTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = SettingsManager.withTestAccounts(defaults: defaults)
            let profiles = [
                ServerProfile(id: "A", name: "A", baseUrl: "https://api.yourpods.app", username: "a@example.com",
                              deviceId: "test-device", profileType: .yourpodsPro),
                ServerProfile(id: "B", name: "B", baseUrl: "https://api.yourpods.app", username: "b@example.com",
                              deviceId: "test-device", profileType: .yourpodsPro),
            ]
            defaults.set(try JSONEncoder().encode(profiles), forKey: "serverProfiles")
            settings.activeProfileId = "A"
            player.settingsManager = settings
            let spy = ScriptedQueueAddClient()
            await spy.holdEveryAdd()
            await wire(spy)
            XCTAssertFalse(player.queueWritesBlocked, "precondition [\(change)]")

            laneAdds(["e1", "e2", "e3"])
            await waitUntil("[\(change)] the first add in flight") { await spy.parkedCount == 1 }
            let other = ScriptedQueueAddClient()
            if change == "the client" {
                await wire(other)
            } else {
                settings.activeProfileId = "B"
                XCTAssertEqual(settings.activeTierAccount, "b@example.com", "precondition: the tier account changed")
            }
            await spy.releaseAll()
            await waitUntilSettled(["e1", "e2", "e3"])

            let oldSent = await spy.addedUrls
            XCTAssertEqual(oldSent, [url("e1")], "[\(change)] only the add already in flight was sent")
            let newSent = await other.addedUrls
            XCTAssertEqual(newSent, [], "[\(change)] the old account's adds never reach the new one")
            XCTAssertEqual(player.episodeAddAcknowledgementCount, 1, "[\(change)] the dropped adds leave no acknowledgement")
            _ = await player.syncQueueWithServer()
            player.settingsManager = nil
        }
    }

    /// A 429's wait (up to 300 s) ends at once when the client changes, and the old account's adds are dropped then, not
    /// after the wait.
    func test_playlistAdd_retryWait_endsEarly_whenTheClientChanges() async {
        let parked = ParkedWait()
        player.queueAddSleep = { _ in try await parked.wait() }
        let spy = ScriptedQueueAddClient()
        await spy.setScript([.fail(YourPodsProError.rateLimited(retryAfterSec: 300))])
        await wire(spy)

        laneAdds(["e1", "e2"])
        await waitUntil("e1 waits out its Retry-After") { await parked.count == 1 }
        let other = ScriptedQueueAddClient()
        await wire(other)
        await waitUntilSettled(["e1", "e2"])

        let oldSent = await spy.addedUrls
        XCTAssertEqual(oldSent, [url("e1")], "e1 is not sent again to the old account")
        let newSent = await other.addedUrls
        XCTAssertEqual(newSent, [], "nor to the new one, and neither is e2")
    }

    // MARK: - Fenced at enqueue

    /// Within `playlistLaneFenceDeadline` a canonical queue push waits for every playlist add enqueued before it, queued or in
    /// flight. The deadline here is an hour; the adds are released long before it.
    func test_queuePush_waitsForPlaylistAddsStillQueued_withinTheDeadline() async {
        player.playlistLaneFenceDeadline = .seconds(3600)
        let spy = ScriptedQueueAddClient()
        await wire(spy)
        _ = await player.syncQueueWithServer()
        await spy.holdEveryAdd()
        await spy.forgetEvents()

        laneAdds(["e1", "e2"])
        await waitUntil("the first add in flight") { await spy.parkedCount == 1 }
        let push = Task { await self.player.pushQueueToProServer() }
        await waitUntil("the push waits at the fence") { self.player.relistenWaiterCount == 1 }
        await spy.releaseOne()
        await waitUntil("the second add in flight") {
            let held = await spy.parkedCount
            let sent = await spy.addedUrls.count
            return held == 1 && sent == 2
        }
        let early = await spy.events
        XCTAssertFalse(early.contains("queue.sync"), "the push went out while an add it was fenced on had not landed: \(early)")
        await spy.releaseOne()
        await push.value

        let events = await spy.events
        XCTAssertEqual(events, ["add:\(url("e1"))", "add:\(url("e2"))", "queue.sync"],
                       "the push waits for every playlist add enqueued before it, queued or sent")
    }

    /// FIRST: past the deadline the queue push goes ahead without the held adds, and still converges. The push drops the
    /// row finished on another device (`completed`) on the server and leaves it here; then the adds land (un-completing it) and the
    /// next full sync leaves Up Next and the server holding every row, none finished.
    func test_aPushThatOvertakesPlaylistAdds_converges_afterTheAddsLandAndTheNextFullSync() async {
        let server = CompletingQueueServer()
        await wire(server)
        audio.replaceQueue([item("a"), item("b")])
        _ = await player.syncQueueWithServer()
        await server.finishElsewhere(url("P1"))
        await server.holdEveryAdd()
        player.playlistLaneFenceDeadline = .zero
        player.installQueueMembershipPush()
        let pushesBefore = await server.syncCount

        laneAdds(["P1", "P2"])
        await waitUntil("the push went out while the adds are held") { await server.syncCount > pushesBefore }
        let addsLandedDuringPush = await server.events.filter { $0.hasPrefix("add:") }
        XCTAssertEqual(addsLandedDuringPush, [], "precondition: the push overtook the held adds")
        let heldPush = await server.items.map(\.episodeGuid)
        XCTAssertEqual(heldPush, ["a", "b", "P2"], "the server dropped P1, finished elsewhere, from the push")
        XCTAssertEqual(audio.queue.map(\.id), ["a", "b", "P1", "P2"], "the debounced push leaves the dropped row here")

        await server.releaseAll()
        await waitUntilSettled(["P1", "P2"])
        await player.queuePushTask?.value
        _ = await player.syncQueueWithServer()

        XCTAssertEqual(Set(audio.queue.map(\.id)), ["a", "b", "P1", "P2"], "Up Next holds every row: \(audio.queue.map(\.id))")
        let serverItems = await server.items.compactMap(\.episodeGuid)
        XCTAssertEqual(Set(serverItems), ["a", "b", "P1", "P2"], "and so does the server: \(serverItems)")
        let finished = await server.completed
        XCTAssertEqual(finished, [], "the add un-completed P1")
    }

    /// A full sync while playlist adds are still pending past the deadline skips its queue step (no pull, no push), so it
    /// cannot drop a row whose add is still queued. The drained lane asks for a queue push, and the next full sync leaves every
    /// row in Up Next and on the server. P1 and P2 are both finished on another device; P2's add is queued behind P1's.
    func test_aFullSyncDuringPendingPlaylistAdds_skipsItsQueueStep_andTheDrainedLanePushes_andEveryRowStays() async {
        let server = CompletingQueueServer()
        await wire(server)
        audio.replaceQueue([item("a"), item("b")])
        _ = await player.syncQueueWithServer()
        await server.finishElsewhere(url("P1"))
        await server.finishElsewhere(url("P2"))
        await server.holdEveryAdd()
        player.playlistLaneFenceDeadline = .zero

        laneAdds(["P1", "P2"])
        await waitUntil("P1 in flight") { await server.parkedCount == 1 }
        let pullsBefore = await server.pullCount
        let pushesBefore = await server.syncCount
        _ = await player.syncQueueWithServer()

        let pulls = await server.pullCount
        let pushes = await server.syncCount
        XCTAssertEqual(pulls, pullsBefore, "the queue step was skipped: no pull")
        XCTAssertEqual(pushes, pushesBefore, "and no push")
        XCTAssertEqual(audio.queue.map(\.id), ["a", "b", "P1", "P2"], "no row left Up Next")

        await server.releaseAll()
        await waitUntilSettled(["P1", "P2"])
        await waitUntil("the drained lane's push") { await server.syncCount > pushesBefore }
        await player.queuePushTask?.value
        _ = await player.syncQueueWithServer()

        XCTAssertEqual(Set(audio.queue.map(\.id)), ["a", "b", "P1", "P2"], "Up Next holds every row: \(audio.queue.map(\.id))")
        let serverItems = await server.items.compactMap(\.episodeGuid)
        XCTAssertEqual(Set(serverItems), ["a", "b", "P1", "P2"], "and so does the server: \(serverItems)")
        let finished = await server.completed
        XCTAssertEqual(finished, [], "both adds un-completed their episode")
    }

    // MARK: - A pending add notes a relisten

    /// The note is taken at enqueue and withdrawn when the add is dropped; a landed add confirms it.
    func test_aDroppedPlaylistAdd_leavesNoRelistenNote_andALandedOneConfirmsIt() async throws {
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcasts = PodcastManager(modelContext: container.mainContext)
        player.podcastManager = podcasts
        defer { player.podcastManager = nil }
        let notes = podcasts.episodeActionSync!
        let spy = ScriptedQueueAddClient()
        await spy.holdEveryAdd()
        await wire(spy)

        laneAdds(["e1", "e2"])
        XCTAssertTrue(notes.hasRecentLocalRelisten(guid: "e2", audioUrl: url("e2")), "noted at enqueue")
        await waitUntil("e1 in flight") { await spy.parkedCount == 1 }
        audio.removeFromQueue(item("e2"))
        await spy.releaseAll()
        await waitUntilSettled(["e1", "e2"])

        XCTAssertFalse(notes.hasRecentLocalRelisten(guid: "e2", audioUrl: url("e2")), "the dropped add's note is withdrawn")
        XCTAssertTrue(notes.hasRecentLocalRelisten(guid: "e1", audioUrl: url("e1")), "the landed add's note stays, confirmed")
        XCTAssertFalse(notes.relistenSupersedesWindow(guid: "e1", audioUrl: url("e1"), pulledAt: Date()),
                       "a pull that starts after the landing is not superseded")
    }

    // MARK: - The lane reads no store

    /// No synchronous SwiftData on the main thread: the lane keeps trying while the app is in the
    /// background (retries, 429 waits), so nothing in its section of PlayerManager reads the store, for any profile: no played-state
    /// fetch, no episode lookup, no context. It hears of a mark from `noteEpisodesMarkedPlayed` instead. The section runs from the
    /// lane's MARK to the next one; the three entry points must be inside it, so a moved function cannot read as clean.
    func test_theLaneSection_readsNoStore() throws {
        let file = SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/State/PlayerManager.swift")
        let raw = Array(try String(contentsOf: file, encoding: .utf8))
        let code = SourceScanning.masked(String(raw))
        let start = try XCTUnwrap(SourceScanning.indices(of: "// MARK: - The playlist lane", in: raw).first, "the lane's MARK moved")
        let end = try XCTUnwrap(SourceScanning.indices(of: "// MARK: - ", in: raw).first { $0 > start }, "no MARK after the lane")
        let section = String(code[start..<end])
        for entry in ["func enqueuePlaylistAdd(", "func deliverPlaylistAdd(", "func noteEpisodesMarkedPlayed("] {
            XCTAssertTrue(section.contains(entry), "\(entry) sits in the lane's section, so the scan covers it")
        }
        for read in ["playedStatus(", "episodes(withGuids", "subscribedEpisode(", "isEpisodePlayed(", "episode(guid:",
                     "FetchDescriptor", ".fetch(", "modelContext"] {
            XCTAssertFalse(section.contains(read), "the playlist lane reads the store: \(read)")
        }
    }

    /// No lane sends without queue sync (gPodder, Nextcloud): nothing goes out, no note is kept, and nothing is left tracked once
    /// its adds settle. Vault has no client, so `enqueuePlaylistAdd` returns before it tracks anything. Control: a Pro client sends.
    func test_aLaneThatCannotSend_sendsNothing_andKeepsNothing() async throws {
        try await withLibrary(holding: []) { library in
            for sends in [false, true] {
                audio.replaceQueue([])
                let spy = ScriptedQueueAddClient()
                await spy.setSupportsQueueSync(sends)
                await wire(spy)

                laneAdds(["e1", "e2"])
                await waitUntilSettled(["e1", "e2"])
                await waitUntil("[sends: \(sends)] nothing left tracked") { self.player.playlistLaneTrackedCount == 0 }

                let sent = await spy.addedUrls
                XCTAssertEqual(sent.isEmpty, !sends, "[sends: \(sends)] \(sent)")
                if !sends {
                    XCTAssertFalse(library.podcasts.episodeActionSync.hasRecentLocalRelisten(guid: "e1", audioUrl: url("e1")),
                                   "no note is kept for an add that is never sent")
                }
            }
        }
    }

    /// The playback push for an episode waits for that episode's own playlist add, with no deadline, until the add answers.
    /// A landing, a definite refusal and a drop (its row left Up Next) each release it. e2's add waits behind e1's held one.
    func test_playbackPush_waitsForItsOwnPlaylistAdd_untilItLandsFailsOrIsDropped() async {
        player.playlistLaneFenceDeadline = .zero
        let rows: [(answer: String, script: [ScriptedQueueAddClient.Answer], e2Sent: Bool)] = [
            ("lands", [], true),
            ("is refused", [.ok(nil), .fail(YourPodsProError.httpError(404))], true),
            ("is dropped", [], false),
        ]
        for row in rows {
            audio.replaceQueue([])
            let spy = ScriptedQueueAddClient()
            await spy.setScript(row.script)
            await spy.holdEveryAdd()
            await wire(spy)
            laneAdds(["e1", "e2"])
            await waitUntil("[\(row.answer)] e1 in flight") { await spy.parkedCount == 1 }
            final class Done { var value = false }
            let done = Done()
            let push = Task { @MainActor in
                _ = await self.player.pushPlaybackWithCAS(item: self.item("e2"), positionSec: 0, nowPlaying: true, completed: false,
                                                          client: spy, eventTime: Date(), attempt: 1)
                done.value = true
            }
            await waitUntil("[\(row.answer)] the push waits for e2's add") {
                self.player.episodesWaitingForRelistenWrite.contains(self.url("e2"))
            }
            for _ in 0..<50 { await Task.yield() }
            XCTAssertFalse(done.value, "[\(row.answer)] the push waited past a zero lane deadline")

            if row.answer == "is dropped" { audio.removeFromQueue(item("e2")) }
            await spy.releaseAll()
            await push.value
            await waitUntilSettled(["e1", "e2"])

            XCTAssertTrue(done.value, "[\(row.answer)] the add's answer releases the push")
            let sent = await spy.addedUrls
            XCTAssertEqual(sent.contains(url("e2")), row.e2Sent, "[\(row.answer)] \(sent)")
        }
    }

    /// The client changes while an add's request is in flight, so no wait is running for
    /// `setSyncClient` to cancel. The 429 that answers it is not waited out: the client and the account are checked again before
    /// any wait, and the add is dropped at once.
    func test_playlistAdd_a429AnsweredAfterTheClientChanged_isDroppedWithNoWait() async {
        let spy = ScriptedQueueAddClient()
        await spy.setScript([.fail(YourPodsProError.rateLimited(retryAfterSec: 300))])
        await spy.holdEveryAdd()
        await wire(spy)

        laneAdds(["e1", "e2"])
        await waitUntil("e1 in flight") { await spy.parkedCount == 1 }
        let other = ScriptedQueueAddClient()
        await wire(other)
        await spy.releaseAll()
        await waitUntilSettled(["e1", "e2"])

        let waits = await sleeps.waits
        XCTAssertEqual(waits, [], "the 429's Retry-After is not waited out for an account that is gone")
        let oldSent = await spy.addedUrls
        XCTAssertEqual(oldSent, [url("e1")], "e1 is not sent again, and e2 never is")
        let newSent = await other.addedUrls
        XCTAssertEqual(newSent, [], "nothing reaches the new client")
    }

    /// An old account's add whose sixth transient failure answers after the client changed is dropped,
    /// not counted toward the cap, so it never drains the lane under the new account's add queued behind it.
    func test_playlistAdd_anOldAccountsSixthFailure_doesNotDrainTheNewAccountsAdd() async {
        let old = ScriptedQueueAddClient()
        await old.setScript(Array(repeating: .fail(YourPodsProError.serverError(503)), count: 6))
        await old.holdFromCall(6)
        await wire(old)

        laneAdds(["e1"])
        await waitUntil("e1's sixth attempt in flight") { await old.parkedCount == 1 }
        let new = ScriptedQueueAddClient()
        await wire(new)
        laneAdds(["e2"])
        await old.releaseAll()
        await waitUntilSettled(["e1", "e2"])

        let oldSent = await old.addedUrls
        XCTAssertEqual(oldSent, Array(repeating: url("e1"), count: 6), "precondition: e1's six attempts reached the old client")
        let newSent = await new.addedUrls
        XCTAssertEqual(newSent, [url("e2")], "the new account's add is not drained by the old account's sixth failure")
    }

    /// `setSyncClient` with the same client again (a re-wire of the same account) does not wake a waiting add early.
    func test_playlistAdd_retryWait_isNotCutShort_whenTheSameClientIsSetAgain() async {
        let parked = ParkedWait()
        player.queueAddSleep = { _ in try await parked.wait() }
        let spy = ScriptedQueueAddClient()
        await spy.setScript([.fail(YourPodsProError.rateLimited(retryAfterSec: 300))])
        await wire(spy)

        laneAdds(["e1"])
        await waitUntil("e1 waits out its Retry-After") { await parked.count == 1 }
        await wire(spy)
        for _ in 0..<50 { await Task.yield() }

        let sentDuringWait = await spy.addedUrls
        XCTAssertEqual(sentDuringWait, [url("e1")], "not sent again before its Retry-After ran out")
        let stillWaiting = await parked.count
        XCTAssertEqual(stillWaiting, 1, "the wait goes on")
        await parked.cancelAll()
        await waitUntilSettled(["e1"])
        let sent = await spy.addedUrls
        XCTAssertEqual(sent, [url("e1"), url("e1")], "once its wait ends, the same add is sent again")
    }

    // MARK: - Re-checked before each attempt

    func test_playlistAdd_rowRemovedBeforeItsTurn_isDropped_andItsFenceReleased() async {
        let spy = ScriptedQueueAddClient()
        await spy.holdEveryAdd()
        await wire(spy)

        laneAdds(["e1", "e2"])
        await waitUntil("e1 in flight") { await spy.parkedCount == 1 }
        audio.removeFromQueue(item("e2"))
        await spy.releaseAll()
        await waitUntilSettled(["e1", "e2"])

        let sent = await spy.addedUrls
        XCTAssertEqual(sent, [url("e1")], "e2 left Up Next before its turn: dropped, never sent")
        XCTAssertFalse(player.hasPendingRelistenWrite(episodeUrl: url("e2")), "its fence is released")
        XCTAssertEqual(player.episodeAddAcknowledgementCount, 1, "the dropped add leaves no acknowledgement")
    }

    /// Every local mark goes through one of four `PodcastManager` paths, and each tells the lane (an event, no store read):
    /// Mark Played, a bulk mark, a local finish, and the undo of a bulk Mark as Unplayed, which puts episodes back to played. The
    /// add still waiting for that episode is dropped, unsent.
    func test_playlistAdd_episodeMarkedPlayedSinceQueued_isDropped_andItsFenceReleased() async throws {
        typealias Step = @MainActor (MarkLibrary) -> Void
        let none: Step = { _ in }
        let paths: [(name: String, prepare: Step, mark: Step)] = [
            ("markEpisodeAsPlayed", none, { $0.podcasts.markEpisodeAsPlayed(podcastUrl: $0.podcast.url, episodeGuid: "e2") }),
            ("markEpisodesAsPlayed", none, { library in
                library.podcasts.markEpisodesAsPlayed([library.episodes["e2"]].compactMap { $0 }, for: library.podcast)
            }),
            ("markEpisodePlayedLocally", none, {
                $0.podcasts.markEpisodePlayedLocally(podcastUrl: $0.podcast.url, episodeGuid: "e2")
            }),
            ("undoBulkAction of Mark as Unplayed", { library in
                // Played, then bulk-marked unplayed before its playlist add: the undo puts it back to played.
                library.podcasts.subscriptions = [library.podcast]
                library.podcasts.markEpisodeAsPlayed(podcastUrl: library.podcast.url, episodeGuid: "e2")
                library.podcasts.markEpisodesAsUnplayed([library.episodes["e2"]].compactMap { $0 }, for: library.podcast)
            }, { library in
                guard let entry = library.podcasts.mostRecentBulkAction(for: library.podcast) else {
                    return XCTFail("no undo entry for the bulk Mark as Unplayed")
                }
                library.podcasts.undoBulkAction(entry)
            }),
        ]
        for path in paths {
            try await withLibrary(holding: ["e2"]) { library in
                audio.replaceQueue([])
                path.prepare(library)
                XCTAssertEqual(library.episodes["e2"]?.isPlayed, false, "[\(path.name)] precondition: unplayed when its add is queued")
                let spy = ScriptedQueueAddClient()
                await spy.holdEveryAdd()
                await wire(spy)

                laneAdds(["e1", "e2"])
                await waitUntil("[\(path.name)] e1 in flight") { await spy.parkedCount == 1 }
                path.mark(library)   // the listener marks it played while its add waits
                await spy.releaseAll()
                await waitUntilSettled(["e1", "e2"])

                let sent = await spy.addedUrls
                XCTAssertEqual(sent, [url("e1")],
                               "[\(path.name)] an add would un-complete what the listener just finished: dropped, never sent")
                XCTAssertTrue(audio.queue.contains { $0.id == "e2" }, "[\(path.name)] precondition: the row itself stayed")
                XCTAssertFalse(player.hasPendingRelistenWrite(episodeUrl: url("e2")), "[\(path.name)] its fence is released")
            }
        }
    }

    /// The mark is an event, so it also reaches the add of an episode the store does not hold (a playlist row from a show
    /// this device does not follow, marked played from its Up Next row), which a store read never saw.
    func test_playlistAdd_episodeWithNoStoreRow_markedPlayedWhileItWaits_isDropped() async throws {
        try await withLibrary(holding: []) { library in
            let spy = ScriptedQueueAddClient()
            await spy.holdEveryAdd()
            await wire(spy)

            laneAdds(["e1", "e2"])
            await waitUntil("e1 in flight") { await spy.parkedCount == 1 }
            library.podcasts.markEpisodeAsPlayed(podcastUrl: item("e2").podcastUrl, episodeGuid: "e2", fallbackAudioUrl: url("e2"))
            await spy.releaseAll()
            await waitUntilSettled(["e1", "e2"])

            let sent = await spy.addedUrls
            XCTAssertEqual(sent, [url("e1")], "the listener finished e2 while its add waited: dropped, never sent")
        }
    }

    /// A mark drops only the adds pending at that moment. An episode marked played before its add was enqueued (what Play
    /// Again is for) is sent, and so is a later add of an episode whose earlier add a mark dropped.
    func test_aMark_dropsOnlyTheAddsPendingAtThatMoment() async throws {
        try await withLibrary(holding: ["e1", "e2"]) { library in
            library.podcasts.markEpisodeAsPlayed(podcastUrl: library.podcast.url, episodeGuid: "e1")   // before its add
            let spy = ScriptedQueueAddClient()
            await spy.holdEveryAdd()
            await wire(spy)

            laneAdds(["e1", "e2"])
            await waitUntil("e1 in flight") { await spy.parkedCount == 1 }
            library.podcasts.markEpisodeAsPlayed(podcastUrl: library.podcast.url, episodeGuid: "e2")   // while its add waits
            await spy.releaseAll()
            await waitUntilSettled(["e1", "e2"])
            audio.removeFromQueue(item("e2"))
            laneAdds(["e2"])   // the listener adds it again, afterwards
            await waitUntilSettled(["e2"])

            let sent = await spy.addedUrls
            XCTAssertEqual(sent, [url("e1"), url("e2")],
                           "e1, marked before its add, is sent; e2's first add is dropped by the mark, its later one is sent")
        }
    }

    // MARK: - A library for the mark tests

    /// An in-memory store holding episodes `guids` of the test show, wired both ways: the lane hears of a mark through
    /// `PodcastManager.playerManager`, as in the app (`YourPodsApp`). Its episode-action files are scoped to a test profile and
    /// removed afterwards; the previous active profile and bulk undo log are put back.
    struct MarkLibrary {
        let podcasts: PodcastManager
        let podcast: Podcast
        let episodes: [String: Episode]
    }

    private static let markTestProfile = "playlist-lane-mark-test"

    private func withLibrary(holding guids: [String], _ body: @MainActor (MarkLibrary) async throws -> Void) async throws {
        let previousProfile = UserDefaults.standard.string(forKey: "activeProfileId")
        let previousUndoLog = UserDefaults.standard.data(forKey: "bulkActionUndoLog")   // markEpisodesAsPlayed records an undo
        UserDefaults.standard.set(Self.markTestProfile, forKey: "activeProfileId")
        defer {
            UserDefaults.standard.set(previousUndoLog, forKey: "bulkActionUndoLog")
            if let previousProfile {
                UserDefaults.standard.set(previousProfile, forKey: "activeProfileId")
            } else {
                UserDefaults.standard.removeObject(forKey: "activeProfileId")
            }
            for file in [EpisodeActionSyncService.actionMapFileURL(forProfile: Self.markTestProfile),
                         EpisodeActionSyncService.completionOutboxFileURL(forProfile: Self.markTestProfile)] {
                try? FileManager.default.removeItem(at: file)
            }
            UserDefaults.standard.removeObject(forKey: "pendingUncompletes_\(Self.markTestProfile)")   // the bulk unmark's owed entries
        }
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcast = Podcast(url: item("e1").podcastUrl, title: "Podcast")
        container.mainContext.insert(podcast)
        var episodes: [String: Episode] = [:]
        for guid in guids {
            let episode = Episode(guid: guid, title: guid, audioUrl: url(guid), durationSeconds: 3600, podcast: podcast)
            container.mainContext.insert(episode)
            episodes[guid] = episode
        }
        try container.mainContext.save()
        let podcasts = PodcastManager(modelContext: container.mainContext)
        player.podcastManager = podcasts
        podcasts.playerManager = player
        defer { player.podcastManager = nil }
        try await body(MarkLibrary(podcasts: podcasts, podcast: podcast, episodes: episodes))
        withExtendedLifetime(container) {}
    }
}

/// A Pro client whose `/queue/add` answers follow a script, one entry per call (then success), and which counts how many adds are
/// in flight at once. Every add gives the executor away a few times before it answers, so adds sent concurrently overlap.
actor ScriptedQueueAddClient: SyncClient {
    enum Answer { case ok(Int?), fail(any Error) }

    private var queueSync = true
    var supportsQueueSync: Bool { queueSync }
    func setSupportsQueueSync(_ value: Bool) { queueSync = value }
    var supportsSettingsSync: Bool { false }

    private var script: [Answer] = []
    private(set) var addedUrls: [String] = []
    private(set) var events: [String] = []
    private(set) var maxInFlight = 0
    private var inFlight = 0
    private var holdsEveryAdd = false
    private var parked: [CheckedContinuation<Void, Never>] = []
    var parkedCount: Int { parked.count }

    func setScript(_ answers: [Answer]) { script = answers }
    func holdEveryAdd() { holdsEveryAdd = true }
    /// Holds every add from the `call`th (1-based) on.
    func holdFromCall(_ call: Int) { holdsFromCall = call }
    private var holdsFromCall: Int?
    func forgetEvents() { events = [] }
    /// Lets the earliest held add answer.
    func releaseOne() { if !parked.isEmpty { parked.removeFirst().resume() } }
    /// Stops holding, and lets every held add answer.
    func releaseAll() { holdsEveryAdd = false; parked.forEach { $0.resume() }; parked = [] }

    func addToQueue(item: QueueSyncItem, addToTop: Bool) async throws -> Int? {
        addedUrls.append(item.episodeUrl)
        inFlight += 1
        maxInFlight = max(maxInFlight, inFlight)
        defer { inFlight -= 1 }
        if holdsEveryAdd || holdsFromCall.map({ addedUrls.count >= $0 }) == true {
            await withCheckedContinuation { parked.append($0) }
        }
        for _ in 0..<5 { await Task.yield() }
        events.append("add:\(item.episodeUrl)")
        let answer = script.isEmpty ? .ok(nil) : script.removeFirst()
        switch answer {
        case .ok(let version): return version
        case .fail(let error): throw error
        }
    }

    func getQueue() async throws -> [QueueSyncItem] { [] }
    func getQueueWithVersion() async throws -> QueueSyncPullResult { QueueSyncPullResult(items: [], version: 10) }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        try await syncQueue(items: items, baseVersion: nil)
    }
    func syncQueue(items: [QueueSyncItem], baseVersion: Int64?) async throws -> QueueSyncResult {
        events.append("queue.sync")
        return QueueSyncResult(items: items, droppedItems: [], version: 11)
    }
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
}

/// A Pro server's queue, for the convergence tests: it holds rows, knows which episodes another device finished (a push drops
/// those as `completed`, as the server does), and `/queue/add` un-completes the episode and adds its row (at the end, or the top).
actor CompletingQueueServer: SyncClient {
    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { false }

    private(set) var items: [QueueSyncItem] = []
    private(set) var completed: Set<String> = []
    private(set) var events: [String] = []
    var syncCount: Int { events.filter { $0 == "queue.sync" }.count }
    private(set) var pullCount = 0
    private var version: Int64 = 1
    private var holdsEveryAdd = false
    private var parked: [CheckedContinuation<Void, Never>] = []
    var parkedCount: Int { parked.count }

    func finishElsewhere(_ episodeUrl: String) { completed.insert(episodeUrl) }
    func holdEveryAdd() { holdsEveryAdd = true }
    func releaseAll() { holdsEveryAdd = false; parked.forEach { $0.resume() }; parked = [] }

    func addToQueue(item: QueueSyncItem, addToTop: Bool) async throws -> Int? {
        if holdsEveryAdd { await withCheckedContinuation { parked.append($0) } }
        completed.remove(item.episodeUrl)
        if !items.contains(where: { $0.episodeUrl == item.episodeUrl }) {
            if addToTop { items.insert(item, at: 0) } else { items.append(item) }
        }
        version += 1
        events.append("add:\(item.episodeGuid ?? item.episodeUrl)")
        return Int(exactly: version)
    }

    func getQueue() async throws -> [QueueSyncItem] { numbered(items) }
    func getQueueWithVersion() async throws -> QueueSyncPullResult {
        pullCount += 1
        return QueueSyncPullResult(items: numbered(items), version: version)
    }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        try await syncQueue(items: items, baseVersion: nil)
    }
    func syncQueue(items incoming: [QueueSyncItem], baseVersion: Int64?) async throws -> QueueSyncResult {
        if let baseVersion, baseVersion != version { throw YourPodsProError.conflict }
        let dropped = incoming.filter { completed.contains($0.episodeUrl) }
        items = incoming.filter { !completed.contains($0.episodeUrl) }
        version += 1
        events.append("queue.sync")
        return QueueSyncResult(items: numbered(items),
                               droppedItems: dropped.map { QueueDroppedItem(episodeUrl: $0.episodeUrl, title: $0.title,
                                                                            guid: $0.episodeGuid, reason: "completed") },
                               version: version)
    }
    private func numbered(_ rows: [QueueSyncItem]) -> [QueueSyncItem] {
        rows.enumerated().map { index, row in
            QueueSyncItem(podcastUrl: row.podcastUrl, episodeUrl: row.episodeUrl, episodeGuid: row.episodeGuid,
                          sortOrder: index + 1, positionSec: row.positionSec, title: row.title, podcastTitle: row.podcastTitle,
                          artworkUrl: row.artworkUrl, durationSec: row.durationSec)
        }
    }
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
}

