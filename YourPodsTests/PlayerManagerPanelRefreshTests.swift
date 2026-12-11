import XCTest
@testable import YourPods

/// Opening the Mac menu-bar panel pulls from the server (the panel's refocus pull). It used to call
/// `pullQueueFromProServer()`, the pre-CAS shape that REPLACES the local Up Next with `GET /queue`'s answer: no merge, no
/// queue version recorded, no profile or account fence after the await (xsurface-4). A Pro user who had just added or
/// reordered Up Next and clicked the menu-bar icon inside the 2 s push debounce lost the edit on both sides, because the
/// replace fires the membership callback, which cancels the pending push and schedules a push of the replaced list.
///
/// The panel now takes the same merge path every other sync takes (`syncQueueWithServer`): server-new items join the local
/// queue, local-only items survive until the push lands, the version is recorded, and the fences hold. The tests here pin
/// the add; a reorder inside the debounce is kept by the same merge, pinned in `QueueSyncMergeOrderTests` (audit 03.5).
///
/// The Mac test host is the Mac app itself and must stay read-only, so what the panel does is pinned here, from iOS: the
/// pull it makes is `PlayerManager.refreshFromServerForPanel()` (driven below), and a source guard pins that the panel calls
/// exactly that.
@MainActor
final class PlayerManagerPanelRefreshTests: XCTestCase {

    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!

    private static let defaultsKeys = ["proQueueVersion", "hasCompletedInitialQueuePull", "proQueueSyncCompleted",
                                       PlayerManager.proQueueSyncServerGuidsKey]

    override func setUp() async throws {
        try await super.setUp()
        clearAudioPersistenceDefaults()
        for key in Self.defaultsKeys { UserDefaults.standard.removeObject(forKey: key) }
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        playerManager = PlayerManager(audioManager: audioManager)
    }

    override func tearDown() async throws {
        clearAudioPersistenceDefaults()
        for key in Self.defaultsKeys { UserDefaults.standard.removeObject(forKey: key) }
        playerManager = nil
        audioManager = nil
        try await super.tearDown()
    }

    private func makeQueueItem(id: String) -> QueueItem {
        QueueItem(id: id, title: "Episode \(id)", podcastTitle: "Show", audioUrl: "https://example.com/\(id).mp3",
                  artworkUrl: nil, durationSeconds: 3600, positionSeconds: 0,
                  podcastUrl: "https://example.com/feed.xml", pubDate: nil)
    }

    private func serverItem(_ guid: String, sortOrder: Int) -> QueueSyncItem {
        QueueSyncItem(podcastUrl: "https://example.com/feed.xml", episodeUrl: "https://example.com/\(guid).mp3",
                      episodeGuid: guid, sortOrder: sortOrder, positionSec: 0, title: "Episode \(guid)",
                      podcastTitle: "Show")
    }

    // MARK: - The pull is the merge, not a replace

