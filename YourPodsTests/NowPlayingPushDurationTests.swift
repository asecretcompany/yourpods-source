import XCTest
import SwiftData
import AVFoundation
@testable import YourPods

/// Regression for "paused mid-episode marked played after sync" (source side).
///
/// `PlayerManager` pushes a `durationSec` to the Pro server on pause/background/progress.
/// It historically used `item.durationSeconds ?? currentDuration` — preferring the FROZEN
/// `QueueItem.durationSeconds` (a stale snapshot of the feed length) over the live asset
/// duration. When the frozen value is short, the server stores it and echoes it back as
/// `action.total`, which the pull-side completion inference can use to false-complete a
/// mid-episode position. The push must report the LARGER of the live and frozen durations
/// so the server never stores a duration shorter than the real audio.
@MainActor
final class NowPlayingPushDurationTests: XCTestCase {

    func test_authoritativePushDuration_prefersLargerValidDuration() {
        // Frozen short (stale feed), live long (real audio) → the live length wins.
        XCTAssertEqual(
            PlayerManager.authoritativePushDuration(frozenSeconds: 1560, liveSeconds: 2421), 2421,
            "A short frozen QueueItem duration must not be pushed over the longer live duration"
        )
        // Frozen long, live short (rare) → the larger is the safe push (avoids false-complete).
        XCTAssertEqual(
            PlayerManager.authoritativePushDuration(frozenSeconds: 2421, liveSeconds: 1560), 2421
        )
        // No frozen value, live valid → push the live duration.
        XCTAssertEqual(
            PlayerManager.authoritativePushDuration(frozenSeconds: nil, liveSeconds: 2421), 2421
        )
    }

    func test_authoritativePushDuration_ignoresNonFiniteAndZeroLive() {
        // Live not loaded (0) → fall back to the frozen value.
        XCTAssertEqual(
            PlayerManager.authoritativePushDuration(frozenSeconds: 1560, liveSeconds: 0), 1560
        )
        // Unloaded AVPlayer reports NaN — must be ignored (no Int(NaN) trap), fall back to frozen.
        XCTAssertEqual(
            PlayerManager.authoritativePushDuration(frozenSeconds: 1560, liveSeconds: .nan), 1560
        )
        // Indefinite/live stream reports +inf — ignored, fall back to frozen.
        XCTAssertEqual(
            PlayerManager.authoritativePushDuration(frozenSeconds: 1560, liveSeconds: .infinity), 1560
        )
    }

    func test_authoritativePushDuration_nilWhenNoUsableDuration() {
        XCTAssertNil(PlayerManager.authoritativePushDuration(frozenSeconds: nil, liveSeconds: 0))
        XCTAssertNil(PlayerManager.authoritativePushDuration(frozenSeconds: nil, liveSeconds: .nan))
    }
}

/// The other half of the `Int(NaN)` story: where the NaN comes from.
///
/// `AudioManager.currentDuration` is fed by the item `\.duration` KVO. Its guard
/// was `!= .indefinite`, which an **invalid** `CMTime` (a failed load) passes —
/// publishing NaN into a value four push sites convert to `Int`.
@MainActor
final class PublishableDurationGuardTests: XCTestCase {

    func test_isPublishableDuration_rejectsEveryNonFiniteForm() {
        let rejected: [(CMTime, String)] = [
            (.invalid, "an invalid CMTime — what a failed load reports — is the case "
                + "the old `!= .indefinite` guard let through"),
            (.indefinite, "a live/indefinite stream has no duration to publish"),
            (.positiveInfinity, "an infinite duration is not a length"),
            (.negativeInfinity, "…nor is a negative infinite one"),
        ]
        for (time, why) in rejected {
            XCTAssertFalse(AudioManager.isPublishableDuration(time), why)
        }
    }

    func test_isPublishableDuration_acceptsARealAssetLength() {
        XCTAssertTrue(AudioManager.isPublishableDuration(
            CMTime(seconds: 2421, preferredTimescale: 600)
        ))
        XCTAssertTrue(AudioManager.isPublishableDuration(.zero),
                      "zero is finite and valid — the emptiness check belongs to the "
                      + "consumers, not to this guard")
    }
}

// MARK: - Call-site pins

