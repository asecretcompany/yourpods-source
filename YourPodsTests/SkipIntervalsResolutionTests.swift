import MediaPlayer
import SwiftData
import XCTest
@testable import YourPods

private let feedURL = "https://feeds.example.com/skip-show"

/// The sync contract: a skip distance resolves per direction, the show's own value first, then the
/// global, then 30/15. `AudioManager.skipIntervals` holds the resolved pair for the loaded episode; it is what every surface
/// reads, and `updateRemoteCommandIntervals(forward:backward:)` is its only writer.
@MainActor
final class SkipIntervalsResolutionTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = ModelContext(container)
        suiteName = "SkipIntervalsResolutionTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        context = nil
        container = nil
        try super.tearDownWithError()
    }

    // MARK: - The rule

    func test_resolve_table() {
        func show(_ forward: Int?, _ backward: Int?) -> PodcastSettings {
            var settings = PodcastSettings()
            settings.skipForwardSeconds = forward
            settings.skipBackwardSeconds = backward
            return settings
        }
        let rows: [(String, PodcastSettings?, Int?, Int?, SkipIntervals)] = [
            ("the show's forward, the global's back", show(60, nil), 45, 10, SkipIntervals(forward: 60, backward: 10)),
            ("the show's back, the global's forward", show(nil, 20), 45, 10, SkipIntervals(forward: 45, backward: 20)),
            ("no show values: the global", show(nil, nil), 45, 10, SkipIntervals(forward: 45, backward: 10)),
            ("no show at all: the global", nil, 45, 10, SkipIntervals(forward: 45, backward: 10)),
            ("no global either: 30/15", nil, nil, nil, SkipIntervals(forward: 30, backward: 15)),
            ("a show value with no global", show(90, 5), nil, nil, SkipIntervals(forward: 90, backward: 5)),
            ("EDGE: an invalid show value (0) falls through", show(0, 0), 45, 10, SkipIntervals(forward: 45, backward: 10)),
            ("EDGE: an invalid show value (301) falls through", show(301, 400), 45, 10, SkipIntervals(forward: 45, backward: 10)),
            ("EDGE: the bounds are valid", show(1, 300), 45, 10, SkipIntervals(forward: 1, backward: 300)),
        ]
        for (name, settings, globalForward, globalBackward, expected) in rows {
            XCTAssertEqual(SkipIntervals.resolve(show: settings, globalForward: globalForward, globalBackward: globalBackward),
                           expected, name)
        }
    }

    // MARK: - The stored pair

    func test_updateRemoteCommandIntervals_setsSkipIntervals_andFiresOnlyOnAChange() {
        let audio = AudioManager()
        var fired: [SkipIntervals] = []
        audio.onSkipIntervalsChanged = { fired.append($0) }

        audio.updateRemoteCommandIntervals(forward: 61, backward: 21)
        audio.updateRemoteCommandIntervals(forward: 61, backward: 21)

        XCTAssertEqual(audio.skipIntervals, SkipIntervals(forward: 61, backward: 21))
        XCTAssertEqual(MPRemoteCommandCenter.shared().skipForwardCommand.preferredIntervals, [NSNumber(value: 61)])
        XCTAssertEqual(MPRemoteCommandCenter.shared().skipBackwardCommand.preferredIntervals, [NSNumber(value: 21)])
        XCTAssertEqual(fired, [SkipIntervals(forward: 61, backward: 21)], "an unchanged pair must not reload the widget again")
    }

    /// AirPods double-tap and the lock screen's previous/next go through `executeRemoteAction`. It read the GLOBAL straight
    /// from `UserDefaults`, so a show's own distance never reached them.
    func test_executeRemoteAction_movesByTheResolvedPair_notTheGlobal() {
        UserDefaults.standard.set(45, forKey: "skipForwardSeconds")
        UserDefaults.standard.set(10, forKey: "skipBackwardSeconds")
        defer {
            UserDefaults.standard.removeObject(forKey: "skipForwardSeconds")
            UserDefaults.standard.removeObject(forKey: "skipBackwardSeconds")
        }
        let audio = AudioManager()
        audio.currentItem = QueueItem(id: "ep", title: "Ep", podcastTitle: "Pod", audioUrl: "https://example.com/ep.mp3",
                                      artworkUrl: nil, durationSeconds: 3600, positionSeconds: 600,
                                      podcastUrl: feedURL, pubDate: nil)
        audio.updateRemoteCommandIntervals(forward: 60, backward: 20)
        var requests: [AudioManager.RemoteSeek] = []
        audio.onRemoteSeek = { requests.append($0) }

        audio.executeRemoteAction(.skipForward)
        audio.executeRemoteAction(.skipBack)

        XCTAssertEqual(requests, [.relative(60), .relative(-20)])
        audio.stop()
    }

    // MARK: - The resolver PlayerManager installs

    func test_settingsResolver_returnsTheShowsDistances_perDirection() throws {
        let audio = AudioManager()
        let player = PlayerManager(audioManager: audio)
        let podcasts = PodcastManager(modelContext: context)
        let settings = SettingsManager(defaults: defaults)
        settings.skipForwardSeconds = 45
        settings.skipBackwardSeconds = 10
        player.podcastManager = podcasts
        player.settingsManager = settings
        let podcast = Podcast(url: feedURL, title: "Show")
        podcast.effectiveSettings.skipForwardSeconds = 60
        context.insert(podcast)
        podcasts.subscriptions.append(podcast)

        let resolver = try XCTUnwrap(audio.settingsResolver, "PlayerManager.init must install settingsResolver")
        let resolved = resolver(QueueItem(id: "ep", title: "Ep", podcastTitle: "Show", audioUrl: "https://example.com/ep.mp3",
                                          artworkUrl: nil, durationSeconds: 3600, positionSeconds: 0,
                                          podcastUrl: feedURL, pubDate: nil))

        XCTAssertEqual(resolved.skipForward, 60, "the show's own value")
        XCTAssertEqual(resolved.skipBackward, 10, "the show has none for skip back: the global")
    }
}
