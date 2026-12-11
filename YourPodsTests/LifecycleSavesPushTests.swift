// YourPodsTests/LifecycleSavesPushTests.swift
import XCTest
import SwiftData
import os
@testable import YourPods

/// `LifecycleSaves.pushPendingState` is the last thing the app does before `.background`
/// ends its background task and before Quit replies, so it may return only once every push
/// has finished. Two of its four calls (`syncNowPlayingToProServer`, `flushStatsIfAuthenticated`)
/// start an unstructured `Task` and return at once; `pushPendingState` returned before either
/// finished. These tests drive the real `PlayerManager` against a mock `SyncClient`.
@MainActor
final class LifecycleSavesPushTests: XCTestCase {

    @MainActor private final class Flag { var value = false }

    private var container: ModelContainer!
    private var context: ModelContext!
    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!
    private var podcastManager: PodcastManager!
    private var settingsManager: SettingsManager!
    private var tempDir: URL!

    private let epUrl = "https://cdn.example.com/ep-lifecycle.mp3"

    override func setUp() async throws {
        try await super.setUp()
        // The player restores the persisted current item and this class sets `currentItem`
        // directly, so it is both a reader and a potential writer of the audio defaults.
        clearAudioPersistenceDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext

        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        playerManager = PlayerManager(audioManager: audioManager)
        podcastManager = PodcastManager(modelContext: context)
        settingsManager = SettingsManager()
        playerManager.podcastManager = podcastManager
        playerManager.settingsManager = settingsManager

        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lifecycle-saves-push-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: tempDir.appendingPathComponent("baselines.json"))
    }

    override func tearDown() async throws {
        clearAudioPersistenceDefaults()
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        settingsManager = nil
        podcastManager = nil
        playerManager = nil
        audioManager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func makeItem(id: String = "guid-lifecycle") -> QueueItem {
        QueueItem(
            id: id,
            title: "Episode",
            podcastTitle: "Test Pod",
            audioUrl: epUrl,
            artworkUrl: nil,
            durationSeconds: 3600,
            positionSeconds: 828,
            podcastUrl: "https://example.com/feed.xml",
            pubDate: nil
        )
    }

    private func waitUntil(_ what: String, _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while await !condition() {
            if Date() > deadline { XCTFail("timed out waiting for: \(what)"); return }
            await Task.yield()
        }
    }

    // Queue persistence is part of the same owned lifecycle operation as the pushes.
    func test_lifecycleRunWaitsForQueueReceipt_beforeNetworkAndCompletion() async throws {
        let gate = SnapshotTestGate()
        let armed = OSAllocatedUnfairLock(initialState: false)
        let suite = "LifecycleQueueReceipt-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = tempDir.appendingPathComponent("queue-v1.json")
        let store = QueueSnapshotStore(fileURL: file, beforeCommit: { _ in
            if armed.withLock({ $0 }) { await gate.park() }
        })
        let audio = AudioManager(queueDefaults: defaults, queueSnapshotStore: store)
        let player = PlayerManager(audioManager: audio)
        let client = CASMockSyncClient()
        try await audio.awaitQueueRestoration()
        player.setSyncClient(client, deviceId: "device")
        await player.playbackSyncTask?.value
        let pushesBeforeFlush = await client.pushes.count
        audio.currentItem = makeItem()
        audio.testableSetPlaybackState(position: 828, duration: 3600)
        _ = try await audio.flushQueuePersistence()
        armed.withLock { $0 = true }
        audio.appendToQueue([makeItem(id: "next-lifecycle")])
        let finished = Flag()
        let releases = OSAllocatedUnfairLock(initialState: 0)
        let podcast = podcastManager!
        let run = LifecycleBackgroundRun.start(name: "queue-receipt", acquire: { _, _ in
            { releases.withLock { $0 += 1 } }
        }, operation: {
            await LifecycleSaves.pushPendingState(player: player, podcast: podcast)
            finished.value = true
        })
        for _ in 0..<10000 {
            if await gate.entered || finished.value { break }
            await Task.yield()
        }
        let entered = await gate.entered
        XCTAssertTrue(entered, "the real lifecycle path must reach the disk commit boundary")
        XCTAssertFalse(finished.value, "ending the assertion requires a durable queue receipt")
        XCTAssertEqual(releases.withLock { $0 }, 0)
        let prematurePushes = await client.pushes
        XCTAssertEqual(prematurePushes.count, pushesBeforeFlush, "network pushes must follow the local receipt")
        await gate.release()
        await run.wait()
        XCTAssertTrue(finished.value)
        XCTAssertEqual(releases.withLock { $0 }, 1)
        let restored = try await QueueSnapshotStore(fileURL: file).load()
        XCTAssertEqual(restored?.currentItem?.id, makeItem().id)
    }

    func test_expirationDuringQueueFlushCancelsCommit_andSkipsNetwork() async throws {
        let gate = SnapshotTestGate()
        let armed = OSAllocatedUnfairLock(initialState: false)
        let suite = "ExpiredQueueReceipt-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = tempDir.appendingPathComponent("queue-v1.json")
        let store = QueueSnapshotStore(fileURL: file, beforeCommit: { _ in
            if armed.withLock({ $0 }) { await gate.park() }
        })
        let audio = AudioManager(queueDefaults: defaults, queueSnapshotStore: store)
        let player = PlayerManager(audioManager: audio)
        let client = CASMockSyncClient()
        try await audio.awaitQueueRestoration()
        player.setSyncClient(client, deviceId: "device")
        await player.playbackSyncTask?.value
        let pushesBeforeFlush = await client.pushes.count
        audio.appendToQueue([makeItem()])
        _ = try await audio.flushQueuePersistence()
        let original = try XCTUnwrap(try? Data(contentsOf: file))
        armed.withLock { $0 = true }
        audio.clearQueue()
        let expiration = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let releases = OSAllocatedUnfairLock(initialState: 0)
        let finished = Flag()
        let podcast = podcastManager!
        let run = LifecycleBackgroundRun.start(name: "expired-queue-receipt", acquire: { _, expire in
            expiration.withLock { $0 = expire }
            return { releases.withLock { $0 += 1 } }
        }, operation: {
            await LifecycleSaves.pushPendingState(player: player, podcast: podcast)
            finished.value = true
        })
        for _ in 0..<10000 {
            if await gate.entered || finished.value { break }
            await Task.yield()
        }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        expiration.withLock { $0 }?()
        await gate.release()
        await run.wait()
        XCTAssertEqual(releases.withLock { $0 }, 1)
        XCTAssertEqual(try Data(contentsOf: file), original, "expired write cannot advance the durable queue")
        XCTAssertTrue(audio.testIsQueueDirty(), "uncommitted local removal remains retryable")
        let pushes = await client.pushes
        XCTAssertEqual(pushes.count, pushesBeforeFlush, "expired local flush must not start network pushes")
    }

    // MARK: - syncNowPlayingToProServer hands back the push

    func test_syncNowPlaying_returnsNil_whenThereIsNothingToPush() async {
        // A current item, without a client.
        audioManager.currentItem = makeItem()
        XCTAssertNil(playerManager.syncNowPlayingToProServer(), "no sync client, so nothing is in flight")

        // A client, without a current item.
        audioManager.currentItem = nil
        playerManager.setSyncClient(CASMockSyncClient(), deviceId: "device")
        await playerManager.playbackSyncTask?.value
        XCTAssertNil(playerManager.syncNowPlayingToProServer(), "nothing is loaded, so nothing is in flight")
    }

    func test_syncNowPlaying_returnsTheInFlightPush_andItLandsOnceAwaited() async {
        let client = CASMockSyncClient()
        playerManager.setSyncClient(client, deviceId: "device")
        await playerManager.playbackSyncTask?.value
        audioManager.currentItem = makeItem()

        let handle = playerManager.syncNowPlayingToProServer()

        XCTAssertNotNil(handle, "a loaded episode and a client start a push, and the caller can wait for it")
        await handle?.value
        let sent = await client.pushes
        XCTAssertTrue(sent.contains { $0.episodeUrl == epUrl && $0.nowPlaying == true },
                      "once the handle completes, the CAS now-playing push has reached the client: \(sent)")
    }

    // MARK: - flushStatsIfAuthenticated hands back the upload

    func test_flushStats_returnsNil_unlessTheClientIsAProClient() async {
        XCTAssertNil(playerManager.flushStatsIfAuthenticated(), "signed out")
        playerManager.setSyncClient(CASMockSyncClient(), deviceId: "device")
        await playerManager.playbackSyncTask?.value
        XCTAssertNil(playerManager.flushStatsIfAuthenticated(), "a client that isn't YourPods Pro uploads no stats")
    }

    // MARK: - pushPendingState waits for them

    func test_cancelledLifecycleFlush_discardsLatePlaybackAcknowledgement() async {
        let client = GatedPlaybackClient()
        await client.setResponse(ProPlaybackSyncResponse(count: 1,
            accepted: [.init(episodeUrl: epUrl, version: 43)], conflicts: []))
        playerManager.setSyncClient(client, deviceId: "device")
        await playerManager.playbackSyncTask?.value
        audioManager.currentItem = makeItem()
        audioManager.seek(to: 828)   // touched this launch, where it was: an untouched item is not pushed
        let player = playerManager!
        let podcast = podcastManager!
        let expiration = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let run = LifecycleBackgroundRun.start(name: "flush", acquire: { _, expire in
            expiration.withLock { $0 = expire }
            return {}
        }) {
            await LifecycleSaves.pushPendingState(player: player, podcast: podcast)
        }
        await waitUntil("held playback response") { await client.pushCount == 1 }
        expiration.withLock { $0 }?()
        await client.release()
        await run.wait()
        XCTAssertNil(player.playbackBaselines.baseline(for: epUrl),
                     "cancelled lifecycle must not apply or persist a late playback acknowledgement")
    }

    func test_expiringDuringStopDrain_preventsTheRealQueueStage() async throws {
        for expire in [false, true] {
            let client = GatedPlaybackClient()
            playerManager.setSyncClient(client, deviceId: "device")
            playerManager.cancelInFlightPlaybackSync()
            await playerManager.playbackSyncTask?.value
            let owner = try XCTUnwrap(playerManager.stopOutboxOwner)
            playerManager.playbackBaselines.recordStop(.fixture(owner: owner, url: epUrl, at: Date()))
            await client.resetQueueCapabilityReads()
            let expiration = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
            let player = playerManager!
            let podcast = podcastManager!
            let run = LifecycleBackgroundRun.start(name: "flush", acquire: { _, callback in
                expiration.withLock { $0 = callback }
                return {}
            }) {
                await LifecycleSaves.pushPendingState(player: player, podcast: podcast)
            }
            await waitUntil("held stop response") { await client.pushCount == 1 }
            if expire { expiration.withLock { $0 }?() }
            await client.release()
            await run.wait()
            let reads = await client.queueCapabilityReads
            if expire {
                XCTAssertEqual(reads, 0, "expired flush must not enter the queue stage")
            } else {
                XCTAssertEqual(reads, 1, "the same flush reaches the queue stage without expiration")
            }
        }
    }

    func test_pushPendingState_returnsOnlyAfterTheNowPlayingPushFinishes() async {
        let client = GatedPlaybackClient()
        playerManager.setSyncClient(client, deviceId: "device")
        await playerManager.playbackSyncTask?.value
        audioManager.currentItem = makeItem()
        audioManager.seek(to: 828)   // touched this launch, where it was: an untouched item is not pushed
        let returned = Flag()
        let player = playerManager!
        let podcast = podcastManager!

        let call = Task { @MainActor in
            await LifecycleSaves.pushPendingState(player: player, podcast: podcast)
            returned.value = true
        }
        await waitUntil("the now-playing push to reach the client") { await client.pushCount >= 1 }
        // Everything else pushPendingState does is local or answers at once, so an
        // implementation that doesn't wait for the push has returned within these yields.
        for _ in 0..<5_000 where !returned.value { await Task.yield() }
        XCTAssertFalse(returned.value, "pushPendingState returned while the now-playing push was still in flight")

        await client.release()
        await call.value
        XCTAssertTrue(returned.value)
    }

    // MARK: - pushPendingState replays the stops owed to the server

    /// `.background` and the Mac's Quit are the last chance before suspension or exit, so a stop still owed goes out with them,
    /// carrying the stamp it was made with.
    func test_pushPendingState_replaysAPendingStop() async throws {
        let client = CASMockSyncClient()
        playerManager.setSyncClient(client, deviceId: "device")
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value
        let owner = try XCTUnwrap(playerManager.stopOutboxOwner, "precondition: a client that is not gPodder keeps stops")
        let stamp = Date(timeIntervalSince1970: 1_700_000_000.123456789)
        playerManager.playbackBaselines.recordStop(.fixture(owner: owner, url: epUrl, at: stamp))
        await client.setResponse(ProPlaybackSyncResponse(count: 1, accepted: [.init(episodeUrl: epUrl, version: 5)], conflicts: []))

        await LifecycleSaves.pushPendingState(player: playerManager, podcast: podcastManager)

        let stops = await client.pushes.filter { $0.episodeUrl == epUrl && $0.nowPlaying == false }
        XCTAssertEqual(stops.count, 1, "the stop goes out with the flush: \(stops)")
        XCTAssertEqual(stops.first?.clientUpdatedAt?.timeIntervalSinceReferenceDate.bitPattern,
                       stamp.timeIntervalSinceReferenceDate.bitPattern, "with the stamp it was made with")
        XCTAssertEqual(playerManager.playbackBaselines.pendingStops(owner: owner), [], "and the ack retires it")
    }

    /// With a playlist add still pending for the loaded episode and for an owed stop's episode, the flush
    /// gives each push `playlistLaneFenceDeadline` and then skips it for this flush: the stop stays owed, and the claim goes out
    /// with the next push. The flush still runs its queue push, then the action flush and the stats, and returns.
    func test_pushPendingState_withPlaylistAddsPending_skipsThosePushes_andStillPushesTheQueue() async throws {
        let client = LaneHoldingFlushClient()
        playerManager.setSyncClient(client, deviceId: "device")
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value
        _ = await playerManager.syncQueueWithServer()   // a first pull, so the queue push is not refused as versionless
        playerManager.playlistLaneFenceDeadline = .zero
        let current = makeItem()
        audioManager.currentItem = current
        audioManager.seek(to: 828)   // touched this launch, so the flush claims it
        audioManager.replaceQueue([makeItem(id: "queued-row")])
        let owner = try XCTUnwrap(playerManager.stopOutboxOwner)
        let stopped = "https://cdn.example.com/stopped-lane.mp3"
        let stop = PlaybackStopEntry.fixture(owner: owner, url: stopped, at: Date(timeIntervalSince1970: 1_700_000_000))
        playerManager.playbackBaselines.recordStop(stop)
        await client.holdQueueAdds()
        await playerManager.sendPlaylistQueueAdd(current, playNext: false)
        await playerManager.sendPlaylistQueueAdd(stop.queueItem, playNext: false)
        XCTAssertTrue(playerManager.hasPendingRelistenWrite(episodeUrl: epUrl), "precondition: the loaded episode's add is pending")
        let syncsBefore = await client.queueSyncs

        let returned = Flag()
        let player = playerManager!, podcast = podcastManager!
        let flush = Task { @MainActor in
            await LifecycleSaves.pushPendingState(player: player, podcast: podcast)
            returned.value = true
        }
        let limit = Date().addingTimeInterval(10)
        while !returned.value && Date() < limit { await Task.yield() }
        let returnedWhileHeld = returned.value
        if !returnedWhileHeld { await client.releaseQueueAdds() }   // unblock a flush that waits for the adds
        await flush.value
        XCTAssertTrue(returnedWhileHeld, "the flush returned while the playlist adds were still pending")

        let syncs = await client.queueSyncs
        XCTAssertGreaterThan(syncs, syncsBefore, "the queue push still ran")
        let pushes = await client.playbackPushes
        XCTAssertFalse(pushes.contains(stopped), "the stop was skipped for this flush: \(pushes)")
        XCTAssertFalse(pushes.contains(epUrl), "and so was the claim: \(pushes)")
        XCTAssertEqual(playerManager.playbackBaselines.pendingStops(owner: owner).map(\.episodeUrl), [stopped], "the stop stays owed")
        await client.releaseQueueAdds()
        await waitUntil("the adds settle") {
            await MainActor.run {
                !self.playerManager.hasPendingRelistenWrite(episodeUrl: self.epUrl)
                    && !self.playerManager.hasPendingRelistenWrite(episodeUrl: stopped)
            }
        }
    }

    /// The Quit thread: `pushPendingState(quitting: true)` → `syncNowPlayingForQuit(laneWait:)` →
    /// `recordStop(…, laneWait:)` → `sendStop`. A Quit while playing records its stop in the outbox and sends it with
    /// `.deadlineThenSkip`: with the loaded episode's playlist add still pending past the deadline, the stop is skipped for this
    /// flush and stays owed, and the flush returns.
    func test_aQuitWhilePlaying_withItsPlaylistAddPending_skipsTheStop_andKeepsItOwed() async throws {
        let client = LaneHoldingFlushClient()
        playerManager.setSyncClient(client, deviceId: "device")
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value
        _ = await playerManager.syncQueueWithServer()
        playerManager.playlistLaneFenceDeadline = .zero
        let current = makeItem()
        audioManager.currentItem = current
        audioManager.seek(to: 828)
        audioManager.testableSetPlaybackState(position: 828, duration: 3600)
        audioManager.isPlaying = true
        let owner = try XCTUnwrap(playerManager.stopOutboxOwner)
        await client.holdQueueAdds()
        await playerManager.sendPlaylistQueueAdd(current, playNext: false)
        XCTAssertTrue(playerManager.hasPendingRelistenWrite(episodeUrl: epUrl), "precondition: the loaded episode's add is pending")

        let returned = Flag()
        let player = playerManager!, podcast = podcastManager!
        let flush = Task { @MainActor in
            await LifecycleSaves.pushPendingState(player: player, podcast: podcast, quitting: true)
            returned.value = true
        }
        let limit = Date().addingTimeInterval(10)
        while !returned.value && Date() < limit { await Task.yield() }
        let returnedWhileHeld = returned.value
        if !returnedWhileHeld { await client.releaseQueueAdds() }   // unblock a flush that waits for the add
        await flush.value

        XCTAssertTrue(returnedWhileHeld, "the Quit's flush returned while the playlist add was still pending")
        let pushes = await client.playbackPushes
        XCTAssertFalse(pushes.contains(epUrl), "the Quit's stop was skipped for this flush: \(pushes)")
        XCTAssertEqual(playerManager.playbackBaselines.pendingStops(owner: owner).map(\.episodeUrl), [epUrl],
                       "and stays owed in the stop outbox")
        await client.releaseQueueAdds()
        await waitUntil("the add settles") {
            await MainActor.run { !self.playerManager.hasPendingRelistenWrite(episodeUrl: self.epUrl) }
        }
    }

    /// A gPodder server has no now-playing channel, so a gPodder client never takes a stop: the flush leaves it pending for the
    /// YourPods profile it belongs to. The client is a real `GPodderClient`, because its type is what decides. Its `syncPlayback`
    /// is the protocol's no-op, which answers `nil`, and a replay through it would retire the stop, so "still pending" is the
    /// evidence that none was sent.
    func test_pushPendingState_neverReplaysAStop_underAGPodderClient() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LifecycleOfflineURLProtocol.self]
        let gpodder = GPodderClient(baseUrl: "https://cloud.example.com", username: "user", password: "pass",
                                    deviceId: "device", flavor: .nextcloud, session: URLSession(configuration: config))
        playerManager.setSyncClient(gpodder, deviceId: "device")
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value
        XCTAssertNil(playerManager.stopOutboxOwner, "precondition: a gPodder client keeps no stops")
        let owner = settingsManager.activeProfileId ?? ""
        playerManager.playbackBaselines.recordStop(.fixture(owner: owner, url: epUrl, at: Date(timeIntervalSince1970: 1_700_000_000)))

        await LifecycleSaves.pushPendingState(player: playerManager, podcast: podcastManager)

        XCTAssertEqual(playerManager.playbackBaselines.pendingStops(owner: owner).count, 1,
                       "the stop waits for its YourPods profile: a gPodder client never takes it")
    }

    /// An import holds its sweeps' hides in memory for up to 25 shows. A kill after backgrounding would lose those
    /// pushes while the episodes stay hidden here, so the saves before suspension write them.
    func test_saveLocalState_writesAnImportsHeldHides() {
        let sync: EpisodeActionSyncService = podcastManager.episodeActionSync
        defer { sync.removePendingPushes(forProfileId: sync.effectiveProfileId) }
        sync.holdPendingHiddenPushes([(guid: "held", episodeUrl: epUrl, podcastUrl: "https://feeds.example.com/show.xml",
                                       hidden: true)])
        XCTAssertNil(sync.pendingHiddenPushes()["held"], "precondition: held, not yet written")

        LifecycleSaves.saveLocalState(player: playerManager, audio: audioManager, podcast: podcastManager)

        XCTAssertEqual(sync.pendingHiddenPushes()["held"]?.hidden, true)
    }

    // MARK: - Quit while playing ends the claim

    /// A player whose playhead this launch observed, on its own, because the Quit marker is never cleared. The previous
    /// row's `seek` persisted its item and event time into `UserDefaults.standard` (`persistCurrentItem()`), and a fresh
    /// `AudioManager()` would restore them, so each row clears them first.
    private func makeObservedPlayer(_ client: CASMockSyncClient) async -> (audio: AudioManager, player: PlayerManager) {
        clearAudioPersistenceDefaults()
        let audio = AudioManager()
        let player = PlayerManager(audioManager: audio)
        player.podcastManager = podcastManager
        player.settingsManager = settingsManager
        player.playbackBaselines = PlaybackBaselineStore(
            fileURL: tempDir.appendingPathComponent("baselines-\(UUID().uuidString).json"))
        player.setSyncClient(client, deviceId: "device")
        player.cancelInFlightPlaybackSync()
        await player.playbackSyncTask?.value
        audio.currentItem = makeItem()
        audio.seek(to: 828)   // touched this launch, where it was: an untouched item is not pushed
        audio.testableSetPlaybackState(position: 828, duration: 3600)
        XCTAssertEqual(player.currentPosition, 828, "precondition: the observed playhead")
        return (audio, player)
    }

    func test_aLifecycleFlush_stopsOnlyOnAQuitWhilePlaying_table() async {
        enum State { case playing, meantToPlay, paused }
        let rows: [(name: String, quitting: Bool, state: State, sendsStop: Bool)] = [
            ("Quit while playing", true, .playing, true),
            ("Quit during a stall or stream recovery (meant to play)", true, .meantToPlay, true),
            ("Quit while paused keeps the claim, as the web's paused close does", true, .paused, false),
            ("a window close or .background while playing is not a Quit", false, .playing, false),
        ]
        for row in rows {
            let client = CASMockSyncClient()
            let (audio, player) = await makeObservedPlayer(client)
            switch row.state {
            case .playing: audio.isPlaying = true
            case .meantToPlay: audio.setWantsPlaybackForTest(true)
            case .paused: break
            }

            await LifecycleSaves.pushPendingState(player: player, podcast: podcastManager, quitting: row.quitting)

            let pushes = await client.pushes.filter { $0.episodeUrl == epUrl }
            let stops = pushes.filter { $0.nowPlaying == false }
            let claims = pushes.filter { $0.nowPlaying == true }
            if row.sendsStop {
                XCTAssertEqual(stops.count, 1, "[\(row.name)] one stop: \(pushes)")
                XCTAssertEqual(stops.first?.positionSec, 828, "[\(row.name)] at the last observation")
                XCTAssertNil(stops.first?.completed, "[\(row.name)] a stop, not a completion")
                XCTAssertNotNil(stops.first?.clientUpdatedAt, "[\(row.name)] stamped")
                XCTAssertTrue(claims.isEmpty, "[\(row.name)] and no claim: \(claims)")
            } else {
                XCTAssertEqual(claims.count, 1, "[\(row.name)] today's claim: \(pushes)")
                XCTAssertTrue(stops.isEmpty, "[\(row.name)] no stop: \(stops)")
            }
        }
    }

    func test_aQuitStopTheServerDidNotAnswer_staysOwed_andReplaysAtItsStamp() async throws {
        let client = CASMockSyncClient()
        let (audio, player) = await makeObservedPlayer(client)
        let owner = try XCTUnwrap(player.stopOutboxOwner)
        audio.isPlaying = true
        await client.setFailure(URLError(.notConnectedToInternet))

        await LifecycleSaves.pushPendingState(player: player, podcast: podcastManager, quitting: true)

        let owed = player.playbackBaselines.pendingStops(owner: owner)
        XCTAssertEqual(owed.map(\.episodeUrl), [epUrl], "the stop is kept until the server answers")
        XCTAssertEqual(owed.first?.positionSec, 828)
        let stamp = try XCTUnwrap(owed.first?.eventTime)

        await client.setFailure(nil)
        await client.setResponse(ProPlaybackSyncResponse(count: 1, accepted: [.init(episodeUrl: epUrl, version: 5)], conflicts: []))
        await player.drainStopOutbox()   // what the next launch's playback chain runs first

        let replay = await client.pushes.last { $0.episodeUrl == epUrl && $0.nowPlaying == false }
        XCTAssertEqual(replay?.clientUpdatedAt?.timeIntervalSinceReferenceDate.bitPattern,
                       stamp.timeIntervalSinceReferenceDate.bitPattern, "replayed at its original stamp")
        XCTAssertEqual(player.playbackBaselines.pendingStops(owner: owner), [], "and the ack retires it")
    }

    /// ⌘Q's own window teardown fires `scenePhase .background` after the Quit push, and a sync still running reaches
    /// step 5d. Audio plays until exit, so either claim would be stamped after the stop and re-flag the row.
    func test_afterAQuitEndsTheClaim_noLaterPushReclaimsIt() async throws {
        let client = CASMockSyncClient()
        let (audio, player) = await makeObservedPlayer(client)
        audio.isPlaying = true
        await LifecycleSaves.pushPendingState(player: player, podcast: podcastManager, quitting: true)

        await LifecycleSaves.pushPendingState(player: player, podcast: podcastManager)   // the .background ⌘Q fires
        let item = try XCTUnwrap(audio.currentItem)
        let stepFiveD = await player.pushPlaybackWithCAS(item: item, positionSec: 828, nowPlaying: true, completed: nil,
                                                         client: client, eventTime: audio.playbackEventTimeForSync, attempt: 1)

        let claims = await client.pushes.filter { $0.episodeUrl == epUrl && $0.nowPlaying == true }
        XCTAssertTrue(claims.isEmpty, "nothing re-claims what the Quit stopped: \(claims)")
        XCTAssertEqual(stepFiveD, .notSent, "step 5d's claim is withheld")
    }
}

