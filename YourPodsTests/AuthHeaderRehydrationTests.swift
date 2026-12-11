import XCTest
import AVFoundation
@testable import YourPods

/// Protected-feed auth headers must be resolved at PLAY time, not only at
/// enqueue time.
///
/// `QueueItem.authHeaders` is deliberately excluded from `CodingKeys` —
/// credentials must never be persisted alongside the queue
/// (`KeychainHelperTests.test_queueItem_authHeaders_notSerialized`). The
/// consequence is that every item which comes back from `restoreQueue()` or
/// from a Pro queue-sync rebuild arrives with `authHeaders == nil`, even when
/// its feed needs Basic auth. Nothing re-populated them.
///
/// `playEpisode` has two consumers of `item.authHeaders`: the URL resolve
/// `resolveUrl(streamUrl, headers: item.authHeaders)` (online only) and the
/// `AVURLAsset` header options (both branches). Neither is directly observable
/// — `urlResolver` is a `private let` actor with no injection point, and
/// `AVURLAsset` exposes no way to read its options back.
///
/// **What these tests observe, and why.** They assert on two things, and the
/// distinction matters:
///
/// 1. **`onItemChanged`'s payload — the consumer-side evidence.** `playEpisode`
///    calls `onItemChanged?(item)` with the *same local `var item`* that both
///    consumers read, after both have run, and `item` is assigned exactly twice
///    in the whole function (`var item = incomingItem`, and the auth
///    rehydration itself). So the delivered item IS the consumed value.
/// 2. **`currentItem` — the mirror.** A *separate* assignment, made because
///    non-playback readers see it: `EmbeddedChapterExtractor.makeAsset(for:)`
///    reads `authHeaders` off `currentItem` via `ChapterCoordinator`.
///
/// Asserting on `currentItem` alone is **not sufficient**, and this is not
/// hypothetical: with only that assertion, a mutation that writes the header to
/// `currentItem` but never to `item` — reintroducing the entire defect on both
/// branches — passes the whole class. Both assertions are kept because both
/// surfaces are real; the delivered item is the one that proves the fix.
///
/// ## What this class does NOT cover — measured, not assumed
///
/// It proves the header is **attached to the item the consumers read**. It does
/// **not** prove the final hop — that the item's headers actually reach
/// `AVURLAsset`'s options and `resolveUrl`'s `headers:` argument. Two mutations
/// corrupt exactly that hop while leaving `item` intact, and **both survive the
/// whole class 5/5**:
///
/// - `AVURLAsset(url: playbackUrl, options: nil)` — drops the header options
///   outright, reintroducing the full user-visible symptom on **both**
///   branches.
/// - `resolveUrl(streamUrl, headers: nil)` — same shape on the online branch.
///
/// This is a real gap, not a technicality, and it is unclosable at the unit
/// level: `AVURLAsset` exposes **no getter for its options**, and `urlResolver`
/// is `private let urlResolver = URLResolver()` (in `AudioManager`) — an
/// `actor` with no initializer injection and no setter. Closing it needs either
/// a seam around the resolver (not added here) or an end-to-end run
/// against a real Basic-auth feed, which nobody has done yet.
///
/// **Do not read a green run here as proof that authenticated playback works.**
///
/// Since 2026-11-17 `StreamLoginHostScopeTests` closes that hop for a login
/// read at play time: through an injected resolver and `assetFactory`, its rows
/// with the login from the live lookup check the resolver's request and the
/// asset's headers directly.
final class AuthHeaderRehydrationTests: XCTestCase {

    private static let protectedFeed = "https://protected.example.com/feed.xml"
    private static let storedHeader = "Basic dXNlcjpwYXNz"

    /// Installs a capture on `onItemChanged` and returns a reader for the item
    /// `playEpisode` delivered — i.e. the value the consumers actually used.
    @MainActor
    private func captureDeliveredItem(from audioManager: AudioManager) -> () -> QueueItem? {
        final class Box { var item: QueueItem? }
        let box = Box()
        audioManager.onItemChanged = { box.item = $0 }
        return { box.item }
    }

    /// An item as it comes back from queue restore / Pro queue-sync rebuild:
    /// no `authHeaders`, no `localFileUrl`.
    private func restoredItem(
        id: String,
        feed: String = AuthHeaderRehydrationTests.protectedFeed,
        audioUrl: String? = nil
    ) -> QueueItem {
        QueueItem(
            id: id, title: "Protected Episode", podcastTitle: "Protected Pod",
            audioUrl: audioUrl ?? "https://protected.example.com/\(id).mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 0,
            podcastUrl: feed, pubDate: nil
        )
    }

