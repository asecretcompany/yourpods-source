import XCTest
@testable import YourPods

/// A full Pro queue sync must keep every episode where the user put it.
///
/// Reported 2026-09-30: two episodes added with Play Next on the Mac sat at the top of Up
/// Next there. The iPhone's next sync showed them at the bottom, and pushed that order back,
/// so the Mac's next sync moved them to the bottom as well.
///
/// The merge keeps the server's order for episodes both sides hold. An episode only one side
/// holds used to lose its place: a server-new episode was appended to the bottom, and a
/// local-only episode (a Play Next here that had not been pushed yet) was sorted below every
/// episode the server knew.
@MainActor
final class QueueSyncMergeOrderTests: XCTestCase {

    private let savedKeys = ["savedQueue", "savedCurrentItem", "savedCurrentPosition",
                             "proQueueSyncCompleted", PlayerManager.proQueueSyncServerGuidsKey]

    override func setUp() async throws {
        try await super.setUp()
        savedKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }

    override func tearDown() async throws {
        savedKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func item(_ id: String) -> QueueItem {
        QueueItem(id: id, title: "Episode \(id)", podcastTitle: "Podcast",
                  audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil,
                  durationSeconds: 3600, positionSeconds: 0,
                  podcastUrl: "https://example.com/feed.xml", pubDate: nil)
    }

    private func syncItem(_ id: String, sortOrder: Int) -> QueueSyncItem {
        QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                      episodeUrl: "https://example.com/\(id).mp3",
                      episodeGuid: id, sortOrder: sortOrder, positionSec: 0,
                      title: "Episode \(id)", podcastTitle: "Podcast")
    }

    private func serverQueue(_ ids: [String]) -> [QueueSyncItem] {
        ids.enumerated().map { syncItem($1, sortOrder: $0 + 1) }
    }

    /// The state after an earlier sync: the server held the episodes both sides hold now.
    private func seedPreviousSync(_ ids: [String]) {
        UserDefaults.standard.set(true, forKey: "proQueueSyncCompleted")
        UserDefaults.standard.set(ids, forKey: PlayerManager.proQueueSyncServerGuidsKey)
    }

    // MARK: - One-sided episodes keep their place

    func test_fullSync_keepsEachOneSidedEpisodeWhereItWasPut() async throws {
        let rows: [(name: String, local: [String], server: [String], expected: [String])] = [
            ("another device's Play Next arrives at the top",
             ["A", "B", "C"], ["X", "Y", "A", "B", "C"], ["X", "Y", "A", "B", "C"]),
            ("this device's Play Next, not pushed yet, stays at the top",
             ["X", "A", "B", "C"], ["A", "B", "C"], ["X", "A", "B", "C"]),
            ("an episode another device put mid-queue keeps its place",
             ["A", "B", "C"], ["A", "X", "B", "C"], ["A", "X", "B", "C"]),
            ("an episode put mid-queue here keeps its place",
             ["A", "X", "B", "C"], ["A", "B", "C"], ["A", "X", "B", "C"]),
            ("control: an episode another device added at the bottom stays at the bottom",
             ["A", "B"], ["A", "B", "X"], ["A", "B", "X"]),
            ("control: a reorder on another device still wins for shared episodes",
             ["A", "B", "C"], ["C", "A", "B"], ["C", "A", "B"]),
            ("EDGE: another device's Play Next on top of its own reorder",
             ["A", "B", "C"], ["X", "C", "A", "B"], ["X", "C", "A", "B"]),
            ("EDGE: both devices used Play Next while apart — this device's goes first",
             ["Z", "A", "B"], ["X", "A", "B"], ["Z", "X", "A", "B"]),
        ]

        for row in rows {
            savedKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
            seedPreviousSync(row.local.filter(row.server.contains))
            let spy = QueueFlowSpy()
            await spy.setServerQueue(serverQueue(row.server))
            let audioManager = AudioManager()
            try await audioManager.awaitQueueRestoration()
            let playerManager = PlayerManager(audioManager: audioManager)
            playerManager.setSyncClient(spy, deviceId: "test-device")
            audioManager.replaceQueue(row.local.map(item))

            await playerManager.syncQueueWithServer()

            XCTAssertEqual(audioManager.queue.map(\.id), row.expected, "[\(row.name)] Up Next after the sync")
            let pushed = await spy.syncedQueueItems.compactMap(\.episodeGuid)
            XCTAssertEqual(pushed, row.expected, "[\(row.name)] the order pushed back to the server")
            playerManager.cancelInFlightPlaybackSync()
        }
    }

