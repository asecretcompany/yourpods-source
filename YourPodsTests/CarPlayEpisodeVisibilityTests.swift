import XCTest
import SwiftData
@testable import YourPods

#if canImport(CarPlay)

/// CarPlay's per-podcast episode list showed *everything*.
///
/// Two independent rules were missing, both of which the phone has honoured for
/// as long as the screen has existed:
///
///  - **Hide Played** (`SettingsManager.hidePlayedEpisodes`) is a real user
///    setting, respected by `PodcastDetailView`, and `CarPlayService` never
///    read it. A driver who had switched it on still got their whole back
///    catalogue.
///  - **Hidden** episodes are shelved, and the car has no *Show Hidden* toggle
///    to get them back with, so there is no reading under which they belong in
///    the list. This one was masked until an early 26.9 build: hiding used to write
///    `isPlayed = true`, so a hidden episode was excluded by any played filter —
///    except CarPlay had no played filter either, so in truth it showed them
///    all along. Separating the two axes just made it visible.
///
/// The order the two rules compose in is load-bearing, hence
/// `test_filtersBeforeCapping`: the list is capped at
/// `CarPlayService.episodeListLimit`, and capping *before* filtering would show
/// an empty car screen for any podcast whose newest 50 episodes were all
/// played — the exact library where Hide Played matters most.
@MainActor
final class CarPlayEpisodeVisibilityTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUp() async throws {
        try await super.setUp()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
    }

    override func tearDown() async throws {
        context = nil
        container = nil
        try await super.tearDown()
    }

    /// `count` episodes, newest first, inserted into the context.
    @discardableResult
    private func makeEpisodes(count: Int) -> [Episode] {
        (0..<count).map { i in
            let ep = Episode(
                guid: "ep-\(i)",
                title: "Episode \(i)",
                audioUrl: "https://example.com/ep-\(i).mp3",
                pubDate: Calendar.current.date(byAdding: .day, value: -i, to: Date())
            )
            context.insert(ep)
            return ep
        }
    }

    private func never(_ episode: Episode) -> Bool { false }

    // MARK: - Hide Played

    func test_dropsPlayedEpisodes_whenHidePlayedIsOn() {
        let episodes = makeEpisodes(count: 4)
        episodes[1].isPlayed = true
        episodes[3].isPlayed = true

        let shown = CarPlayService.episodeListContents(
            from: episodes,
            hidePlayed: true,
            isHidden: never,
            limit: CarPlayService.episodeListLimit
        )

        XCTAssertEqual(shown.map(\.guid), ["ep-0", "ep-2"],
                       "Hide Played is on, so the two played episodes must not reach the car")
    }

    func test_keepsPlayedEpisodes_whenHidePlayedIsOff() {
        let episodes = makeEpisodes(count: 4)
        episodes[1].isPlayed = true

        let shown = CarPlayService.episodeListContents(
            from: episodes,
            hidePlayed: false,
            isHidden: never,
            limit: CarPlayService.episodeListLimit
        )

        XCTAssertEqual(shown.count, 4,
                       "Hide Played is off — a played episode is still listed, as it is on the phone")
    }

    // MARK: - Hidden

    func test_alwaysDropsHiddenEpisodes_evenWithHidePlayedOff() {
        let episodes = makeEpisodes(count: 3)
        let hidden: Set<String> = ["ep-1"]

        let shown = CarPlayService.episodeListContents(
            from: episodes,
            hidePlayed: false,
            isHidden: { hidden.contains($0.guid) },
            limit: CarPlayService.episodeListLimit
        )

        XCTAssertEqual(shown.map(\.guid), ["ep-0", "ep-2"],
                       "A shelved episode has no way back in the car — there is no Show Hidden toggle there")
    }

    func test_EDGE_hiddenAndPlayed_isDroppedWithoutDisturbingTheRest() {
        let episodes = makeEpisodes(count: 3)
        episodes[0].isPlayed = true
        let hidden: Set<String> = ["ep-0"]

        let shown = CarPlayService.episodeListContents(
            from: episodes,
            hidePlayed: true,
            isHidden: { hidden.contains($0.guid) },
            limit: CarPlayService.episodeListLimit
        )

        XCTAssertEqual(shown.map(\.guid), ["ep-1", "ep-2"],
                       "An episode that is both hidden and played is dropped once, not counted twice")
    }

    // MARK: - Cap

    func test_filtersBeforeCapping() {
        // 60 episodes; the newest 50 are all played. Capping first would leave
        // the driver with a blank screen while 10 unplayed episodes existed.
        let episodes = makeEpisodes(count: 60)
        for i in 0..<50 { episodes[i].isPlayed = true }

        let shown = CarPlayService.episodeListContents(
            from: episodes,
            hidePlayed: true,
            isHidden: never,
            limit: CarPlayService.episodeListLimit
        )

        XCTAssertEqual(shown.map(\.guid), (50..<60).map { "ep-\($0)" },
                       "The cap applies to what survives the filter, not to the raw list")
    }

    func test_capsTheFilteredList() {
        let episodes = makeEpisodes(count: 60)

        let shown = CarPlayService.episodeListContents(
            from: episodes,
            hidePlayed: false,
            isHidden: never,
            limit: CarPlayService.episodeListLimit
        )

        XCTAssertEqual(shown.count, CarPlayService.episodeListLimit)
        XCTAssertEqual(shown.first?.guid, "ep-0", "Order is preserved — the caller has already sorted")
    }

    func test_preservesTheOrderItWasGiven() {
        let episodes = makeEpisodes(count: 5)

        let shown = CarPlayService.episodeListContents(
            from: episodes.reversed(),
            hidePlayed: false,
            isHidden: never,
            limit: CarPlayService.episodeListLimit
        )

        XCTAssertEqual(shown.map(\.guid), (0..<5).reversed().map { "ep-\($0)" },
                       "This is a filter, not a sort — the caller owns the order")
    }
}