    // MARK: - Offline branch

    /// Offline, `playEpisode` skips URL resolution entirely and hands the raw
    /// URL straight to `AVURLAsset`, whose only source of credentials is
    /// `item.authHeaders`. A fix that only passes headers into the resolve call
    /// would leave this branch unauthenticated — and it is the branch most
    /// likely to be replaying a protected feed on a flaky connection.
    @MainActor
    func test_playEpisode_rehydratesAuthHeader_whenOffline() async {
        let audioManager = AudioManager()
        audioManager.networkMonitor = MockNetworkMonitor(isConnected: false)
        let feed = Self.protectedFeed
        let header = Self.storedHeader
        audioManager.authHeaderResolver = { url in url == feed ? header : nil }
        let delivered = captureDeliveredItem(from: audioManager)

        let item = restoredItem(id: "ep-offline")
        XCTAssertNil(item.authHeaders, "Precondition: a restored item carries no auth headers")

        await audioManager.playEpisode(item)

        // Consumer-side: the item the AVURLAsset options are built FROM. What is
        // checked is the attachment, not the options themselves — those are
        // unreadable, and a mutation nulling them survives (see class doc).
        XCTAssertEqual(
            delivered()?.authHeaders?["Authorization"], header,
            "Offline, a protected-feed episode rebuilt from the queue streams without an Authorization header: playEpisode skips URL resolution and builds the AVURLAsset straight from item.authHeaders, which restore left nil"
        )
        // Mirror: what embedded chapter extraction reads, via currentItem.
        XCTAssertEqual(
            audioManager.currentItem?.authHeaders?["Authorization"], header,
            "currentItem must carry the same header — non-playback readers (embedded chapter extraction) read it from there, not from the item handed to the player"
        )

        audioManager.stop()
    }

    // MARK: - Streaming branch

    /// Online, the header has to be on the item before the URL resolve (which
    /// forwards it on the HEAD request) and before the `AVURLAsset` options.
    /// The feed and the audio are both on a closed loopback port: the audio is
    /// on the feed's own host, so playback takes the login path with no
    /// unauthenticated probe, and
    /// the resolve fails fast and falls back to the original URL — no real
    /// network, no timeout. The injected probe fails the test if it is reached.
    @MainActor
    func test_playEpisode_rehydratesAuthHeader_whenStreamingOnline() async {
        let audioManager = AudioManager()
        audioManager.networkMonitor = MockNetworkMonitor(isConnected: true)
        let feed = "http://127.0.0.1:1/feed.xml"
        let header = Self.storedHeader
        audioManager.authHeaderResolver = { url in url == feed ? header : nil }
        audioManager.loginProbe = { _ in
            XCTFail("The audio is on the feed's own host: the unauthenticated login probe must not run")
            return .unknown
        }
        let delivered = captureDeliveredItem(from: audioManager)

        let item = restoredItem(id: "ep-online", feed: feed, audioUrl: "http://127.0.0.1:1/ep-online.mp3")
        XCTAssertNil(item.authHeaders, "Precondition: a restored item carries no auth headers")

        await audioManager.playEpisode(item)

        // Consumer-side: the item resolveUrl(headers:) and the AVURLAsset
        // options are both built FROM. Neither argument is itself observable —
        // mutations nulling either one survive this class (see class doc).
        XCTAssertEqual(
            delivered()?.authHeaders?["Authorization"], header,
            "Streaming a protected-feed episode rebuilt from the queue sends no Authorization header: both the URL resolve and the AVURLAsset options read item.authHeaders, which restore left nil"
        )
        XCTAssertEqual(
            audioManager.currentItem?.authHeaders?["Authorization"], header,
            "currentItem must carry the same header — non-playback readers (embedded chapter extraction) read it from there"
        )

        audioManager.stop()
    }

    // MARK: - Fast path

    /// The enqueue-time snapshot stays the fast path: when the item already
    /// carries headers, the live lookup must not run at all. This pins the
    /// ordering so a future refactor can't make every play hit the Keychain.
    @MainActor
    func test_playEpisode_prefersEnqueueTimeHeaders_andSkipsLiveLookup() async {
        let audioManager = AudioManager()
        audioManager.networkMonitor = MockNetworkMonitor(isConnected: false)

        let lookedUpFeeds = AuthLookupRecorder()
        audioManager.authHeaderResolver = { url in
            await lookedUpFeeds.record(url)
            return "Basic c2hvdWxkLW5vdC1iZS11c2Vk"
        }

        let delivered = captureDeliveredItem(from: audioManager)

        var item = restoredItem(id: "ep-snapshot")
        item.authHeaders = ["Authorization": "Basic ZW5xdWV1ZS10aW1l"]

        await audioManager.playEpisode(item)

        let recordedFeeds = await lookedUpFeeds.feeds
        XCTAssertEqual(recordedFeeds, [],
                       "The live lookup must not run when the item already carries enqueue-time headers")
        XCTAssertEqual(delivered()?.authHeaders?["Authorization"], "Basic ZW5xdWV1ZS10aW1l",
                       "The enqueue-time snapshot must reach the consumers untouched")

        audioManager.stop()
    }