    // MARK: - A reorder no push has carried (audit 03.5)

    func test_aReorderNoPushHasCarried_survivesTheNextFullSync() async throws {
        let rows: [(name: String, reorderHere: Bool, otherDevice: [String]?, expected: [String])] = [
            ("a reorder here inside the push debounce is kept and pushed", true, nil, ["C", "A", "B"]),
            ("control: another device's reorder wins when this device has not reordered", false, ["B", "C", "A"], ["B", "C", "A"]),
        ]
        for row in rows {
            savedKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
            let server = SharedQueueServer(serverQueue(["A", "B", "C"]))
            let audioManager = AudioManager()
            try await audioManager.awaitQueueRestoration()
            let playerManager = PlayerManager(audioManager: audioManager)
            playerManager.setSyncClient(server, deviceId: "test-device")
            audioManager.replaceQueue(["A", "B", "C"].map(item))
            await playerManager.syncQueueWithServer()                                   // confirms [A, B, C]
            if row.reorderHere { audioManager.moveQueueItems(from: IndexSet(integer: 2), to: 0) }   // [C, A, B]
            if let other = row.otherDevice { await server.setItems(serverQueue(other)) }

            await playerManager.syncQueueWithServer()

            XCTAssertEqual(audioManager.queue.map(\.id), row.expected, "[\(row.name)] Up Next")
            let held = await server.ids
            XCTAssertEqual(held, row.expected, "[\(row.name)] the server's queue")
            playerManager.cancelInFlightPlaybackSync()
        }
    }

    /// EDGE: an order this device ADOPTED from the server (the empty-Up-Next adopt) is not a reorder it made, so a later
    /// reorder on another device still wins.
    func test_anAdoptedOrder_isNotTakenForALocalReorder() async throws {
        let server = SharedQueueServer(serverQueue(["A", "B", "C"]))
        let audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        let playerManager = PlayerManager(audioManager: audioManager)
        playerManager.setSyncClient(server, deviceId: "test-device")
        audioManager.replaceQueue(["A", "B", "C"].map(item))
        await playerManager.syncQueueWithServer()                                   // confirms [A, B, C]
        audioManager.replaceQueue([])                                              // Up Next finished, nothing loaded
        await server.setItems(serverQueue(["C", "A", "B"]))
        await playerManager.syncQueueWithServer()
        XCTAssertEqual(audioManager.queue.map(\.id), ["C", "A", "B"], "precondition: the empty-Up-Next adopt ran")
        await server.setItems(serverQueue(["B", "C", "A"]))                      // another device reorders

        await playerManager.syncQueueWithServer()

        XCTAssertEqual(audioManager.queue.map(\.id), ["B", "C", "A"], "an adopted order was taken for a reorder made here")
        let held = await server.ids
        XCTAssertEqual(held, ["B", "C", "A"])
        playerManager.cancelInFlightPlaybackSync()
    }

