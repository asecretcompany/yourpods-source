import XCTest
import WatchConnectivity
import SwiftData
@testable import YourPods

class MockWatchSession: WatchSessionProtocol {
    var delegate: WCSessionDelegate?
    var isPaired: Bool = true
    var isReachable: Bool = true
    var isWatchAppInstalled: Bool = true
    var lastUpdatedContext: [String : Any]?
    var lastSentMessage: [String : Any]?
    var contextUpdateCount = 0
    var sentMessages: [[String: Any]] = []
    /// The `transferUserInfo` queue: what is still outstanding, in order. A cancel removes entries.
    var queuedUserInfos: [[String: Any]] = []
    /// The `transferFile` queue, likewise.
    var queuedFiles: [(URL, [String: Any])] = []
    var cancelledUserInfoCount = 0
    /// The `"id"` metadata of every cancelled file transfer.
    var cancelledFileIds: [String] = []
    /// Called after each `queueUserInfo`, so a test can wait for a send that crosses a detached task.
    var onQueueUserInfo: (([String: Any]) -> Void)?

    func activate() {}
    func updateApplicationContext(_ context: [String : Any]) throws {
        lastUpdatedContext = context
        contextUpdateCount += 1
    }
    func sendMessage(_ message: [String : Any], replyHandler: (([String : Any]) -> Void)?, errorHandler: ((Error) -> Void)?) {
        lastSentMessage = message
        sentMessages.append(message)
    }
    func queueUserInfo(_ userInfo: [String: Any]) {
        queuedUserInfos.append(userInfo)
        onQueueUserInfo?(userInfo)
    }
    func cancelQueuedUserInfo(where shouldCancel: ([String: Any]) -> Bool) {
        let before = queuedUserInfos.count
        queuedUserInfos.removeAll(where: shouldCancel)
        cancelledUserInfoCount += before - queuedUserInfos.count
    }
    func queueFile(_ file: URL, metadata: [String: Any]) {
        queuedFiles.append((file, metadata))
    }
    func cancelQueuedFiles(where shouldCancel: ([String: Any]) -> Bool) {
        cancelledFileIds += queuedFiles.filter { shouldCancel($0.1) }.compactMap { $0.1["id"] as? String }
        queuedFiles.removeAll { shouldCancel($0.1) }
    }
}

@MainActor
final class WatchSyncTests: XCTestCase {
    
    var watchService: WatchService!
    var audioManager: AudioManager!
    var mockSession: MockWatchSession!
    var container: ModelContainer!
    var context: ModelContext!
    var podcastManager: PodcastManager!
    var playerManager: PlayerManager!