    /// The failure scenario: an Up Next edit the server has not seen yet (inside the push debounce) survives the panel.
    func test_panelRefresh_keepsALocalUpNextEdit_theServerHasNotSeen() async {
        let spy = QueueCASSpy(serverItems: [serverItem("B", sortOrder: 0)], serverVersion: 7)
        playerManager.setSyncClient(spy, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value
        audioManager.replaceQueue([makeQueueItem(id: "A"), makeQueueItem(id: "B")])   // A was added a moment ago

        await playerManager.refreshFromServerForPanel()

        XCTAssertTrue(audioManager.queue.map(\.id).contains("A"),
                      "the server's older queue must not wipe an edit that has not been pushed yet")
        XCTAssertTrue(audioManager.queue.map(\.id).contains("B"))
    }

    /// Items the other device added join the queue instead of replacing it (the merge in `syncQueueWithServer`).
    func test_panelRefresh_mergesServerNewItemsIntoTheLocalQueue() async {
        let spy = QueueCASSpy(serverItems: [serverItem("B", sortOrder: 0), serverItem("C", sortOrder: 1)], serverVersion: 7)
        playerManager.setSyncClient(spy, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value
        audioManager.replaceQueue([makeQueueItem(id: "A"), makeQueueItem(id: "B")])

        await playerManager.refreshFromServerForPanel()

        XCTAssertEqual(Set(audioManager.queue.map(\.id)), ["A", "B", "C"], "merged, not replaced")
    }

    /// The version the merge path records is what the next push is conditional on; the replace never recorded one.
    func test_panelRefresh_recordsTheServersQueueVersion() async {
        let spy = QueueCASSpy(serverItems: [serverItem("B", sortOrder: 0)], serverVersion: 7)
        playerManager.setSyncClient(spy, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value
        audioManager.replaceQueue([makeQueueItem(id: "B")])
        UserDefaults.standard.removeObject(forKey: "proQueueVersion")

        await playerManager.refreshFromServerForPanel()

        XCTAssertNotNil(UserDefaults.standard.object(forKey: "proQueueVersion") as? NSNumber,
                        "the merge path records the queue version it pulled")
    }

    // MARK: - The panel's reconcile does not walk the player back

    /// The panel reconciles with no push before it. The server still flags Z, ten minutes older than the listener's last act
    /// on A, the paused episode here: the listener has moved past it, so it is not a handoff. `ReconcileSpy`, because the
    /// class's `QueueCASSpy` does not support playback reconciliation and never reaches the reconcile.
    func test_panelRefresh_doesNotWalkThePlayerBackToAnOlderFlag() async {
        let baselinesFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("panel-baselines-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: baselinesFile) }
        playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: baselinesFile)
        audioManager.networkMonitor = MockNetworkMonitor(isConnected: false)   // a walk-back's load resolves no URL
        let spy = ReconcileSpy()
        playerManager.setSyncClient(spy, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value   // the login sync reads nil: nothing to adopt
        audioManager.currentItem = makeQueueItem(id: "A")
        audioManager.seek(to: 0)   // the listener's last act on A, stamped now
        let wire = ISO8601DateFormatter()
        wire.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let tenMinutesAgo = wire.string(from: Date().addingTimeInterval(-600))
        await spy.setCurrentPlaybackResponse(ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml", episodeUrl: "https://example.com/Z.mp3", episodeGuid: "Z",
            positionSec: 0, durationSec: 3600, title: "Episode Z", podcastTitle: "Show", artUrl: nil,
            updatedAt: tenMinutesAgo, nowPlaying: true, completed: false, hidden: nil, clientUpdatedAt: tenMinutesAgo
        ))

        await playerManager.refreshFromServerForPanel()

        XCTAssertEqual(audioManager.currentItem?.audioUrl, "https://example.com/A.mp3",
                       "a flag older than this device's last change must not take the paused player")
    }

    // MARK: - What the panel calls

    private func productionSource(_ relativePath: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
    }

    func test_theMacPanelRefocus_callsTheSharedPull_andNeverTheReplace() throws {
        let source = try productionSource("YourPods/YourPods/Mac/MacMenuBarLiveSource.swift")
        let start = try XCTUnwrap(source.range(of: "func requestRefocus()"), "the panel's refocus entry")
        let end = try XCTUnwrap(source.range(of: "private func observePlayback()", range: start.upperBound..<source.endIndex))
        let body = String(source[start.upperBound..<end.lowerBound])

        XCTAssertTrue(body.contains("refreshFromServerForPanel()"), "the panel pulls through the shared merge path")
        XCTAssertFalse(body.contains("pullQueueFromProServer"), "the panel must never REPLACE the local Up Next")
        XCTAssertFalse(body.contains("replaceQueue"), "the panel must never REPLACE the local Up Next")
        XCTAssertTrue(body.contains("player.isLaunchPullInFlight"), "the panel's pull is never made alongside the launch pull")
    }

    /// `pullQueueFromProServer` is the pre-merge replace. It stays defined (its own tests pin it) but no production surface
    /// calls it, and the panel was the only one that did.
    func test_noProductionSurface_callsTheReplacingPull() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let sources = root.appendingPathComponent("YourPods/YourPods")
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var callers: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            guard url.lastPathComponent != "PlayerManager.swift" else { continue }
            if try String(contentsOf: url, encoding: .utf8).contains("pullQueueFromProServer") {
                callers.append(url.lastPathComponent)
            }
        }
        XCTAssertEqual(callers, [], "a surface calls the replacing queue pull again")
    }
}