    func test_aReorderDuringThePush_isKeptAndPushedAfterTheSync() async throws {
        seedPreviousSync(["A", "B", "C"])
        let server = SharedQueueServer(serverQueue(["A", "B", "C"]), holdFirstPush: true)
        let audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        let playerManager = PlayerManager(audioManager: audioManager)
        playerManager.queuePushDebounce = .zero
        playerManager.setSyncClient(server, deviceId: "test-device")
        audioManager.replaceQueue(["A", "B", "C", "X"].map(item))                       // X is local: the sync pushes
        let sync = Task { await playerManager.syncQueueWithServer() }
        var held = false
        for _ in 0..<2_000 where !held { held = await server.pushIsHeld; await Task.yield() }
        XCTAssertTrue(held, "precondition: the push must be in flight")
        audioManager.moveQueueItems(from: IndexSet(integer: 2), to: 0)                 // [C, A, B, X] while it is on the wire
        await server.releasePush()
        _ = await sync.value

        XCTAssertEqual(audioManager.queue.map(\.id), ["C", "A", "B", "X"], "the adopt overwrote the listener's reorder")
        for _ in 0..<2_000 where playerManager.queuePushTask == nil { await Task.yield() }
        await playerManager.queuePushTask?.value
        let onServer = await server.ids
        XCTAssertEqual(onServer, ["C", "A", "B", "X"], "nothing carried the reorder to the server")
        playerManager.cancelInFlightPlaybackSync()
    }

    // MARK: - Clip rows

    func test_aClipRowAndItsEpisodeRow_mergeAsTwoRows() {
        // Row keys, not urls: an episode row and its clip rows are separate rows in the merge.
        let clip = "ultra-moment:m1"
        let rows: [(name: String, local: [String], server: [String], expected: [String])] = [
            ("both sides hold both rows: the server's order wins for each",
             ["g1", clip, "g2"], [clip, "g2", "g1"], [clip, "g2", "g1"]),
            ("a clip row only this side holds stays after its episode",
             ["g1", clip, "g2"], ["g1", "g2"], ["g1", clip, "g2"]),
            ("a clip row only the server holds arrives where the server put it",
             ["g1", "g2"], ["g1", clip, "g2"], ["g1", clip, "g2"]),
        ]
        for c in rows {
            XCTAssertEqual(PlayerManager.mergedUpNextOrder(local: c.local, server: c.server), c.expected, c.name)
        }
    }

    // MARK: - The reported round trip

    /// Scenario: Play Next on the Mac, then the iPhone syncs, then the Mac syncs.
    func test_Scenario_playNextOnOneDevice_survivesTheOtherDevicesSync() async throws {
        let server = SharedQueueServer(serverQueue(["A", "B", "C"]))
        let macAudio = AudioManager(), phoneAudio = AudioManager()
        try await macAudio.awaitQueueRestoration()
        try await phoneAudio.awaitQueueRestoration()
        let mac = PlayerManager(audioManager: macAudio)
        let phone = PlayerManager(audioManager: phoneAudio)
        mac.setSyncClient(server, deviceId: "mac")
        phone.setSyncClient(server, deviceId: "iphone")
        macAudio.replaceQueue(["A", "B", "C"].map(item))
        phoneAudio.replaceQueue(["A", "B", "C"].map(item))
        await mac.syncQueueWithServer()

        // The Mac: Play Next on two episodes, then its debounced push lands.
        macAudio.insertNext(["X", "Y"].map(item))
        await mac.pushQueueToProServer()
        let afterMacPush = await server.ids
        XCTAssertEqual(afterMacPush, ["X", "Y", "A", "B", "C"], "precondition: the Mac's push carries its order")

        await phone.syncQueueWithServer()
        XCTAssertEqual(phoneAudio.queue.map(\.id), ["X", "Y", "A", "B", "C"],
                       "the iPhone put the Mac's Play Next episodes at the bottom")
        let afterPhoneSync = await server.ids
        XCTAssertEqual(afterPhoneSync, ["X", "Y", "A", "B", "C"], "the iPhone pushed a reordered queue back")

        await mac.syncQueueWithServer()
        XCTAssertEqual(macAudio.queue.map(\.id), ["X", "Y", "A", "B", "C"],
                       "the Mac's own Play Next episodes moved after the iPhone synced")

        mac.cancelInFlightPlaybackSync()
        phone.cancelInFlightPlaybackSync()
    }

    // MARK: - Added while the push is on the wire