/// The helper existing is not the same as CarPlay calling it.
///
/// This is the failure mode that cost an early 26.9 build: `loadHiddenGuids()` was
/// written, tested, and never called by the app, and a behavioural test that
/// invoked it directly stayed green through the entire outage. `showEpisodes`
/// cannot be driven here — there is no CarPlay scene or interface controller in
/// this harness — so the call site is checked by reading it.
final class CarPlayEpisodeVisibilityWiringTests: XCTestCase {

    private static var carPlaySourceURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // YourPodsTests/
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("YourPods/YourPods/Services/CarPlayService.swift")
    }

    func test_showEpisodes_routesThroughTheVisibilityHelper() throws {
        let source = try String(contentsOf: Self.carPlaySourceURL, encoding: .utf8)

        XCTAssertTrue(
            source.contains("episodeListContents("),
            "showEpisodes builds its rows without the visibility helper, so Hide Played "
            + "and hidden episodes are ignored in the car again."
        )
        XCTAssertTrue(
            source.contains("hidePlayedEpisodes"),
            "The visibility helper is being called without the user's Hide Played setting."
        )
        XCTAssertFalse(
            source.contains("sorted.prefix("),
            "showEpisodes is capping the raw sorted list again. The cap belongs inside "
            + "episodeListContents, after filtering — see test_filtersBeforeCapping."
        )
    }

    func test_carPlayServiceHoldsASettingsManager() throws {
        let source = try String(contentsOf: Self.carPlaySourceURL, encoding: .utf8)

        XCTAssertTrue(
            source.contains("weak var settingsManager: SettingsManager?"),
            "CarPlayService cannot read Hide Played without a SettingsManager. It is a "
            + "singleton and cannot take constructor args, so this is property-injected "
            + "by YourPodsApp like every other dependency here."
        )
    }
}

#endif