/// The helper above is a pure function, and testing it alone is what let the
/// shipped bug stay green: `authoritativePushDuration` was wired into only two of
/// the six push sites, and reverting any *call site* left the whole suite passing.
/// These rows drive the real push paths and assert on the duration that actually
/// leaves the device, so a call site that goes back to
/// `item.durationSeconds ?? Int(currentDuration)` fails here.
///
/// The fixture everywhere: a FROZEN feed duration of 1560s (26 min — the stale
/// `<itunes:duration>` snapshot) against a LIVE asset duration of 2421s (40 min —
/// the real audio). Pushing 1560 is what lets the server's `position >= duration`
/// inference false-complete a listener paused at 30 minutes.
@MainActor
final class NowPlayingPushDurationCallSiteTests: XCTestCase {

    /// Feed's `<itunes:duration>`, frozen into `QueueItem.durationSeconds` at enqueue.
    private static let frozenDuration = 1560
    /// The real asset length AVPlayer reports once loaded.
    private static let liveDuration: TimeInterval = 2421

    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcastManager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!
    private let testProfileId = "test-profile-push-duration"

    private static let defaultsKeys = [
        "activeProfileId", "serverProfiles", "episodeActionMap",
        "savedQueue", "savedCurrentItem", "savedCurrentPosition", "savedPlaybackEventTime",
        "syncInterval",
    ]

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        audioManager = AudioManager()
        playerManager = PlayerManager(audioManager: audioManager)
        podcastManager = PodcastManager(modelContext: context)
        settingsManager = SettingsManager()
        downloadManager = DownloadManager()
        playerManager.podcastManager = podcastManager
        playerManager.settingsManager = settingsManager
        podcastManager.downloadManager = downloadManager
        activateYourPodsTestProfile(id: testProfileId, on: podcastManager)   // completions queue only for a YourPods profile (audit 05.15)
        podcastManager.settingsManager = settingsManager
    }

    override func tearDown() async throws {
        audioManager?.stop()
        clearTestDefaults()
        // The completion outbox persists to a real profile-scoped file on enqueue;
        // left behind it leaks into every later run's outbox.
        try? FileManager.default.removeItem(
            at: EpisodeActionSyncService.completionOutboxFileURL(forProfile: testProfileId))
        downloadManager = nil
        settingsManager = nil
        playerManager = nil
        audioManager = nil
        podcastManager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        for key in Self.defaultsKeys { UserDefaults.standard.removeObject(forKey: key) }
    }

    // MARK: - Fixture

    private func makeItem(id: String) -> QueueItem {
        QueueItem(
            id: id,
            title: "Episode \(id)",
            podcastTitle: "Test Pod",
            audioUrl: "https://example.com/\(id).mp3",
            artworkUrl: nil,
            durationSeconds: Self.frozenDuration,
            positionSeconds: 1800,
            podcastUrl: "https://example.com/feed.xml",
            pubDate: nil
        )
    }

    /// Load the fixture as the current episode with the live duration the asset
    /// reports — the state every push site reads.
    @discardableResult
    private func loadCurrentEpisode(id: String) -> QueueItem {
        let item = makeItem(id: id)
        audioManager.currentItem = item
        audioManager.currentPosition = 1800
        audioManager.currentDuration = Self.liveDuration
        return item
    }

    private func pushedTotal(for guid: String) -> Int? {
        podcastManager.getLatestAction(for: guid)?.total
    }

    private func pollUntil(timeout: TimeInterval = 4.0, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { await Task.yield() }
        return condition()
    }

    /// Same, for a condition that has to read an actor (the sync-client spy).
    private func pollUntilAsync(
        timeout: TimeInterval = 4.0,
        _ condition: () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while await !condition() && Date() < deadline { await Task.yield() }
        return await condition()
    }

    // MARK: - Site 1: syncProgress() — the highest-frequency push

    /// Fires every 10–60s for the whole episode, so it is the site that writes the
    /// server's stored duration in practice.
    func test_syncProgress_pushesTheLiveDuration_notTheShortFrozenOne() async {
        let item = loadCurrentEpisode(id: "sync-progress")
        // The listener touches it at this position: a progress row publishes only a position
        // observed this launch, never one merely restored into the mini player.
        audioManager.seek(to: 1800)

        playerManager.syncProgress()

        let landed = await pollUntil { self.pushedTotal(for: item.id) != nil }
        XCTAssertTrue(landed, "syncProgress should have queued an episode action")
        XCTAssertEqual(pushedTotal(for: item.id), Int(Self.liveDuration),
                       "syncProgress must push the authoritative (larger) duration — a short "
                       + "frozen value here is what false-completes a paused mid-episode")
    }

    // MARK: - Site 2: forceSyncProgress() — the background/pause flush

    func test_forceSyncProgress_pushesTheLiveDuration_notTheShortFrozenOne() {
        let item = loadCurrentEpisode(id: "force-sync-progress")
        // The listener touches it at this position: a progress row publishes only a position
        // observed this launch, never one merely restored into the mini player.
        audioManager.seek(to: 1800)

        playerManager.forceSyncProgress()

        XCTAssertEqual(pushedTotal(for: item.id), Int(Self.liveDuration),
                       "the background flush must carry the authoritative duration")
    }

    // MARK: - Site 3: seekAndSync() — the debounced scrub push

    func test_seekAndSync_pushesTheLiveDuration_notTheShortFrozenOne() async {
        let item = loadCurrentEpisode(id: "seek-and-sync")

        playerManager.seekAndSync(to: 1900)

        // The push is debounced 1.5s inside production; poll rather than sleep.
        let landed = await pollUntil(timeout: 6.0) { self.pushedTotal(for: item.id) != nil }
        XCTAssertTrue(landed, "the debounced seek sync should have queued an episode action")
        XCTAssertEqual(pushedTotal(for: item.id), Int(Self.liveDuration),
                       "a scrub must not overwrite the server duration with the frozen value")
    }

    // MARK: - Site 4: handleEpisodeCompleted() — and its Int(NaN) trap

    func test_episodeCompletion_pushesTheLiveDuration_notTheShortFrozenOne() async {
        let item = loadCurrentEpisode(id: "episode-completed")

        audioManager.onEpisodeCompleted?(item)

        let landed = await pollUntil { self.pushedTotal(for: item.id) != nil }
        XCTAssertTrue(landed, "completion should have queued an episode action")
        XCTAssertEqual(pushedTotal(for: item.id), Int(Self.liveDuration),
                       "the completion action's total must be the authoritative duration")
        XCTAssertEqual(podcastManager.getLatestAction(for: item.id)?.position, Int(Self.liveDuration),
                       "a completion reports position == total")
    }

    /// A finished episode fires **two** pushes, and they must agree. The gPodder-style
    /// `EpisodeAction` above is one; the other is the durable Pro completion
    /// (`syncCompletedEpisodeToProServer` → `PendingCompletion` → `drainCompletionOutbox`
    /// → `POST /playback` with `positionSec: durationSec ?? 0, durationSec:`). That row
    /// is the one the web player and every other device read, so a short frozen value
    /// there is the same false-completion bug wearing a different hat — and having only
    /// one of the two routed through the helper is *worse* than having neither: the two
    /// rows for one episode then disagree about how long it is.
    func test_episodeCompletion_proCompletionRow_carriesTheLiveDuration_notTheShortFrozenOne() async {
        let spy = PlaybackSyncSpy()
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let item = loadCurrentEpisode(id: "completion-outbox")

        audioManager.onEpisodeCompleted?(item)

        let pending = podcastManager.episodeActionSync.completionOutbox[item.id]
        XCTAssertNotNil(pending, "completion must enqueue a durable Pro completion push")
        XCTAssertEqual(pending?.durationSec, Self.liveDuration,
                       "the Pro completion row must carry the authoritative duration — "
                       + "the drain sends `positionSec: durationSec ?? 0, durationSec:`, so a "
                       + "short frozen value here is what the web player reads back")
    }

    /// The two completion pushes must not diverge. Pinned as its own row because the
    /// divergence is invisible from either side alone.
    func test_episodeCompletion_bothPushesAgreeOnTheDuration() async {
        let spy = PlaybackSyncSpy()
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let item = loadCurrentEpisode(id: "completion-agreement")

        audioManager.onEpisodeCompleted?(item)

        let landed = await pollUntil { self.pushedTotal(for: item.id) != nil }
        XCTAssertTrue(landed, "completion should have queued an episode action")
        let actionTotal = pushedTotal(for: item.id).map(Double.init)
        let completionDuration = podcastManager.episodeActionSync.completionOutbox[item.id]?.durationSec
        XCTAssertEqual(actionTotal, completionDuration,
                       "one finished episode, two pushes — they must report the same length")
    }

    /// `Int(NaN)` traps. An unloaded/indefinite AVPlayer item reports a NaN duration,
    /// and the completion path used `Int(audioManager.currentDuration)` unguarded —
    /// a crash during background playback, where the app is invisible.
    func test_episodeCompletion_doesNotTrap_whenLiveDurationIsNaN() async {
        var item = makeItem(id: "episode-completed-nan")
        item = QueueItem(
            id: item.id, title: item.title, podcastTitle: item.podcastTitle,
            audioUrl: item.audioUrl, artworkUrl: nil,
            durationSeconds: nil, positionSeconds: 1800,
            podcastUrl: item.podcastUrl, pubDate: nil
        )
        audioManager.currentItem = item
        audioManager.currentDuration = .nan

        // Would trap on `Int(NaN)` before the fix.
        audioManager.onEpisodeCompleted?(item)

        let landed = await pollUntil { self.podcastManager.getLatestAction(for: item.id) != nil }
        XCTAssertTrue(landed, "completion should still record an action")
        XCTAssertNil(pushedTotal(for: item.id),
                     "with no usable duration on either side, the push must omit `total` "
                     + "rather than invent 0 (which reads as 'restart from the beginning')")
        // `total` is optional in the gpodder.net API; `position` is documented as
        // REQUIRED for a `play` action, and `EpisodeAction.toUploadJSON` drops a nil
        // one (`if let position`). A play row with no position risks being rejected
        // or, on the Pro side, decoded as 0 — the "restart from the beginning"
        // reading nil was chosen to avoid in the first place.
        XCTAssertEqual(podcastManager.getLatestAction(for: item.id)?.position, 1800,
                       "`position` must stay present and truthful when no duration is "
                       + "usable — it falls back to how far the listener actually got, "
                       + "never to nil and never to 0")
    }

    /// The two completion pushes must agree on the **position**, not only on the
    /// length — and the only state where they can disagree is the one above: no
    /// `<itunes:duration>` and an asset whose duration never loaded.
    ///
    /// The `EpisodeAction` reports where the listener actually got to (1800). The
    /// `/playback` row derived its position from the duration alone
    /// (`positionSec: durationSec ?? 0`), so with no usable duration it went out as
    /// `0` — "restart from the beginning", on the one wire the web player and every
    /// other device read back. That is the exact reading the position fallback was
    /// added to prevent, on the exact wire the duration fix was added to protect.
    func test_episodeCompletion_bothPushesAgreeOnThePosition_whenNoDurationIsUsable() async {
        let spy = PlaybackSyncSpy()
        playerManager.setSyncClient(spy, deviceId: "test-device")
        var item = makeItem(id: "completion-position-agreement")
        item = QueueItem(
            id: item.id, title: item.title, podcastTitle: item.podcastTitle,
            audioUrl: item.audioUrl, artworkUrl: nil,
            durationSeconds: nil, positionSeconds: 1800,
            podcastUrl: item.podcastUrl, pubDate: nil
        )
        audioManager.currentItem = item
        audioManager.currentDuration = .nan

        audioManager.onEpisodeCompleted?(item)

        let landed = await pollUntil { self.podcastManager.getLatestAction(for: item.id) != nil }
        XCTAssertTrue(landed, "completion should have queued an episode action")
        let actionPosition = podcastManager.getLatestAction(for: item.id)?.position
        XCTAssertEqual(actionPosition, 1800,
                       "precondition: the gPodder action reports how far the listener got")

        // The durable Pro completion reaches the wire through the outbox drain.
        await podcastManager.drainCompletionOutbox(using: spy, baselines: nil)
        let calls = await spy.playbackSyncCalls
        let completedCall = calls.first { $0.completed == true }
        XCTAssertNotNil(completedCall, "the completion must reach POST /playback")
        XCTAssertEqual(completedCall?.positionSec, actionPosition.map(Double.init),
                       "one finished episode, two pushes — they must report the same "
                       + "position. 0 on the /playback row reads as 'restart from the "
                       + "beginning' on every other device")
    }

    // MARK: - Site 5: syncNowPlayingToProServer()

    func test_nowPlayingPush_carriesTheLiveDuration_notTheShortFrozenOne() async {
        let spy = PlaybackSyncSpy()
        playerManager.setSyncClient(spy, deviceId: "test-device")
        loadCurrentEpisode(id: "now-playing")

        playerManager.syncNowPlayingToProServer(nowPlaying: true)

        let landed = await pollUntilAsync { await !spy.playbackSyncCalls.isEmpty }
        XCTAssertTrue(landed, "the now-playing push should have reached the client")
        let calls = await spy.playbackSyncCalls
        XCTAssertEqual(calls.last?.durationSec, Self.liveDuration,
                       "the now-playing push must carry the authoritative duration")
    }

    // MARK: - Site 6: the clearingPrevious overload

    /// The previous episode's duration must come from that episode's own frozen
    /// value — **never** from `audioManager.currentDuration`, which by the time
    /// `onItemChanged` fires has already been re-seeded to the *new* episode's
    /// length (`playEpisode` sets it before calling the callback). This row is the
    /// guard against "fixing" this site by routing the live duration in.
    func test_clearingPreviousPush_usesThePreviousEpisodesOwnDuration_notTheNewOnesLiveDuration() async {
        let spy = PlaybackSyncSpy()
        playerManager.setSyncClient(spy, deviceId: "test-device")

        let previous = makeItem(id: "previous-episode")
        let next = makeItem(id: "next-episode")

        // Production sequencing, and it matters: `onItemWillChange` fires while the
        // OUTGOING episode is still `currentItem` — that is the whole reason the callback
        // exists — and `trackPreviousItem` reads the item from there so the tracked copy
        // carries the position it was actually left at.
        audioManager.currentItem = previous
        playerManager.trackPreviousItem(previous)

        // Only now does the new episode load, bringing its own live duration with it.
        // That is the state at callback time, and the value the clearing push must not use.
        audioManager.currentItem = next
        audioManager.currentDuration = Self.liveDuration

        audioManager.onItemChanged?(next)

        let landed = await pollUntilAsync {
            await spy.playbackSyncCalls.contains { $0.episodeGuid == previous.id }
        }
        XCTAssertTrue(landed, "the previous episode's clearing push should have reached the client")
        let calls = await spy.playbackSyncCalls
        let clearCall = calls.first { $0.episodeGuid == previous.id }
        XCTAssertNotNil(clearCall, "switching episodes must clear the previous nowPlaying")
        XCTAssertEqual(clearCall?.durationSec, Double(Self.frozenDuration),
                       "the previous episode's push must report ITS duration — "
                       + "`currentDuration` now belongs to the newly-loaded episode")
    }

    /// Per the sync contract, `clientUpdatedAt` on the clearing push must be the
    /// instant the previous episode's position was OBSERVED — `trackPreviousItem`,
    /// which runs from `onItemWillChange` while the outgoing episode is still
    /// `currentItem` — never a fresh `Date()` read when the push's `Task` body
    /// executes. That `Task` runs *after* `onItemChanged`, which in production fires
    /// only once `playEpisode`'s async load of the INCOMING episode (URL redirect
    /// resolution + asset load + `await player.seek`) has completed. A `Date()`
    /// there reports the outgoing episode's playhead as observed seconds-to-minutes
    /// after it actually was, and under the server's event-time merge that inflated
    /// stamp can beat a genuinely newer position another device wrote for that same
    /// episode.
    ///
    /// Uses a LOCAL `AudioManager`/`PlayerManager` pair with an injected fixed
    /// clock — not the shared `audioManager`/`playerManager` from `setUp()`, whose
    /// clock is a real `Date()` that other tests in this class depend on staying
    /// live. `isPlaying` stays `false` (the default), so
    /// `playbackEventTimeForSync` returns the frozen `playbackEventTime` — stamped
    /// from the injected clock at `init` — rather than `now()`. That frozen value
    /// is decades away from a real `Date()`, which is what makes the assertion
    /// genuinely discriminating: the old `Date()` call site cannot accidentally
    /// match it.
    func test_clearingPreviousPush_carriesTheObservedInstant_notAFreshDateAtPushTime() async {
        let fixedObservationInstant = Date(timeIntervalSince1970: 1_700_000_000)
        let localAudioManager = AudioManager(now: { fixedObservationInstant })
        let localPlayerManager = PlayerManager(audioManager: localAudioManager)
        let spy = PlaybackSyncSpy()
        localPlayerManager.setSyncClient(spy, deviceId: "test-device")

        let previous = makeItem(id: "previous-episode-observed-at")
        let next = makeItem(id: "next-episode-observed-at")

        // The moment the outgoing episode's position becomes true: still `currentItem`,
        // clock frozen at `fixedObservationInstant`.
        localAudioManager.currentItem = previous
        localAudioManager.seek(to: 1800)   // observed this launch, where it already was, at the fixed instant
        localPlayerManager.trackPreviousItem(previous)

        // Simulates `playEpisode`'s async load of the incoming episode, which in
        // production happens between this observation and `onItemChanged` firing —
        // the whole reason reading `Date()` at the push site is wrong.
        localAudioManager.currentItem = next
        localAudioManager.currentDuration = Self.liveDuration

        localAudioManager.onItemChanged?(next)

        let landed = await pollUntilAsync {
            await spy.playbackSyncCalls.contains { $0.episodeGuid == previous.id }
        }
        XCTAssertTrue(landed, "the previous episode's clearing push should have reached the client")
        let calls = await spy.playbackSyncCalls
        let clearCall = calls.first { $0.episodeGuid == previous.id }
        XCTAssertEqual(clearCall?.clientUpdatedAt, fixedObservationInstant,
                       "the clearing push must carry the instant `trackPreviousItem` observed "
                       + "the position, not a fresh Date() evaluated when the push Task runs")
    }
}