    /// An episode added while the sync's push is in flight is not in the push, so the adopt
    /// that follows puts it back. It must go back where it was put, not to the bottom.
    func test_episodeAddedDuringThePush_keepsItsPlace() async throws {
        let rows: [(name: String, add: @MainActor (AudioManager, QueueItem) -> Void, expected: [String])] = [
            ("Play Next during the push stays at the top",
             { $0.insertNext([$1]) }, ["X", "A", "B", "C"]),
            ("control: Add to Queue during the push stays at the bottom",
             { $0.appendToQueue([$1]) }, ["A", "B", "C", "X"]),
        ]
        for row in rows {
            savedKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
            seedPreviousSync(["A", "B", "C"])
            let server = SharedQueueServer(serverQueue(["A", "B", "C"]), holdFirstPush: true)
            let audioManager = AudioManager()
            try await audioManager.awaitQueueRestoration()
            let playerManager = PlayerManager(audioManager: audioManager)
            playerManager.setSyncClient(server, deviceId: "test-device")
            audioManager.replaceQueue(["A", "B", "C"].map(item))

            let sync = Task { await playerManager.syncQueueWithServer() }
            var held = false
            for _ in 0..<2_000 where !held {
                held = await server.pushIsHeld
                await Task.yield()
            }
            XCTAssertTrue(held, "[\(row.name)] precondition: the push must be in flight")
            guard held else {
                await server.abortHeldPush()
                _ = await sync.value
                playerManager.cancelInFlightPlaybackSync()
                continue
            }
            row.add(audioManager, item("X"))
            await server.releasePush()
            _ = await sync.value

            XCTAssertEqual(audioManager.queue.map(\.id), row.expected, "[\(row.name)]")
            playerManager.cancelInFlightPlaybackSync()
        }
    }

    // MARK: - Pushed, then silently dropped by the server

    /// The server answers a push without an episode it was sent and without reporting it
    /// dropped (a server-side failure). The episode is kept here so the next push retries —
    /// and it must be kept where it was, not moved to the bottom.
    func test_episodeTheServerSilentlyDropped_keepsItsPlace() async throws {
        let rows: [(name: String, local: [String], dropped: String, expected: [String])] = [
            ("a Play Next the server dropped stays at the top", ["X", "A", "B"], "X", ["X", "A", "B"]),
            ("one dropped mid-queue stays mid-queue", ["A", "X", "B"], "X", ["A", "X", "B"]),
            ("control: one dropped at the bottom stays at the bottom", ["A", "B", "X"], "X", ["A", "B", "X"]),
        ]
        for row in rows {
            savedKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
            seedPreviousSync(row.local.filter { $0 != row.dropped })
            let server = SharedQueueServer(serverQueue(row.local.filter { $0 != row.dropped }),
                                           silentlyDrops: [row.dropped])
            let audioManager = AudioManager()
            try await audioManager.awaitQueueRestoration()
            let playerManager = PlayerManager(audioManager: audioManager)
            playerManager.setSyncClient(server, deviceId: "test-device")
            audioManager.replaceQueue(row.local.map(item))

            await playerManager.syncQueueWithServer()

            let pushedIncludedIt = await server.lastPushIds.contains(row.dropped)
            XCTAssertTrue(pushedIncludedIt, "[\(row.name)] precondition: the episode was pushed")
            XCTAssertEqual(audioManager.queue.map(\.id), row.expected, "[\(row.name)]")
            playerManager.cancelInFlightPlaybackSync()
        }
    }