    /// A downloaded episode plays from disk, and the `AVURLAsset` for a local
    /// file is built with `options: nil` (the `!isLocalFile` gate), so a
    /// credential resolved for it is provably discarded. The live lookup must
    /// therefore sit behind the local-file decision, not in front of it —
    /// otherwise every play of a downloaded episode, including every offline
    /// play and every auto-advance through a downloaded queue, pays for a
    /// Keychain query whose result is thrown away.
    ///
    /// Note this is a different branch from `…whenOffline`: offline-with-no-
    /// download still streams (and still needs the header); this one never
    /// touches the network at all.
    @MainActor
    func test_playEpisode_skipsLiveLookup_whenPlayingFromDisk() async {
        let audioManager = AudioManager()
        audioManager.networkMonitor = MockNetworkMonitor(isConnected: false)

        let lookedUpFeeds = AuthLookupRecorder()
        audioManager.authHeaderResolver = { url in
            await lookedUpFeeds.record(url)
            return Self.storedHeader
        }

        let localFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("t21_local_\(UUID().uuidString).mp3")
        FileManager.default.createFile(atPath: localFile.path, contents: Data([0x00]))
        defer { try? FileManager.default.removeItem(at: localFile) }

        var item = restoredItem(id: "ep-downloaded")
        item.localFileUrl = localFile

        await audioManager.playEpisode(item)

        XCTAssertEqual(audioManager.currentItem?.localFileUrl, localFile,
                       "Precondition: the episode must have played from disk")
        let recordedFeeds = await lookedUpFeeds.feeds
        XCTAssertEqual(recordedFeeds, [],
                       "A downloaded episode never sends an Authorization header anywhere — its asset is built with options: nil — so the Keychain must not be consulted on that path")

        audioManager.stop()
    }

    // MARK: - Unprotected feeds

    /// EDGE: an unprotected feed has no stored credentials, so the lookup
    /// returns nil. `authHeaders` must stay nil rather than becoming an empty
    /// dictionary.
    ///
    /// *Why that matters* (the motivation, not what is verified here):
    /// `AVURLAsset`'s options are gated on `authHeaders != nil`, so `[:]` would
    /// flip that gate on for every ordinary episode. This test checks the
    /// **item** keeps nil headers; it does **not** observe the gate — see the
    /// class doc's non-coverage note.
    @MainActor
    func test_playEpisode_leavesAuthHeadersNil_whenFeedHasNoStoredCredentials() async {
        let audioManager = AudioManager()
        audioManager.networkMonitor = MockNetworkMonitor(isConnected: false)
        audioManager.authHeaderResolver = { _ in nil }
        let delivered = captureDeliveredItem(from: audioManager)

        let item = restoredItem(id: "ep-open", feed: "https://open.example.com/feed.xml")

        await audioManager.playEpisode(item)

        // Both preconditions exist because the assertions below are nil checks,
        // and `x?.field` is nil whenever `x` is: without these, a regression that
        // made playEpisode bail out early would leave this test green.
        XCTAssertNotNil(delivered(),
                        "Precondition: the episode must have reached the player, or the nil assertion below is vacuous")
        XCTAssertNotNil(audioManager.currentItem,
                        "Precondition: the episode must have been loaded, or the nil assertion below is vacuous")
        // Consumer-side: this is the item the AVURLAsset gate read.
        XCTAssertNil(delivered()?.authHeaders,
                     "An unprotected feed must keep nil authHeaders on the consumed item, not an empty dictionary: AVURLAsset's options are gated on `authHeaders != nil`, so `[:]` would flip that gate on for every ordinary episode")
        XCTAssertNil(audioManager.currentItem?.authHeaders,
                     "The mirror must stay nil too — an empty dictionary there would feed embedded chapter extraction an empty header set")

        audioManager.stop()
    }
    // A late lookup must not write its secret into a paused, replaced or cancelled load.
    @MainActor
    func test_lateCredentialLookupCannotMutateSupersededLoad() async {
        for action in ["pause", "stop", "replace", "cancel"] {
            let manager = AudioManager()
            manager.networkMonitor = MockNetworkMonitor(isConnected: false)
            let started = expectation(description: "lookup started \(action)")
            let gate = AuthLookupGate(started: [started])
            manager.authHeaderResolver = { _ in await gate.read() }
            var assets: [URL] = []
            manager.assetFactory = { url, _ in
                assets.append(url)
                return AVURLAsset(url: url)
            }
            let first = restoredItem(id: "old-\(action)")
            let task = Task { await manager.playEpisode(first) }
            await fulfillment(of: [started], timeout: 3)
            switch action {
            case "pause": manager.pause()
            case "stop": manager.stop()
            case "replace":
                var next = restoredItem(id: "new")
                next.authHeaders = ["Authorization": "Basic bmV3"]
                await manager.playEpisode(next)
            default: task.cancel()
            }
            await gate.releaseAll(with: "Basic b2xk")
            await task.value
            XCTAssertFalse(assets.contains { $0.absoluteString == first.audioUrl }, "Old lookup created an asset after \(action)")
            XCTAssertNotEqual(manager.currentItem?.authHeaders?["Authorization"], "Basic b2xk", "Old lookup changed current headers after \(action)")
            if action == "replace" { XCTAssertEqual(manager.currentItem?.authHeaders?["Authorization"], "Basic bmV3") }
            manager.stop()
        }
    }