/// Fails every request as if offline, so a real `GPodderClient` never reaches the network.
private final class LifecycleOfflineURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}

/// Accepts a now-playing push and holds its answer until the test releases it.
actor GatedPlaybackClient: SyncClient {
    private(set) var pushCount = 0
    private(set) var queueCapabilityReads = 0
    func resetQueueCapabilityReads() { queueCapabilityReads = 0 }
    private var released = false
    private var gate: CheckedContinuation<Void, Never>?
    private var response: ProPlaybackSyncResponse?
    func setResponse(_ value: ProPlaybackSyncResponse?) { response = value }

    func release() {
        released = true
        gate?.resume()
        gate = nil
    }

    @discardableResult
    func syncPlayback(
        podcastUrl: String,
        episodeUrl: String,
        episodeGuid: String?,
        positionSec: Double?,
        durationSec: Double?,
        nowPlaying: Bool?,
        completed: Bool?,
        deviceId: String?,
        clientUpdatedAt: Date?,
        baseVersion: Int64?,
        metadata: PlaybackRowMetadata?
    ) async throws -> ProPlaybackSyncResponse? {
        pushCount += 1
        if !released {
            await withCheckedContinuation { gate = $0 }
        }
        return response
    }

    // MARK: - Stubs

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    var supportsQueueSync: Bool {
        queueCapabilityReads += 1
        return false
    }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        QueueSyncResult(items: items, droppedItems: [])
    }
    var supportsSettingsSync: Bool { false }
}

