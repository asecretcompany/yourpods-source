import XCTest
import SwiftData
@testable import YourPods

/// One-time repair for libraries that upgraded carrying the conflation.
///
/// Until this build, hiding an episode wrote `Episode.isPlayed = true`
/// (`EpisodeActionSyncService.setHidden`). Separating the two axes stops *new*
/// hides forging a play, but it cannot un-forge the ones already on disk — the
/// user who reported "360 episodes · 357 played" still has 357 rows saying
/// played. This repair clears exactly those.
///
/// The discriminator is that the old primitive wrote `isPlayed` and *nothing
/// else*: it never touched `listenedSeconds`, and never set `isInteracted`.
/// A play the user actually performed leaves at least one of those behind, so
/// a hidden episode with a played flag and no listening evidence whatsoever
/// could only have been marked by the hide path.
@MainActor
final class HiddenPlayedRepairTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcast: Podcast!

    override func setUp() async throws {
        try await super.setUp()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        podcast = Podcast(url: "https://example.com/feed", title: "Test Pod")
        context.insert(podcast)
    }

    override func tearDown() async throws {
        podcast = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    @discardableResult
    private func makeEpisode(
        _ guid: String,
        played: Bool = false,
        listened: Int = 0,
        interacted: Bool = false
    ) -> Episode {
        let ep = Episode(guid: guid, title: guid)
        ep.isPlayed = played
        ep.listenedSeconds = listened
        ep.isInteracted = interacted
        ep.podcast = podcast
        context.insert(ep)
        podcast.episodes.append(ep)
        return ep
    }

    private func forged(
        _ episodes: [Episode],
        hidden: Set<String>,
        playActions: Set<String> = [],
        archiveOnComplete: Bool = false
    ) -> [String] {
        HiddenPlayedRepair.forgedPlays(
            in: episodes,
            isHidden: { hidden.contains($0.guid) },
            hasPlayAction: { playActions.contains($0.guid) },
            archivesOnComplete: archiveOnComplete
        ).map(\.guid)
    }

    // MARK: - What the repair clears

    /// The reported library, reduced: a fresh subscribe hid everything past the
    /// 3 most recent, and every one of those came back marked played.
    func test_clearsThePlayedFlag_onEpisodesTheHidePathForged() {
        let eps = (0..<10).map { makeEpisode("ep-\($0)", played: $0 >= 3) }
        let hidden = Set(eps.dropFirst(3).map(\.guid))

        XCTAssertEqual(forged(eps, hidden: hidden).sorted(), hidden.sorted(),
                       "all 7 hidden episodes carry a forged play and must be repaired")
    }

    // MARK: - What the repair must not touch

    /// A genuine listen leaves a position behind. `markAllEpisodesAsPlayed`
    /// writes `listenedSeconds = durationSeconds`, and finishing an episode
    /// writes the real position — so any non-zero value is evidence.
    func test_leavesAPlayedEpisodeAlone_whenItHasListeningTime() {
        let ep = makeEpisode("really-played", played: true, listened: 1800)

        XCTAssertEqual(forged([ep], hidden: ["really-played"]), [],
                       "the user listened to this and then hid it — the play is real")
    }

    /// EDGE: an episode the user touched (queued, downloaded, seeked) is
    /// interacted-with even at position zero. Not safe to assume forged.
    func test_leavesAPlayedEpisodeAlone_whenItWasInteractedWith() {
        let ep = makeEpisode("touched", played: true, interacted: true)

        XCTAssertEqual(forged([ep], hidden: ["touched"]), [])
    }

    /// A played episode that is *not* hidden was never near the hide path.
    func test_leavesVisiblePlayedEpisodesAlone() {
        let ep = makeEpisode("visible-played", played: true)

        XCTAssertEqual(forged([ep], hidden: []), [],
                       "nothing hid this episode, so nothing forged its played flag")
    }

    /// A hidden episode that is not marked played needs no repair.
    func test_leavesHiddenUnplayedEpisodesAlone() {
        let ep = makeEpisode("hidden-unplayed")

        XCTAssertEqual(forged([ep], hidden: ["hidden-unplayed"]), [])
    }

    /// Mixed library: only the forged rows are named.
    func test_repairsOnlyTheForgedRows_inAMixedLibrary() {
        let forgedEp = makeEpisode("forged", played: true)
        let realEp = makeEpisode("real", played: true, listened: 900)
        let untouched = makeEpisode("untouched")
        let hidden: Set<String> = ["forged", "real", "untouched"]

        XCTAssertEqual(forged([forgedEp, realEp, untouched], hidden: hidden), ["forged"])
    }

    /// EDGE: a bulk "Mark All as Played" over a feed that declares **no
    /// duration** leaves no listening evidence at all.
    ///
    /// `markEpisodesAsPlayed` writes `listenedSeconds` only `if let total =
    /// episode.durationSeconds`, and it never calls `markEpisodeAsInteracted`.
    /// So on a duration-less feed a deliberate mark-played is
    /// `isPlayed = true, listenedSeconds = 0, isInteracted = false` — byte
    /// identical to a forged hide on the three axes the repair started with.
    /// Hide those episodes afterwards and the repair would erase the user's own
    /// decision.
    ///
    /// What separates them is the action map: every genuine play route seats an
    /// action (`sendActionLocally` / `enqueueOutboxAction`), and the old hide
    /// primitive seated none.
    func test_leavesAPlayedEpisodeAlone_whenAPlayActionWasRecorded() {
        let ep = makeEpisode("bulk-marked", played: true)

        XCTAssertEqual(forged([ep], hidden: ["bulk-marked"], playActions: ["bulk-marked"]), [],
                       "the user marked this played themselves — the action map is the receipt")
    }

    /// The repair still fires on a forged row when some *other* episode in the
    /// library has an action. The receipt has to be this episode's own.
    func test_repairsAForgedRow_whenTheActionBelongsToADifferentEpisode() {
        let forgedEp = makeEpisode("forged", played: true)
        let markedEp = makeEpisode("marked", played: true)

        XCTAssertEqual(
            forged([forgedEp, markedEp], hidden: ["forged", "marked"], playActions: ["marked"]),
            ["forged"]
        )
    }

    /// EDGE: archive-on-complete makes hidden+played a *legitimate* pairing, and
    /// one the action map cannot vouch for.
    ///
    /// The web client finishes an episode (`completed: true`) and, when the
    /// per-podcast `archiveOnComplete` override is on, hides it in the same
    /// gesture. That arrives on iOS through `applyCompletedChanges`, which calls
    /// `markPlayedIfNeeded()` and *nothing else* — no position, no
    /// `isInteracted`, and no action-map entry, because a pulled completion is
    /// not an outbound action. A real listen therefore lands here looking
    /// exactly like a forged one.
    ///
    /// Nothing local can tell them apart, so the repair declines the whole
    /// podcast rather than guess. Wrongly keeping a played flag costs a row in a
    /// list; wrongly clearing one destroys listening history.
    func test_skipsThePodcastEntirely_whenArchiveOnCompleteIsEnabled() {
        let eps = (0..<5).map { makeEpisode("ep-\($0)", played: true) }
        let hidden = Set(eps.map(\.guid))

        XCTAssertEqual(forged(eps, hidden: hidden, archiveOnComplete: true), [],
                       "every one of these could be a web completion that archived itself")
    }

    /// Control for the case above: with archive-on-complete off, the same
    /// library repairs normally.
    func test_repairsNormally_whenArchiveOnCompleteIsDisabled() {
        let eps = (0..<5).map { makeEpisode("ep-\($0)", played: true) }
        let hidden = Set(eps.map(\.guid))

        XCTAssertEqual(forged(eps, hidden: hidden, archiveOnComplete: false).count, 5)
    }

    // MARK: - Runs once

    func test_repairRunsOnce_andIsNotRepeatedOnLaterLaunches() {
        let defaults = UserDefaults(suiteName: "HiddenPlayedRepairTests.once")!
        defaults.removePersistentDomain(forName: "HiddenPlayedRepairTests.once")

        XCTAssertTrue(HiddenPlayedRepair.shouldRun(defaults: defaults))

        HiddenPlayedRepair.markCompleted(defaults: defaults)

        XCTAssertFalse(HiddenPlayedRepair.shouldRun(defaults: defaults),
                       "re-running would clear plays the user has legitimately made since the repair")

        defaults.removePersistentDomain(forName: "HiddenPlayedRepairTests.once")
    }
}