    override func setUp() async throws {
        try await super.setUp()
        // Clean slate for queue keys
        UserDefaults.standard.removeObject(forKey: "savedQueue")
        UserDefaults.standard.removeObject(forKey: "savedCurrentItem")
        UserDefaults.standard.removeObject(forKey: "savedCurrentPosition")

        watchService = WatchService.shared
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        watchService.audioManager = audioManager

        mockSession = MockWatchSession()
        watchService.session = mockSession

        // In-memory SwiftData stack for watch-position persistence tests.
        container = try! ModelContainer(
            for: Podcast.self, Episode.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        context = container.mainContext
        podcastManager = PodcastManager(modelContext: context)
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = podcastManager
    }
    
    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "savedQueue")
        UserDefaults.standard.removeObject(forKey: "savedCurrentItem")
        UserDefaults.standard.removeObject(forKey: "savedCurrentPosition")
        try await super.tearDown()
    }
    
    func testSyncQueue_IncludesCurrentItemAndUpcoming() {
        // GIVEN: A current item and an upcoming queue
        let current = QueueItem(
            id: "current-id",
            title: "Current Episode",
            podcastTitle: "Podcast A",
            audioUrl: "https://example.com/1.mp3",
            artworkUrl: "https://example.com/1.jpg",
            durationSeconds: 3600,
            positionSeconds: 100,
            podcastUrl: "https://example.com/feed",
            pubDate: nil
        )
        
        let upcoming = QueueItem(
            id: "upcoming-id",
            title: "Upcoming Episode",
            podcastTitle: "Podcast A",
            audioUrl: "https://example.com/2.mp3",
            artworkUrl: "https://example.com/2.jpg",
            durationSeconds: 3600,
            positionSeconds: 0,
            podcastUrl: "https://example.com/feed",
            pubDate: nil
        )
        
        audioManager.currentItem = current
        audioManager.appendToQueue([upcoming])
        
        // WHEN: Syncing the queue
        watchService.syncQueue(autoSyncEnabled: true)
        
        // THEN: The context should include both current and upcoming
        guard let queue = mockSession.lastUpdatedContext?["queue"] as? [[String: Any]] else {
            XCTFail("Queue missing from context")
            return
        }
        
        XCTAssertEqual(queue.count, 2, "Queue should include currentItem + upcoming items")
        XCTAssertEqual(queue[0]["id"] as? String, "current-id")
        XCTAssertEqual(queue[1]["id"] as? String, "upcoming-id")
    }
    
    func testSyncQueue_IncludesArtistField() {
        let upcoming = QueueItem(
            id: "upcoming-id",
            title: "Upcoming Episode",
            podcastTitle: "Podcast A",
            audioUrl: "https://example.com/2.mp3",
            artworkUrl: "https://example.com/2.jpg",
            durationSeconds: 3600,
            positionSeconds: 0,
            podcastUrl: "https://example.com/feed",
            pubDate: nil
        )
        audioManager.appendToQueue([upcoming])
        
        watchService.syncQueue(autoSyncEnabled: true)
        
        guard let queue = mockSession.lastUpdatedContext?["queue"] as? [[String: Any]] else {
            XCTFail("Queue missing from context")
            return
        }
        
        XCTAssertNotNil(queue[0]["artist"], "Each item must have an 'artist' field for Watch compatibility")
        XCTAssertEqual(queue[0]["artist"] as? String, "Podcast A")
    }



    func testSyncQueue_IncludesPositionSyncInterval_Default30() {
        // GIVEN: Default settings (watchPositionSyncInterval not explicitly set)
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "watchPositionSyncInterval")
        
        let upcoming = QueueItem(
            id: "interval-test",
            title: "Interval Episode",
            podcastTitle: "Podcast A",
            audioUrl: "https://example.com/interval.mp3",
            artworkUrl: nil,
            durationSeconds: 3600,
            positionSeconds: 0,
            podcastUrl: "https://example.com/feed",
            pubDate: nil
        )
        audioManager.appendToQueue([upcoming])
        
        // WHEN: Syncing the queue with default interval
        watchService.syncQueue(autoSyncEnabled: true)
        
        // THEN: The context should include positionSyncInterval defaulting to 30
        let interval = mockSession.lastUpdatedContext?["positionSyncInterval"] as? Int
        XCTAssertNotNil(interval, "positionSyncInterval must be included in application context")
        XCTAssertEqual(interval, 30, "Default position sync interval should be 30 seconds")
    }
    
    func testSyncQueue_IncludesPositionSyncInterval_CustomValue() {
        // GIVEN: A custom watchPositionSyncInterval of 60
        let defaults = UserDefaults.standard
        defaults.set(60, forKey: "watchPositionSyncInterval")
        defer { defaults.removeObject(forKey: "watchPositionSyncInterval") }
        
        let upcoming = QueueItem(
            id: "interval-custom",
            title: "Custom Interval Episode",
            podcastTitle: "Podcast A",
            audioUrl: "https://example.com/custom.mp3",
            artworkUrl: nil,
            durationSeconds: 3600,
            positionSeconds: 0,
            podcastUrl: "https://example.com/feed",
            pubDate: nil
        )
        audioManager.appendToQueue([upcoming])
        
        // WHEN: Syncing with custom interval
        watchService.syncQueue(autoSyncEnabled: true, watchPositionSyncInterval: 60)
        
        // THEN: The context should reflect the custom interval
        let interval = mockSession.lastUpdatedContext?["positionSyncInterval"] as? Int
        XCTAssertEqual(interval, 60, "Custom position sync interval should be transmitted to watch")
    }

    // MARK: - Watch→iPhone resume: position persistence (forward-only)

    @discardableResult
    private func makePodcastWithEpisode(guid: String = "ep-1", listenedSeconds: Int = 0) -> Episode {
        let podcast = Podcast(url: "https://example.com/feed", title: "Test Pod")
        let episode = Episode(guid: guid, title: "Episode \(guid)", audioUrl: "https://example.com/\(guid).mp3", pubDate: Date())
        episode.listenedSeconds = listenedSeconds
        episode.podcast = podcast
        podcast.episodes = [episode]
        context.insert(podcast)
        context.insert(episode)
        podcastManager.subscriptions = [podcast]
        return episode
    }

    func test_updateProgress_persistsListenedSeconds_whenEpisodeNotLoaded() {
        let episode = makePodcastWithEpisode(listenedSeconds: 0)
        XCTAssertNil(audioManager.currentItem)
        playerManager.updateProgress(episodeId: "ep-1", position: 1500)
        XCTAssertEqual(episode.listenedSeconds, 1500)
    }

    func test_updateProgress_isForwardOnly_neverRewinds() {
        let episode = makePodcastWithEpisode(listenedSeconds: 2000)
        playerManager.updateProgress(episodeId: "ep-1", position: 1500)
        XCTAssertEqual(episode.listenedSeconds, 2000)
    }

    func test_updateProgress_isIdempotent_onDoubleDelivery() {
        let episode = makePodcastWithEpisode(listenedSeconds: 0)
        playerManager.updateProgress(episodeId: "ep-1", position: 1500)
        playerManager.updateProgress(episodeId: "ep-1", position: 1500)
        XCTAssertEqual(episode.listenedSeconds, 1500)
    }

    func test_updateProgress_unknownGuid_isNoOp() {
        let episode = makePodcastWithEpisode(listenedSeconds: 300)
        playerManager.updateProgress(episodeId: "nope", position: 1500)
        XCTAssertEqual(episode.listenedSeconds, 300)
    }

    // MARK: - Watch→iPhone resume: whose clock stamped the position

    private func loadedWatchEpisode() -> QueueItem {
        QueueItem(
            id: "ep-1", title: "Episode ep-1", podcastTitle: "Test Pod",
            audioUrl: "https://example.com/ep-1.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 0,
            podcastUrl: "https://example.com/feed", pubDate: nil)
    }

    /// Per the sync contract, a position is stamped when it was observed. A watch
    /// position echo used to reach the player through
    /// `audioManager.seek(to:)`, and `seek` opens with `stampPlaybackEvent()` — which
    /// promotes THIS device's playback event clock to the instant the echo was
    /// *received*. But the position was observed on the WATCH, at `sentAt`: an echo
    /// sent while the watch was unreachable rides `transferUserInfo`, which is queued
    /// and never superseded, so receipt can be far later than observation. Stamping
    /// receipt time lets a phone that played nothing claim the newest change and
    /// outrank a genuinely later position written on another device.
    func test_updateProgress_stampsTheInstantTheWatchObserved_notReceiptTime() {
        let receipt = Date(timeIntervalSince1970: 1_800_000_000)
        let observedOnWatch = Date(timeIntervalSince1970: 1_700_000_000)

        // A dedicated manager so the clock is deterministic. The phone's last change predates
        // the watch's observation (an echo older than that is not adopted), and from the
        // echo on every stamp this code takes on its own behalf resolves to `receipt`, so
        // landing on `observedOnWatch` can only have come from the echo.
        var clock = Date(timeIntervalSince1970: 1_600_000_000)
        let audio = AudioManager(now: { clock })
        let player = PlayerManager(audioManager: audio)
        player.podcastManager = podcastManager
        makePodcastWithEpisode(listenedSeconds: 0)
        audio.currentItem = loadedWatchEpisode()
        clock = receipt

        player.updateProgress(episodeId: "ep-1", position: 1500, observedAt: observedOnWatch)

        XCTAssertEqual(audio.playbackEventTime, observedOnWatch,
                       "the echo carries the watch's observation instant, so the event "
                       + "clock must land there — receipt time would let this device "
                       + "outrank a newer change it never made")
        XCTAssertEqual(audio.currentPosition, 1500,
                       "the adopt must still move the displayed position: with no "
                       + "AVPlayerItem loaded a bare seek is inert, which is why this "
                       + "routes through adoptRemotePosition rather than seek")
    }

    /// The same path from an older watch build, which sends no `sentAt`. There is no
    /// honest observation instant available, so the clock must be left ALONE rather
    /// than promoted to now — inventing a receipt-time stamp is exactly the bug above.
    func test_updateProgress_withoutAnObservedInstant_leavesTheEventClockAlone() {
        let launch = Date(timeIntervalSince1970: 1_700_000_000)
        var clock = launch
        let audio = AudioManager(now: { clock })
        let player = PlayerManager(audioManager: audio)
        player.podcastManager = podcastManager
        makePodcastWithEpisode(listenedSeconds: 0)
        audio.currentItem = loadedWatchEpisode()

        // Time passes, then a legacy echo with no `sentAt` arrives.
        clock = Date(timeIntervalSince1970: 1_800_000_000)
        player.updateProgress(episodeId: "ep-1", position: 1500)

        XCTAssertEqual(audio.playbackEventTime, launch,
                       "with no observation instant the honest answer is to claim "
                       + "nothing — promoting the clock to receipt time is the same "
                       + "false claim this defect is about")
        XCTAssertEqual(audio.currentPosition, 1500,
                       "declining to stamp the clock must not cost the position itself")
    }

    /// A Watch echo is another device's position, and it is adopted like one. It used to seek whenever it was 5 s
    /// ahead of the phone: a queued `transferUserInfo` echo, delivered late, moved a phone that was playing (or about to play
    /// again after a stall), and an echo older than the phone's own last change moved the playhead back and wound the
    /// phone's event clock back with it. Now only an idle phone adopts it, and only when the watch observed it after the
    /// phone's last change (within the usual clock-skew allowance). The forward-only persist still runs either way. A phone
    /// mid-load is busy too (`loadedItemBusyReason`: "mid-load"): an echo seeking it would race the load's own seek.
    func test_updateProgress_liveAdopt_onlyWhenThePhoneIsIdle_andTheEchoIsNewer_table() {
        let lastChange = Date(timeIntervalSince1970: 1_750_000_000)
        let rows: [(name: String, wantsPlayback: Bool, isPlaying: Bool, isLoading: Bool, observedAt: Date, position: TimeInterval,
                    stamp: Date)] = [
            ("the phone is playing", true, true, false, lastChange.addingTimeInterval(60), 600, lastChange),
            ("the phone means to play (a stall or stream recovery)", true, false, false, lastChange.addingTimeInterval(60), 600,
             lastChange),
            ("the phone is mid-load", false, false, true, lastChange.addingTimeInterval(60), 600, lastChange),
            ("EDGE: the echo predates the phone's last change", false, false, false, lastChange.addingTimeInterval(-600), 600,
             lastChange),
            ("control: an idle phone, a newer echo", false, false, false, lastChange.addingTimeInterval(60), 1500,
             lastChange.addingTimeInterval(60)),
        ]
        makePodcastWithEpisode(listenedSeconds: 0)
        for row in rows {
            let audio = AudioManager(now: { lastChange })
            let player = PlayerManager(audioManager: audio)
            player.podcastManager = podcastManager
            audio.currentItem = loadedWatchEpisode()
            audio.seek(to: 600)   // the phone's last change: nothing is loaded, so it moves the playhead and stamps the clock
            audio.testableSetTransitionState(row.isLoading)
            audio.setWantsPlaybackForTest(row.wantsPlayback)
            audio.isPlaying = row.isPlaying

            player.updateProgress(episodeId: "ep-1", position: 1500, observedAt: row.observedAt)

            XCTAssertEqual(audio.currentPosition, row.position, "[\(row.name)] the playhead")
            XCTAssertEqual(audio.playbackEventTime, row.stamp, "[\(row.name)] the phone's event clock")
            audio.setWantsPlaybackForTest(false)
            audio.isPlaying = false
            audio.testableSetTransitionState(false)
        }
    }

    // MARK: - refresh_queue reply payload

    func test_refreshQueueReply_containsQueuePayload() async {
        // GIVEN: a current item and one upcoming item
        let current = QueueItem(
            id: "cur", title: "Current", podcastTitle: "Pod A",
            audioUrl: "https://example.com/c.mp3", artworkUrl: nil,
            durationSeconds: 100, positionSeconds: 10,
            podcastUrl: "https://example.com/feed", pubDate: nil)
        let next = QueueItem(
            id: "next", title: "Next", podcastTitle: "Pod A",
            audioUrl: "https://example.com/n.mp3", artworkUrl: nil,
            durationSeconds: 200, positionSeconds: 0,
            podcastUrl: "https://example.com/feed", pubDate: nil)
        audioManager.currentItem = current
        audioManager.appendToQueue([next])

        // WHEN
        let reply = await watchService.refreshQueueReply()

        // THEN: the reply carries the full queue in wire format
        let queue = reply["queue"] as? [[String: Any]]
        XCTAssertEqual(queue?.count, 2)
        XCTAssertEqual(queue?.first?["id"] as? String, "cur")
        XCTAssertEqual(queue?.last?["id"] as? String, "next")
        XCTAssertNotNil(WatchWireFormat.decodeQueueItem(queue!.first!))
    }

    // MARK: - syncQueue dedupe / throttle (battery fix)

    /// `WatchService.shared` is a true singleton whose dedupe/throttle state
    /// (`lastStableFingerprint`, `lastContextPushAt`, ...) persists across every
    /// test in this process, not just within one test method. Deriving queue-item
    /// ids from the running test's name keeps each test's fingerprint globally
    /// unique so a prior test's residual state can never accidentally throttle
    /// (or fail to throttle) this test's first push.
    private var uniqueTestSuffix: String {
        name.filter { $0.isLetter || $0.isNumber }
    }

    /// Seed `currentItem` (fixed id for this test) + one upcoming item. Calling
    /// again with a different `currentPosition` mutates only the position,
    /// simulating a same-episode position tick — membership/order/metadata
    /// stay identical.
    private func seedQueue(currentPosition: Int) {
        let suffix = uniqueTestSuffix
        audioManager.currentItem = QueueItem(
            id: "current-\(suffix)", title: "Current \(suffix)", podcastTitle: "Pod \(suffix)",
            audioUrl: "https://example.com/\(suffix)-current.mp3", artworkUrl: nil,
            durationSeconds: 1800, positionSeconds: currentPosition,
            podcastUrl: "https://example.com/feed-\(suffix)", pubDate: nil)
        if audioManager.queue.isEmpty {
            audioManager.appendToQueue([QueueItem(
                id: "upcoming-\(suffix)", title: "Upcoming \(suffix)", podcastTitle: "Pod \(suffix)",
                audioUrl: "https://example.com/\(suffix)-upcoming.mp3", artworkUrl: nil,
                durationSeconds: 1800, positionSeconds: 0,
                podcastUrl: "https://example.com/feed-\(suffix)", pubDate: nil)])
        }
    }

    /// Append a new, previously-unseen episode to the queue — a membership change.
    private func appendEpisodeToQueue(id: String) {
        let suffix = uniqueTestSuffix
        audioManager.appendToQueue([QueueItem(
            id: "\(id)-\(suffix)", title: "Episode \(id)", podcastTitle: "Pod \(suffix)",
            audioUrl: "https://example.com/\(suffix)-\(id).mp3", artworkUrl: nil,
            durationSeconds: 1800, positionSeconds: 0,
            podcastUrl: "https://example.com/feed-\(suffix)", pubDate: nil)])
    }

    func test_syncQueue_positionOnlyChange_isThrottled() {
        seedQueue(currentPosition: 10)          // helper: current + one upcoming
        watchService.syncQueue(watchPositionSyncInterval: 30)
        XCTAssertEqual(mockSession.contextUpdateCount, 1)

        // Position ticks forward 5s — same membership/order/metadata.
        seedQueue(currentPosition: 15)
        watchService.syncQueue(watchPositionSyncInterval: 30)
        XCTAssertEqual(mockSession.contextUpdateCount, 1, "position-only change within interval must not push")
    }

    func test_syncQueue_membershipChange_pushesImmediately() {
        seedQueue(currentPosition: 10)
        watchService.syncQueue(watchPositionSyncInterval: 30)
        appendEpisodeToQueue(id: "new-ep")      // helper
        watchService.syncQueue(watchPositionSyncInterval: 30)
        XCTAssertEqual(mockSession.contextUpdateCount, 2)
    }

    func test_syncQueue_doesNotSendDuplicateQueueMessage() {
        seedQueue(currentPosition: 10)
        mockSession.isReachable = true
        watchService.syncQueue()
        XCTAssertTrue(mockSession.sentMessages.allSatisfy { $0["queue"] == nil },
                      "the watch ignores message-borne queues; this push is pure radio waste")
    }

    func test_updatePlaybackState_unchangedInfo_doesNotPush() {
        watchService.updatePlaybackState()
        let count = mockSession.contextUpdateCount
        watchService.updatePlaybackState()   // nothing changed
        XCTAssertEqual(mockSession.contextUpdateCount, count)
    }

    func test_syncQueueWithSettings_respectsDisabledWatchSync() {
        let settings = SettingsManager()          // uses UserDefaults — set and restore
        settings.watchSyncEnabled = false
        watchService.settingsManager = settings
        defer { settings.watchSyncEnabled = true }

        seedQueue(currentPosition: 0)
        watchService.syncQueueWithSettings()
        XCTAssertEqual(mockSession.contextUpdateCount, 0, "watchSyncEnabled=false must suppress pushes")
    }

    // MARK: - Sync to Apple Watch off

    func test_refreshQueueReply_withWatchSyncOff_carriesNoQueue() async throws {
        let suite = "WatchSyncOff-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.watchSyncEnabled = false
        watchService.settingsManager = settings                 // weak: `settings` lives to the end of the test
        defer { watchService.settingsManager = nil }
        seedQueue(currentPosition: 0)

        let reply = await watchService.refreshQueueReply()

        XCTAssertNil(reply["queue"], "with Sync to Apple Watch off, the background refresh must not hand the watch a queue to auto-download")
        XCTAssertEqual(reply["status"] as? String, "disabled")
    }

    // MARK: - Feed URL and P3-stripped enclosure (watch protected feeds)

    /// The queue row carries the feed it belongs to, so the watch can find that feed's login. Its enclosure is stripped
    /// only for an item that is private-mode (resolved on the phone when the item was queued): the stripped URL is still
    /// a valid, playable URL, so an older watch plays it unchanged.
    func test_queueRow_sendsStrippedURL_onlyWhenItemIsPrivate_table() {
        let tracked = "https://dts.podtrac.com/redirect.mp3/cdn.example.com/episodes/ep1.mp3"
        let stripped = TrackingURLStripper.strip(tracked).url
        XCTAssertNotEqual(stripped, tracked, "fixture: the stripper must change this URL, or the table proves nothing")

        for (privacyMode, expectedURL) in [(true, stripped), (false, tracked)] {
            let item = QueueItem(
                id: "g-1", title: "Ep", podcastTitle: "Show", audioUrl: tracked, artworkUrl: nil,
                durationSeconds: 60, podcastUrl: "https://example.com/feed", pubDate: nil,
                privacyMode: privacyMode)

            let payload = WatchService.queueItemPayload(item, autoDownload: false)

            XCTAssertEqual(payload["url"] as? String, expectedURL, "privacyMode \(privacyMode)")
            XCTAssertEqual(payload["podcastUrl"] as? String, item.podcastUrl, "privacyMode \(privacyMode)")
            XCTAssertEqual(WatchWireFormat.decodeQueueItem(payload)?.podcastUrl, "https://example.com/feed",
                           "the watch's own decoder reads the feed back")
        }
    }

    // MARK: - Play/pause edges

    private func poll(maxIterations: Int = 10_000, until condition: () -> Bool) async -> Bool {
        var spins = 0
        while !condition() { guard spins < maxIterations else { return false }; spins += 1; await Task.yield() }
        return true
    }

    func test_aPauseOnThePhone_withNoItemChange_reachesTheWatch() async {
        seedQueue(currentPosition: 10)
        audioManager.isPlaying = true
        watchService.updatePlaybackState()                    // the watch last heard "playing"
        watchService.startObservingPlaybackState()
        defer { watchService.stopObservingPlaybackState() }

        audioManager.isPlaying = false                        // lock screen / AirPods pause: no item change
        let reached = await poll {
            (self.mockSession.lastUpdatedContext?["playback_info"] as? [String: Any])?["isPlaying"] as? Bool == false
        }
        XCTAssertTrue(reached, "playback_info.isPlaying must follow a play/pause edge, not only an item change")
    }
}
