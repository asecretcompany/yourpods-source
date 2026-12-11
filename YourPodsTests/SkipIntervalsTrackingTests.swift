import SwiftData
import XCTest
@testable import YourPods

private let showA = "https://feeds.example.com/skip-a"
private let showB = "https://feeds.example.com/skip-b"

/// The resolved skip distances follow the loaded episode's show, that show's own
/// setting and the global, mid-episode and with no SwiftUI view alive (CarPlay and the lock screen run with the app in the
/// background). A change to the global never replaces a show's own value: the app's old `onChange` pushed the global straight
/// into the remote-command intervals and did exactly that.
///
/// Every wait is on `AudioManager.onSkipIntervalsChanged`, never a sleep. A "stays" assertion rides on a change that does fire
/// (the other direction moving), so it is never a wait for nothing.
@MainActor
final class SkipIntervalsTrackingTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var defaults: UserDefaults!
    private var suiteName: String!
    private static let savedKeys = ["savedQueue", "savedCurrentItem", "savedCurrentPosition"]

    override func setUpWithError() throws {
        try super.setUpWithError()
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = ModelContext(container)
        suiteName = "SkipIntervalsTrackingTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDownWithError() throws {
        for key in Self.savedKeys { UserDefaults.standard.removeObject(forKey: key) }
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        context = nil
        container = nil
        try super.tearDownWithError()
    }

    // MARK: - Harness

    private struct Harness {
        let audio: AudioManager
        let player: PlayerManager
        let podcasts: PodcastManager
        let settings: SettingsManager
    }

    private func makeHarness(globalForward: Int = 30, globalBackward: Int = 15) -> Harness {
        let audio = AudioManager()
        let player = PlayerManager(audioManager: audio)
        let podcasts = PodcastManager(modelContext: context)
        let settings = SettingsManager(defaults: defaults)
        settings.skipForwardSeconds = globalForward
        settings.skipBackwardSeconds = globalBackward
        player.podcastManager = podcasts
        player.settingsManager = settings
        return Harness(audio: audio, player: player, podcasts: podcasts, settings: settings)
    }

    @discardableResult
    private func subscribe(_ harness: Harness, _ url: String, forward: Int? = nil, backward: Int? = nil,
                           outro: Int? = nil) -> Podcast {
        let podcast = Podcast(url: url, title: url)
        // Insert FIRST: before a model has a context, `effectiveSettings` reads as empty settings, so a second write there
        // would replace the first instead of adding to it (two directions set, one kept).
        context.insert(podcast)
        podcast.effectiveSettings.skipForwardSeconds = forward
        podcast.effectiveSettings.skipBackwardSeconds = backward
        podcast.effectiveSettings.skipOutroSeconds = outro
        harness.podcasts.subscriptions.append(podcast)
        return podcast
    }

    private func item(_ podcastUrl: String, id: String = "ep") -> QueueItem {
        QueueItem(id: id, title: "Ep", podcastTitle: "Show", audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil,
                  durationSeconds: 3600, positionSeconds: 0, podcastUrl: podcastUrl, pubDate: nil)
    }

    /// Runs `change`, then waits until the resolved pair is `expected`, by the change callback.
    private func expect(_ expected: SkipIntervals, _ harness: Harness, after change: () -> Void = {},
                        file: StaticString = #filePath, line: UInt = #line) async {
        let reached = expectation(description: "skip intervals reach \(expected)")
        reached.assertForOverFulfill = false
        harness.audio.onSkipIntervalsChanged = { if $0 == expected { reached.fulfill() } }
        change()
        if harness.audio.skipIntervals == expected { reached.fulfill() }
        await fulfillment(of: [reached], timeout: 5)
        harness.audio.onSkipIntervalsChanged = nil
        XCTAssertEqual(harness.audio.skipIntervals, expected, file: file, line: line)
    }

    /// Yields (never sleeps) until `condition` holds or 2,000 yields pass; the assertion after it reports a miss.
    private func poll(_ condition: () -> Bool) async {
        for _ in 0..<2_000 where !condition() { await Task.yield() }
    }

    /// Lets the tracking re-run the setup scheduled happen now (the idiom of `test_aPositionWrite_doesNotReRunTheTracking`).
    /// After it, only the change under test can re-run the tracking. Without it, that pending re-run would read the changed
    /// value even when the tracking never observed it.
    private func settleTheTracking() async {
        await Task { @MainActor in }.value
        await Task { @MainActor in }.value
    }

    // MARK: - Cost: never on a playback tick

    /// The 5 s progress timer rewrites `currentItem` with a new position. The show did not change, so nothing that resolves
    /// the distances may be told (hot-path rule: no UserDefaults reads, no SwiftData scans while audio plays).
    func test_aPositionWrite_doesNotNotify_loadedPodcastUrl_butAShowChangeDoes() async {
        let audio = AudioManager()
        audio.currentItem = item(showA)
        let positionWrite = expectation(description: "a position write notified loadedPodcastUrl")
        positionWrite.isInverted = true
        withObservationTracking { _ = audio.loadedPodcastUrl } onChange: { positionWrite.fulfill() }
        audio.currentItem?.positionSeconds = 120
        audio.currentItem = audio.currentItem
        await fulfillment(of: [positionWrite], timeout: 0.2)

        let showChange = expectation(description: "a show change notified loadedPodcastUrl")
        withObservationTracking { _ = audio.loadedPodcastUrl } onChange: { showChange.fulfill() }
        audio.currentItem = item(showB, id: "ep2")
        await fulfillment(of: [showChange], timeout: 1)
        XCTAssertEqual(audio.loadedPodcastUrl, showB)
    }

    func test_aPositionWrite_doesNotReRunTheTracking() async {
        let harness = makeHarness()
        subscribe(harness, showA, forward: 60)
        await expect(SkipIntervals(forward: 60, backward: 15), harness) { harness.audio.currentItem = item(showA) }
        let runs = harness.player.skipTrackingRuns

        harness.audio.currentItem?.positionSeconds = 300
        await Task { @MainActor in }.value
        await Task { @MainActor in }.value

        XCTAssertEqual(harness.player.skipTrackingRuns, runs, "the progress tick re-ran the skip resolution")
    }

    /// `PlayerManager.init` starts the tracking before the app assigns its managers. That first run must not replace the
    /// distances `AudioManager` seeded from the stored globals with 30/15 (a widget reload and a Watch push at every launch).
    func test_startingWithNoSettingsManager_keepsTheSeededDistances() {
        UserDefaults.standard.set(45, forKey: "skipForwardSeconds")
        UserDefaults.standard.set(10, forKey: "skipBackwardSeconds")
        defer {
            UserDefaults.standard.removeObject(forKey: "skipForwardSeconds")
            UserDefaults.standard.removeObject(forKey: "skipBackwardSeconds")
        }
        let audio = AudioManager()
        let player = PlayerManager(audioManager: audio)

        XCTAssertEqual(audio.skipIntervals, SkipIntervals(forward: 45, backward: 10))
        _ = player
    }

    // MARK: - Tests

    func test_noCurrentItem_usesTheGlobal() async {
        let harness = makeHarness(globalForward: 45, globalBackward: 10)
        await expect(SkipIntervals(forward: 45, backward: 10), harness)
    }

    func test_globalChange_keepsTheShowsOwnValue() async {
        let harness = makeHarness()
        subscribe(harness, showA, forward: 60)
        await expect(SkipIntervals(forward: 60, backward: 15), harness) { harness.audio.currentItem = item(showA) }

        // Both globals move; only the direction the show does not set may follow.
        await expect(SkipIntervals(forward: 60, backward: 12), harness) {
            harness.settings.skipForwardSeconds = 45
            harness.settings.skipBackwardSeconds = 12
        }
    }

    func test_clearingTheOverride_fallsBackToTheCurrentGlobal() async {
        let harness = makeHarness(globalForward: 45)
        let podcast = subscribe(harness, showA, forward: 60)
        await expect(SkipIntervals(forward: 60, backward: 15), harness) { harness.audio.currentItem = item(showA) }

        await expect(SkipIntervals(forward: 45, backward: 15), harness) { podcast.effectiveSettings.skipForwardSeconds = nil }
    }

    func test_editingThePlayingShowsOverride_reResolves() async {
        let harness = makeHarness()
        let podcast = subscribe(harness, showA)
        await expect(SkipIntervals(forward: 30, backward: 15), harness) { harness.audio.currentItem = item(showA) }

        await expect(SkipIntervals(forward: 90, backward: 5), harness) {
            podcast.effectiveSettings.skipForwardSeconds = 90
            podcast.effectiveSettings.skipBackwardSeconds = 5
        }
    }

    func test_currentItemChange_toAnotherShow_reResolves() async {
        let harness = makeHarness(globalForward: 45)
        subscribe(harness, showA, forward: 60, backward: 20)
        subscribe(harness, showB)
        await expect(SkipIntervals(forward: 60, backward: 20), harness) { harness.audio.currentItem = item(showA) }

        await expect(SkipIntervals(forward: 45, backward: 15), harness) { harness.audio.currentItem = item(showB, id: "ep2") }
    }

    /// A Pro pull replaces the podcast's settings wholesale (`PodcastManager`'s per-podcast merge writes `effectiveSettings`).
    func test_aPulledServerValue_forThePlayingShow_reResolves() async {
        let harness = makeHarness()
        let podcast = subscribe(harness, showA)
        await expect(SkipIntervals(forward: 30, backward: 15), harness) { harness.audio.currentItem = item(showA) }

        await expect(SkipIntervals(forward: 75, backward: 15), harness) {
            podcast.effectiveSettings = PodcastSettings.fromServerPayload(["skipForwardSec": .int(75)])
        }
    }

    // MARK: - Skip Outro

    func test_aSkipOutroChange_movesTheLoadedEpisodesOutroMark_whileItPlays_table() async {
        typealias Change = @MainActor (Harness, Podcast) -> Void
        let rows: [(name: String, showOutro: Int?, globalOutro: Int, change: Change)] = [
            ("the show's own outro set mid-episode", nil, 0, { _, p in p.effectiveSettings.skipOutroSeconds = 120 }),
            ("the show's own outro cleared: the current global", 300, 120, { _, p in p.effectiveSettings.skipOutroSeconds = nil }),
            ("the global changed (the stepper or a Pro pull), the show has none", nil, 0, { h, _ in h.settings.skipOutroSeconds = 120 }),
            ("a Pro pull of the playing show's settings", nil, 0,
             { _, p in p.effectiveSettings = PodcastSettings.fromServerPayload(["skipOutroSec": .int(120)]) }),
        ]
        for (index, row) in rows.enumerated() {
            // Each row its own show and a clean saved queue: the harnesses share one store and the standard queue defaults.
            for key in Self.savedKeys { UserDefaults.standard.removeObject(forKey: key) }
            let show = "\(showA)-outro-\(index)"
            let harness = makeHarness()
            harness.settings.skipOutroSeconds = row.globalOutro
            let podcast = subscribe(harness, show, outro: row.showOutro)
            harness.audio.replaceQueue([item(show, id: "ep2")])
            harness.audio.currentItem = item(show)
            harness.audio.skipOutroSeconds = row.showOutro ?? row.globalOutro   // what playEpisode's resolver set at load
            harness.audio.isPlaying = true                                       // it keeps playing: no pause, no resume
            harness.audio.testableSetPlaybackState(position: 3400, duration: 3600)
            await settleTheTracking()
            XCTAssertEqual(harness.audio.skipOutroSeconds, row.showOutro ?? row.globalOutro, "[\(row.name)] precondition: the load's outro")
            let runs = harness.player.skipTrackingRuns

            row.change(harness, podcast)
            await poll { harness.audio.skipOutroSeconds == 120 }

            XCTAssertEqual(harness.audio.skipOutroSeconds, 120, "[\(row.name)] the loaded episode's outro follows the change")
            XCTAssertGreaterThan(harness.player.skipTrackingRuns, runs, "[\(row.name)] the change itself re-ran the tracking")
            XCTAssertFalse(harness.audio.testableShouldSkipOutro(), "[\(row.name)] 3400 s is before the new mark (3480 s)")
            harness.audio.testablePlayerTick(3490)
            await poll { harness.audio.currentItem?.id == "ep2" }
            XCTAssertEqual(harness.audio.currentItem?.id, "ep2", "[\(row.name)] it stopped at the new outro and Up Next moved on")
        }
    }

    /// Pin, green before and after: a global change never replaces the show's own outro. It rides on the forward global, which
    /// does fire `onSkipIntervalsChanged` in the same tracking run, so it never waits for nothing.
    func test_aGlobalSkipOutroChange_keepsTheShowsOwnOutro() async {
        let harness = makeHarness()
        subscribe(harness, showA, outro: 120)
        harness.audio.skipOutroSeconds = 120
        await expect(SkipIntervals(forward: 30, backward: 15), harness) { harness.audio.currentItem = item(showA) }

        await expect(SkipIntervals(forward: 45, backward: 15), harness) {
            harness.settings.skipOutroSeconds = 300
            harness.settings.skipForwardSeconds = 45
        }

        XCTAssertEqual(harness.audio.skipOutroSeconds, 120, "the show's own outro is kept")
    }

    func test_EDGE_aSkipOutroChangedToTheEpisodesLength_neverSkips() async {
        let harness = makeHarness()
        let podcast = subscribe(harness, showA)
        harness.audio.replaceQueue([item(showA, id: "ep2")])
        harness.audio.currentItem = item(showA)
        harness.audio.testableSetPlaybackState(position: 3400, duration: 3600)
        await settleTheTracking()
        XCTAssertEqual(harness.audio.skipOutroSeconds, 0, "precondition: no outro at load")
        let runs = harness.player.skipTrackingRuns

        podcast.effectiveSettings.skipOutroSeconds = 3600
        await poll { harness.audio.skipOutroSeconds == 3600 }

        XCTAssertEqual(harness.audio.skipOutroSeconds, 3600, "the change reached the loaded episode")
        XCTAssertGreaterThan(harness.player.skipTrackingRuns, runs, "the change itself re-ran the tracking")
        harness.audio.testablePlayerTick(3490)
        XCTAssertFalse(harness.audio.testableShouldSkipOutro(), "an outro as long as the episode never applies")
        XCTAssertEqual(harness.audio.currentItem?.id, "ep", "nothing completed or advanced")
    }
}