    @MainActor
    func test_credentialChangeDuringLookupRetriesAndUsesFreshHeader() async {
        let manager = AudioManager()
        manager.networkMonitor = MockNetworkMonitor(isConnected: false)
        let first = expectation(description: "first lookup")
        let retry = expectation(description: "fresh lookup")
        let gate = AuthLookupGate(started: [first, retry])
        manager.authHeaderResolver = { _ in await gate.read() }
        var captured: [String: String]?
        manager.assetFactory = { url, headers in captured = headers; return AVURLAsset(url: url) }
        let task = Task { await manager.playEpisode(self.restoredItem(id: "revision")) }
        await fulfillment(of: [first], timeout: 3)
        NotificationCenter.default.post(name: KeychainHelper.feedCredentialsDidChange, object: Self.protectedFeed)
        await gate.releaseNext(with: "Basic b2xk")
        await fulfillment(of: [retry], timeout: 3)
        await gate.releaseAll(with: "Basic bmV3")
        await task.value
        XCTAssertEqual(captured?["Authorization"], "Basic bmV3")
        XCTAssertEqual(manager.currentItem?.authHeaders?["Authorization"], "Basic bmV3")
        manager.stop()
    }

    @MainActor
    func test_secondCredentialChangeStopsWithoutInstallingStaleSecret() async {
        let manager = AudioManager()
        manager.networkMonitor = MockNetworkMonitor(isConnected: false)
        let first = expectation(description: "first lookup")
        let retry = expectation(description: "retry lookup")
        let gate = AuthLookupGate(started: [first, retry])
        manager.authHeaderResolver = { _ in await gate.read() }
        var assets = 0
        manager.assetFactory = { url, _ in assets += 1; return AVURLAsset(url: url) }
        let task = Task { await manager.playEpisode(self.restoredItem(id: "two-revisions")) }
        await fulfillment(of: [first], timeout: 3)
        NotificationCenter.default.post(name: KeychainHelper.feedCredentialsDidChange, object: Self.protectedFeed)
        await gate.releaseNext(with: "Basic b2xk")
        await fulfillment(of: [retry], timeout: 3)
        NotificationCenter.default.post(name: KeychainHelper.feedCredentialsDidChange, object: Self.protectedFeed)
        await gate.releaseAll(with: "Basic c3RhbGU=")
        await task.value
        let calls = await gate.calls
        XCTAssertEqual(calls, 2, "A changing credential must be retried only once")
        XCTAssertEqual(assets, 0)
        XCTAssertNil(manager.currentItem?.authHeaders)
        XCTAssertNotNil(manager.errorMessage, "The failed offline load should surface the recoverable playback error")
        manager.stop()
    }

    @MainActor
    func test_blockedSynchronousLookupKeepsMainActorResponsive() async {
        let entered = expectation(description: "synchronous lookup entered")
        let mainAction = expectation(description: "main actor action while lookup is blocked")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }

        let task = Task {
            await KeychainHelper.resolvePlaybackAuthHeader(forPodcastUrl: Self.protectedFeed) { _ in
                entered.fulfill()
                return release.wait(timeout: .now() + 5) == .success ? "worker-result" : "timed-out"
            }
        }
        await fulfillment(of: [entered], timeout: 3)
        Task { @MainActor in mainAction.fulfill() }
        await fulfillment(of: [mainAction], timeout: 3)
        release.signal()
        let result = await task.value
        XCTAssertEqual(result, "worker-result")
    }

    @MainActor
    func test_liveAdapterRunsSynchronousLookupOffMainThread() async {
        let result = await KeychainHelper.resolvePlaybackAuthHeader(forPodcastUrl: Self.protectedFeed) { _ in
            Thread.isMainThread ? "main" : "worker"
        }
        XCTAssertEqual(result, "worker")
    }

    @MainActor
    func test_repeatedCredentialChangesRemovePreviousPlayerItemBeforeRecovery() async {
        let manager = AudioManager()
        manager.networkMonitor = MockNetworkMonitor(isConnected: false)
        var previous = restoredItem(id: "previous")
        previous.authHeaders = ["Authorization": "Basic cHJldg=="]
        await manager.playEpisode(previous)
        XCTAssertNotNil(manager.testablePlayerItemUrl, "Previous episode must be loaded")
        let first = expectation(description: "first credential read")
        let retry = expectation(description: "retry credential read")
        let gate = AuthLookupGate(started: [first, retry])
        manager.authHeaderResolver = { _ in await gate.read() }
        let next = restoredItem(id: "next")
        let task = Task { await manager.playEpisode(next) }
        await fulfillment(of: [first], timeout: 3)
        NotificationCenter.default.post(name: KeychainHelper.feedCredentialsDidChange, object: Self.protectedFeed)
        await gate.releaseNext(with: "Basic b2xk")
        await fulfillment(of: [retry], timeout: 3)
        NotificationCenter.default.post(name: KeychainHelper.feedCredentialsDidChange, object: Self.protectedFeed)
        await gate.releaseAll(with: "Basic c3RhbGU=")
        await task.value
        XCTAssertEqual(manager.currentItem?.id, next.id)
        XCTAssertNil(manager.testablePlayerItemUrl, "Recovery must unload the old episode before showing the new selection")
        XCTAssertNotNil(manager.errorMessage, "Offline recovery must remain visible")
        manager.stop()
    }

    @MainActor
    func test_backgroundCredentialWriteInvalidatesReadBeforeNotificationDelivery() async {
        let manager = AudioManager()
        manager.networkMonitor = MockNetworkMonitor(isConnected: false)
        let first = expectation(description: "first credential read")
        let retry = expectation(description: "fresh credential read")
        let mutationFinished = expectation(description: "mutation finished before notification")
        let notificationRelease = DispatchSemaphore(value: 0)
        let gate = AuthLookupGate(started: [first, retry])
        manager.authHeaderResolver = { _ in await gate.read() }
        var headers: [String: String]?
        manager.assetFactory = { url, value in headers = value; return AVURLAsset(url: url) }
        let item = restoredItem(id: "concurrent-write")
        let load = Task { await manager.playEpisode(item) }
        await fulfillment(of: [first], timeout: 3)
        let feed = Self.protectedFeed
        let writer = Task.detached {
            KeychainHelper.withFeedCredentialMutation(forPodcastUrl: feed, beforeNotification: {
                mutationFinished.fulfill()
                notificationRelease.wait()
            }, operation: {})
        }
        await fulfillment(of: [mutationFinished], timeout: 3)
        await gate.releaseNext(with: "Basic b2xk")
        await fulfillment(of: [retry], timeout: 3)
        await gate.releaseAll(with: "Basic bmV3")
        await load.value
        XCTAssertEqual(headers?["Authorization"], "Basic bmV3", "Completed writes must invalidate reads before main-queue notification delivery")
        notificationRelease.signal()
        await writer.value
        manager.stop()
    }


}


private actor AuthLookupRecorder {
    private(set) var feeds: [String] = []
    func record(_ feed: String) { feeds.append(feed) }
}

private actor AuthLookupGate {
    private(set) var calls = 0
    private var started: [XCTestExpectation]
    private var waiting: [CheckedContinuation<String?, Never>] = []
    private var releasedResult: String?
    private var released = false
    init(started: [XCTestExpectation]) { self.started = started }
    func read() async -> String? {
        calls += 1
        if !started.isEmpty { started.removeFirst().fulfill() }
        if released { return releasedResult }
        return await withCheckedContinuation { waiting.append($0) }
    }
    func releaseNext(with result: String?) {
        guard !waiting.isEmpty else { return }
        waiting.removeFirst().resume(returning: result)
    }
    func releaseAll(with result: String?) {
        released = true
        releasedResult = result
        let pending = waiting
        waiting.removeAll()
        for continuation in pending { continuation.resume(returning: result) }
    }
}
