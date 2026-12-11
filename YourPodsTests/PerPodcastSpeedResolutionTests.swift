import XCTest
import SwiftData
@testable import YourPods

/// Playback speed is a **per-podcast** setting:
///
///     effective speed  =  transient override  ??  podcast.playbackSpeed  ??  global  ??  1.0
///
/// The global tier is a **default**, not an override: it supplies the speed for a
/// podcast that has chosen none. An earlier 26.9.0 build removed it entirely, which reset every
/// show to 1.0× for anyone whose default was not 1.0× — the regression this
/// restores. What that build got right and this keeps: the player's speed grid writes the
/// PODCAST, never the global, so nudging one show still cannot move the rest.
/// There is no group tier. An episode inherits its
/// own podcast's speed regardless of which group that podcast is in, so two
/// episodes in one group can legitimately play at different speeds.
///
/// The chain is `podSettings?.playbackSpeed ?? settingsManager?.playbackSpeed ?? 1.0`
/// at four sites. That build deleted that middle term AND the grid's write to the global;
/// only the write was the bug. These tests pin the middle term restored and the
/// write still gone — see the regression guard below, which is the guard that keeps them separable.
///
/// ⚠️ **Every resolution test here drives `settingsResolver` — the production
/// choke point — directly**, or the real `playEpisode`. Never route a speed test
/// through a hand-copied duplicate of `playEpisode`: this repo has already shipped a
/// regression where two integration tests drove such a copy (it set `playbackRate`
/// straight from the `QueueItem` and never called the resolver) and stayed green
/// while production drifted.
/// `Podcast.url` is `@Attribute(.unique)`, so every fixture podcast in a
/// table-driven loop needs its own URL — reusing one upserts onto the first row
/// and every later iteration silently reads the first iteration's speed.
private let feedURL = "https://feeds.example.com/show"