    /// A row pushed for the first time is judged on the push's answer, not on the pull before the push. One the
    /// answer holds was not dropped (the live run logged "SERVER SILENTLY DROPPED 2 items" for two such rows). The control
    /// is unchanged: a row the server held at the pull is no candidate, so its absence from the answer is adopted (the
    /// answer's `queue` is the membership truth).
    func test_silentDrop_isJudgedOnThePushAnswer_notOnThePull() async throws {
        let rows: [(name: String, local: [String], pulled: [String], drops: Set<String>, expected: [String], silent: Int)] = [
            ("a row pushed for the first time and returned is not silently dropped", ["A", "N"], ["A"], [], ["A", "N"], 0),
            ("control: a row the server held, missing from the answer, is adopted as gone", ["A", "B"], ["A", "B"], ["B"], ["A"], 0),
            ("control: a row pushed for the first time and missing from the answer is kept", ["A", "N"], ["A"], ["N"], ["A", "N"], 1),
        ]
        for row in rows {
            savedKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
            seedPreviousSync(row.pulled)
            let server = SharedQueueServer(serverQueue(row.pulled), silentlyDrops: row.drops)
            let audioManager = AudioManager()
            try await audioManager.awaitQueueRestoration()
            let playerManager = PlayerManager(audioManager: audioManager)
            playerManager.setSyncClient(server, deviceId: "test-device")
            audioManager.replaceQueue(row.local.map(item))

            await playerManager.syncQueueWithServer()

            let pushed = await server.lastPushIds
            XCTAssertEqual(pushed, row.local, "[\(row.name)] precondition: every row was pushed")
            XCTAssertEqual(playerManager.lastSilentlyDroppedRowCount, row.silent, "[\(row.name)] silently dropped rows")
            XCTAssertEqual(audioManager.queue.map(\.id), row.expected, "[\(row.name)]")
            playerManager.cancelInFlightPlaybackSync()
        }
    }

    /// A sync that returns early judged nothing, so the seam reads 0, not the previous sync's count.
    func test_silentDropCount_isClearedBySyncThatReturnsEarly() async throws {
        seedPreviousSync(["A"])
        let server = SharedQueueServer(serverQueue(["A"]), silentlyDrops: ["N"])
        let audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        let playerManager = PlayerManager(audioManager: audioManager)
        playerManager.setSyncClient(server, deviceId: "test-device")
        audioManager.replaceQueue(["A", "N"].map(item))
        await playerManager.syncQueueWithServer()
        XCTAssertEqual(playerManager.lastSilentlyDroppedRowCount, 1, "precondition: the first sync judged N dropped")
        playerManager.cancelInFlightPlaybackSync()

        playerManager.setSyncClient(nil, deviceId: "test-device")
        await playerManager.syncQueueWithServer()

        XCTAssertEqual(playerManager.lastSilentlyDroppedRowCount, 0, "a sync with no client returns early and judges nothing")
    }
}

/// One server queue that several devices read and replace. With `holdFirstPush`, the first
/// push waits on the wire until `releasePush()`.
private actor SharedQueueServer: SyncClient {
    private var items: [QueueSyncItem]
    private var holdFirstPush: Bool
    private var heldPush: CheckedContinuation<Void, Never>?
    private let silentlyDrops: Set<String>
    private(set) var lastPushIds: [String] = []

    init(_ items: [QueueSyncItem], holdFirstPush: Bool = false, silentlyDrops: Set<String> = []) {
        self.items = items
        self.holdFirstPush = holdFirstPush
        self.silentlyDrops = silentlyDrops
    }

    var ids: [String] { items.compactMap(\.episodeGuid) }
    var pushIsHeld: Bool { heldPush != nil }

    /// Another device's write landing on the server.
    func setItems(_ items: [QueueSyncItem]) { self.items = items }

    func releasePush() {
        heldPush?.resume()
        heldPush = nil
    }

    func abortHeldPush() {
        holdFirstPush = false
        releasePush()
    }

    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { false }

    func getQueue() async throws -> [QueueSyncItem] { items }

    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        if holdFirstPush {
            holdFirstPush = false
            await withCheckedContinuation { heldPush = $0 }
        }
        lastPushIds = items.compactMap(\.episodeGuid)
        // A server-side failure: the item is neither stored nor reported dropped.
        self.items = items.filter { !silentlyDrops.contains($0.episodeGuid ?? "") }
        return QueueSyncResult(items: self.items, droppedItems: [])
    }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
}