/// A Pro-shaped client for the playlist-lane flush test: `/queue/add` can be held in flight; playback pushes and queue pushes are counted.
actor LaneHoldingFlushClient: SyncClient {
    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { false }
    private(set) var playbackPushes: [String] = []
    private(set) var queueSyncs = 0
    private var holdsQueueAdds = false
    private var parked: [CheckedContinuation<Void, Never>] = []
    func holdQueueAdds() { holdsQueueAdds = true }
    func releaseQueueAdds() { holdsQueueAdds = false; parked.forEach { $0.resume() }; parked = [] }
    func addToQueue(item: QueueSyncItem, addToTop: Bool) async throws -> Int? {
        if holdsQueueAdds { await withCheckedContinuation { parked.append($0) } }
        return nil
    }
    func syncPlayback(podcastUrl: String, episodeUrl: String, episodeGuid: String?, positionSec: Double?, durationSec: Double?,
                      nowPlaying: Bool?, completed: Bool?, deviceId: String?, clientUpdatedAt: Date?, baseVersion: Int64?,
                      metadata: PlaybackRowMetadata?) async throws -> ProPlaybackSyncResponse? {
        playbackPushes.append(episodeUrl)
        return nil
    }
    func getQueueWithVersion() async throws -> QueueSyncPullResult { QueueSyncPullResult(items: [], version: 1) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { try await syncQueue(items: items, baseVersion: nil) }
    func syncQueue(items: [QueueSyncItem], baseVersion: Int64?) async throws -> QueueSyncResult {
        queueSyncs += 1
        return QueueSyncResult(items: items, droppedItems: [], version: Int64(queueSyncs + 1))
    }
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
}