@MainActor
final class PerPodcastSpeedResolutionTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = ModelContext(container)
        suiteName = "PerPodcastSpeedResolutionTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        context = nil
        container = nil
        try super.tearDownWithError()
    }

    // MARK: - Fixture

    private struct Harness {
        let audio: AudioManager
        let player: PlayerManager
        let podcasts: PodcastManager
        let settings: SettingsManager
    }


    /// `globalSpeed` seeds the *retired* global tier. Tests pass it precisely so
    /// they can assert it is ignored — a fixture that never sets it could not
    /// tell "the global is not read" from "the global happened to be 1.0".
    private func makeHarness(globalSpeed: Double? = nil) -> Harness {
        let audio = AudioManager()
        let player = PlayerManager(audioManager: audio)
        let podcasts = PodcastManager(modelContext: context)
        let settings = SettingsManager(defaults: defaults)
        if let globalSpeed { settings.playbackSpeed = globalSpeed }
        player.podcastManager = podcasts
        player.settingsManager = settings
        return Harness(audio: audio, player: player, podcasts: podcasts, settings: settings)
    }

    @discardableResult
    private func subscribe(
        _ harness: Harness,
        url: String = feedURL,
        title: String = "Show",
        speed: Double?
    ) -> Podcast {
        let podcast = Podcast(url: url, title: title)
        podcast.effectiveSettings.playbackSpeed = speed
        context.insert(podcast)
        harness.podcasts.subscriptions.append(podcast)
        return podcast
    }

    private func item(podcastUrl: String = feedURL, id: String = "ep1") -> QueueItem {
        QueueItem(
            id: id,
            title: "Episode",
            podcastTitle: "Show",
            audioUrl: "https://example.com/\(id).mp3",
            artworkUrl: nil,
            durationSeconds: 3600,
            positionSeconds: 0,
            podcastUrl: podcastUrl,
            pubDate: nil,
            skipIntroSeconds: 0,
            skipOutroSeconds: 0,
            playbackSpeed: 1.0
        )
    }

    private func resolvedSpeed(_ harness: Harness, _ queueItem: QueueItem) throws -> Float {
        let resolver = try XCTUnwrap(
            harness.audio.settingsResolver,
            "PlayerManager.init must install settingsResolver — the whole resolution chain hangs off it")
        return resolver(queueItem).speed
    }

    // MARK: - Resolution

    func test_resolvesSpeed_fromThePodcastOverride() throws {
        // Table-driven over the shared ladder rather than one method per rate.
        for rate in AudioManager.availableRates {
            let harness = makeHarness()
            let url = "https://feeds.example.com/rate-\(rate)"
            subscribe(harness, url: url, title: "Show \(rate)", speed: Double(rate))
            XCTAssertEqual(try resolvedSpeed(harness, item(podcastUrl: url)), rate, accuracy: 0.0001,
                           "a podcast set to \(rate)× must resolve to \(rate)×")
        }
    }

    func test_resolvesOneTimes_whenThePodcastHasNoOverride() throws {
        let harness = makeHarness()
        subscribe(harness, speed: nil)
        XCTAssertEqual(try resolvedSpeed(harness, item()), 1.0, accuracy: 0.0001)
    }

    /// The regression this fixes. A user whose default is 2× has 40+ shows with no
    /// per-podcast override; the regressed build played every one of them at 1.0×. The global is
    /// the default for exactly that podcast.
    func test_fallsBackToTheGlobalDefault_whenThePodcastHasNoOverride() throws {
        let harness = makeHarness(globalSpeed: 2.0)
        subscribe(harness, speed: nil)
        XCTAssertEqual(try resolvedSpeed(harness, item()), 2.0, accuracy: 0.0001,
                       "a podcast with no override plays at the user's default speed")
    }

    /// A podcast this device has never fetched has no override to read, so it takes
    /// the default too — otherwise a fresh sync plays the first episode at the wrong
    /// speed until the feed lands.
    func test_fallsBackToTheGlobalDefault_whenThePodcastIsUnknown() throws {
        let harness = makeHarness(globalSpeed: 1.75)
        XCTAssertEqual(try resolvedSpeed(harness, item(podcastUrl: "https://feeds.example.com/never-seen")),
                       1.75, accuracy: 0.0001)
    }

    /// The override must still win — restoring the default must not re-introduce
    /// the original complaint from the other direction.
    func test_thePodcastOverrideWins_overTheGlobalDefault() throws {
        let harness = makeHarness(globalSpeed: 2.0)
        subscribe(harness, speed: 1.25)
        XCTAssertEqual(try resolvedSpeed(harness, item()), 1.25, accuracy: 0.0001,
                       "a show set to 1.25× stays 1.25× no matter what the default is")
    }

    /// EDGE: an override of exactly 1.0 is a deliberate "play this show at
    /// normal speed" and must stay distinguishable from `nil`. Under a non-1.0
    /// default the two now resolve DIFFERENTLY, so this is a behavioural test and
    /// no longer only a stored-value one: explicit 1.0 holds, absent takes the 2×.
    func test_anOverrideOfExactlyOneTimes_isDistinctFromNoOverride() throws {
        let harness = makeHarness(globalSpeed: 2.0)
        let explicit = subscribe(harness, url: "https://feeds.example.com/explicit",
                                 title: "Explicit", speed: 1.0)
        let absent = subscribe(harness, url: "https://feeds.example.com/absent",
                               title: "Absent", speed: nil)

        XCTAssertEqual(try resolvedSpeed(harness, item(podcastUrl: explicit.url, id: "a")),
                       1.0, accuracy: 0.0001,
                       "an explicit 1.0× means 1.0×, even when the default is 2×")
        XCTAssertEqual(try resolvedSpeed(harness, item(podcastUrl: absent.url, id: "b")),
                       2.0, accuracy: 0.0001,
                       "no override means the default, which is what makes 1.0× meaningful")

        XCTAssertEqual(explicit.effectiveSettings.playbackSpeed, 1.0,
                       "an explicit 1.0× must survive as a stored value")
        XCTAssertNil(absent.effectiveSettings.playbackSpeed,
                     "no override must stay nil, not collapse to 1.0")
    }

    // MARK: - Regression guard for the retired global

    /// Pins the deleted write in `PlayerManager.setPlaybackRate`. Without this,
    /// the line is one careless merge from returning — and its return would be
    /// silent, because every resolution test above would still pass.
    func test_doesNotWriteGlobalSpeed_whenRateSetFromPlayer() {
        let harness = makeHarness(globalSpeed: 1.0)
        harness.player.setPlaybackRate(1.75)

        XCTAssertEqual(harness.audio.playbackRate, 1.75, accuracy: 0.0001,
                       "the player's choice must still take effect right now")
        XCTAssertEqual(harness.settings.playbackSpeed, 1.0, accuracy: 0.0001,
                       "…but must not be written back to the retired global tier")
    }

    // MARK: - The transient tier does not persist

    /// Scenario: nudge the speed from the player, then advance. The nudge
    /// applies to what is playing now and is written nowhere, so the next
    /// episode re-resolves from settings.
    func test_transientRateFromThePlayer_doesNotPersist_andTheNextEpisodeReResolves() throws {
        let harness = makeHarness(globalSpeed: 1.0)
        let podcast = subscribe(harness, speed: 1.5)

        harness.player.setPlaybackRate(2.5)
        XCTAssertEqual(harness.audio.playbackRate, 2.5, accuracy: 0.0001)

        XCTAssertEqual(podcast.effectiveSettings.playbackSpeed, 1.5,
                       "a transient nudge must not rewrite the podcast's setting")
        XCTAssertEqual(harness.settings.playbackSpeed, 1.0, accuracy: 0.0001,
                       "…nor the default that shows without an override fall back to")

        // Advancing re-resolves through the production choke point.
        XCTAssertEqual(try resolvedSpeed(harness, item(id: "ep2")), 1.5, accuracy: 0.0001,
                       "the next episode must come back to the podcast's 1.5×, not stay at 2.5×")
    }

    // MARK: - A mixed-show queue changes speed as it advances

    /// Scenario: two podcasts that a group would put side by side in one queue —
    /// one set to 1.5×, one with no override. Advancing across the boundary
    /// changes the resolved rate with no user action. This is the "no group
    /// tier" decision expressed as behaviour; a group-level speed would have
    /// flattened both to one rate and nothing else in the suite would catch it.
    func test_mixedShowQueue_resolvesEachPodcastsOwnSpeed_acrossTheBoundary() throws {
        let harness = makeHarness(globalSpeed: 2.0)
        let fast = subscribe(harness, url: "https://feeds.example.com/fast", title: "Fast", speed: 1.5)
        let plain = subscribe(harness, url: "https://feeds.example.com/plain", title: "Plain", speed: nil)

        let first = try resolvedSpeed(harness, item(podcastUrl: fast.url, id: "fast-1"))
        let second = try resolvedSpeed(harness, item(podcastUrl: plain.url, id: "plain-1"))

        XCTAssertEqual(first, 1.5, accuracy: 0.0001,
                       "the show with its own speed keeps it")
        XCTAssertEqual(second, 2.0, accuracy: 0.0001,
                       "the show without one takes the 2× default, not a bare 1.0×")
        XCTAssertNotEqual(first, second,
                          "the whole point: one queue, two shows, two speeds")
    }
}
