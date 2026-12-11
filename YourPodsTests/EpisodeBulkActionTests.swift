import XCTest
import SwiftData
@testable import YourPods

/// Bulk and multi-select episode actions, and their undo.
///
/// Every action captures each episode's state *before* it lands, so undo
/// restores what was actually there. That matters most for "mark all as
/// played" over a partly-listened show: applying a guessed inverse would clear
/// plays the user made by hand.
///
/// Drives `EpisodeActionSyncService` directly rather than through
/// `PodcastManager` — building a manager stands up a `SyncStore` against the
/// real on-disk store plus a raw-write probe, which puts genuine SQLite
/// contention into the parallel test pool and has already knocked an unrelated
/// class over once.
@MainActor
final class EpisodeBulkActionTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcast: Podcast!
    private var sync: EpisodeActionSyncService!
    private var undoStore: BulkActionUndoStore!
    private var service: EpisodeBulkActionService!
    private var defaults: UserDefaults!
    private let suite = "EpisodeBulkActionTests"

    private static let defaultsKeys = ["hiddenEpisodeGuids", "episodeActionMap"]

    override func setUp() async throws {
        try await super.setUp()
        Self.defaultsKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }

        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        podcast = Podcast(url: "https://example.com/feed", title: "Test Pod")
        context.insert(podcast)

        let pod = podcast!
        sync = EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [pod] },
            syncClientProvider: { nil },
            profileIdProvider: { nil },
            deviceIdProvider: { "test-device" }
        )
        undoStore = BulkActionUndoStore(defaults: defaults)
        service = EpisodeBulkActionService(modelContext: context, episodeActionSync: sync, undoStore: undoStore)
    }

    override func tearDown() async throws {
        Self.defaultsKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
        service = nil
        undoStore = nil
        sync = nil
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
        let ep = Episode(guid: guid, title: guid, audioUrl: "https://cdn.example.com/\(guid).mp3")
        ep.isPlayed = played
        ep.listenedSeconds = listened
        ep.isInteracted = interacted
        ep.podcast = podcast
        context.insert(ep)
        podcast.episodes.append(ep)
        return ep
    }

    private func resolver(_ episodes: [Episode]) -> (String) -> Episode? {
        let byGuid = Dictionary(uniqueKeysWithValues: episodes.map { ($0.guid, $0) })
        return { byGuid[$0] }
    }

    // MARK: - Capture

    func test_capture_recordsBothAxesAndThePosition() {
        let ep = makeEpisode("a", played: true, listened: 120)
        sync.setHidden(guid: "a", hidden: true)

        let captured = service.capturePriorState([ep])

        XCTAssertEqual(captured, [
            .init(guid: "a", wasPlayed: true, wasHidden: true, listenedSeconds: 120)
        ])
    }

    /// An action over nothing must not bank an undo — an "Undo" button that
    /// restores nothing is worse than no button.
    func test_record_banksNothing_forAnEmptySelection() {
        XCTAssertNil(service.record(.markPlayed, prior: [], podcast: podcast))
        XCTAssertEqual(undoStore.entries(), [])
    }

    // MARK: - Undo restores the captured state

    /// The case that makes prior-state capture worth the trouble: two of the
    /// three episodes were already played before "mark all as played" ran, so
    /// a blanket inverse would wrongly clear them.
    func test_undoMarkPlayed_restoresOnlyTheEpisodesTheActionChanged() {
        let alreadyPlayed = makeEpisode("already", played: true, listened: 300)
        let alsoPlayed = makeEpisode("also", played: true, listened: 60)
        let fresh = makeEpisode("fresh")
        let all = [alreadyPlayed, alsoPlayed, fresh]

        let prior = service.capturePriorState(all)
        for ep in all { ep.isPlayed = true; ep.listenedSeconds = 1800 }
        let entry = service.record(.markPlayed, prior: prior, podcast: podcast)

        service.undo(XCTUnwrap2(entry), resolving: resolver(all))

        XCTAssertTrue(alreadyPlayed.isPlayed, "this episode was played before the action — undo must leave it played")
        XCTAssertEqual(alreadyPlayed.listenedSeconds, 300, "and must restore its real position, not the forced duration")
        XCTAssertTrue(alsoPlayed.isPlayed)
        XCTAssertEqual(alsoPlayed.listenedSeconds, 60)
        XCTAssertFalse(fresh.isPlayed, "only this one was actually changed by the action")
        XCTAssertEqual(fresh.listenedSeconds, 0)
    }

    func test_undoHide_restoresVisibility() {
        let eps = [makeEpisode("a"), makeEpisode("b")]
        let prior = service.capturePriorState(eps)
        sync.applyHiddenChanges(eps.map { HiddenStateChange(guid: $0.guid, hidden: true) }, origin: .serverDelta)
        let entry = service.record(.hide, prior: prior, podcast: podcast)

        service.undo(XCTUnwrap2(entry), resolving: resolver(eps))

        for ep in eps {
            XCTAssertFalse(sync.isHidden(guid: ep.guid), "\(ep.guid) was visible before the hide")
        }
    }

    /// EDGE: undoing a hide over a selection that was already partly hidden
    /// must put back the mixed state, not unhide everything.
    func test_undoHide_leavesAlreadyHiddenEpisodesHidden() {
        let wasHidden = makeEpisode("already-hidden")
        let wasVisible = makeEpisode("was-visible")
        sync.setHidden(guid: "already-hidden", hidden: true)

        let all = [wasHidden, wasVisible]
        let prior = service.capturePriorState(all)
        sync.applyHiddenChanges(all.map { HiddenStateChange(guid: $0.guid, hidden: true) }, origin: .serverDelta)
        let entry = service.record(.hide, prior: prior, podcast: podcast)

        service.undo(XCTUnwrap2(entry), resolving: resolver(all))

        XCTAssertTrue(sync.isHidden(guid: "already-hidden"), "the user hid this one themselves earlier — undo must not reveal it")
        XCTAssertFalse(sync.isHidden(guid: "was-visible"))
    }

    func test_undoUnhide_restoresHiddenness() {
        let eps = [makeEpisode("a"), makeEpisode("b")]
        sync.applyHiddenChanges(eps.map { HiddenStateChange(guid: $0.guid, hidden: true) }, origin: .serverDelta)
        let prior = service.capturePriorState(eps)
        sync.applyHiddenChanges(eps.map { HiddenStateChange(guid: $0.guid, hidden: false) }, origin: .serverDelta)
        let entry = service.record(.unhide, prior: prior, podcast: podcast)

        service.undo(XCTUnwrap2(entry), resolving: resolver(eps))

        for ep in eps { XCTAssertTrue(sync.isHidden(guid: ep.guid)) }
    }

    /// Bulk mark played / unplayed never change hidden state, so their undo must not either: an episode hidden after
    /// the action (a swipe here, or another device's hide arriving as a delta) stays hidden (audit 10.1).
    func test_undoMarkPlayedOrUnplayed_leavesHiddenStateAlone() {
        for kind in [BulkActionUndo.Kind.markPlayed, .markUnplayed] {
            let ep = makeEpisode("hidden-after-\(kind.rawValue)", played: kind == .markUnplayed)
            let prior = service.capturePriorState([ep])                 // wasHidden: false
            ep.isPlayed = (kind == .markPlayed)
            let entry = service.record(kind, prior: prior, podcast: podcast)
            // Hidden after the bulk action: a swipe on this device, or another device's hide arriving as a delta.
            sync.applyHiddenChanges([HiddenStateChange(guid: ep.guid, hidden: true)], origin: .serverDelta)
            var announced = 0
            sync.onHiddenChanged = { announced += 1 }

            service.undo(XCTUnwrap2(entry), resolving: resolver([ep]))

            XCTAssertTrue(sync.isHidden(guid: ep.guid),
                          "\(kind): undoing a play-state action must not un-hide an episode hidden after it")
            XCTAssertEqual(announced, 0, "\(kind): no hidden state changed, so the Watch/CarPlay hook must not fire")
            XCTAssertEqual(ep.isPlayed, kind == .markUnplayed, "\(kind): the play state itself is still restored")
            sync.onHiddenChanged = nil
        }
    }

    /// Undo must never forge a play, the way the old hide primitive did.
    func test_undo_neverWritesPlayedStateThatWasNotCaptured() {
        let ep = makeEpisode("a")
        let prior = service.capturePriorState([ep])
        sync.setHidden(guid: "a", hidden: true)
        let entry = service.record(.hide, prior: prior, podcast: podcast)

        service.undo(XCTUnwrap2(entry), resolving: resolver([ep]))

        XCTAssertFalse(ep.isPlayed, "unhiding is a visibility change and must not touch listening state")
    }

    // MARK: - Undo is one-shot

    func test_undo_consumesTheEntry() {
        let ep = makeEpisode("a")
        let prior = service.capturePriorState([ep])
        ep.isPlayed = true
        let entry = service.record(.markPlayed, prior: prior, podcast: podcast)

        XCTAssertNotNil(undoStore.mostRecent(forPodcastUrl: podcast.url))

        service.undo(XCTUnwrap2(entry), resolving: resolver([ep]))

        XCTAssertNil(undoStore.mostRecent(forPodcastUrl: podcast.url),
                     "leaving the entry banked lets a second tap re-apply a now-stale restore")
    }

    /// EDGE: an episode named by the entry that no longer exists (feed pruned
    /// it, user resubscribed) must not stop the rest of the batch restoring.
    func test_undo_skipsMissingEpisodes_andRestoresTheRest() {
        let present = makeEpisode("present")
        var prior = service.capturePriorState([present])
        prior.append(.init(guid: "vanished", wasPlayed: false, wasHidden: false, listenedSeconds: 0))
        present.isPlayed = true
        let entry = service.record(.markPlayed, prior: prior, podcast: podcast)

        service.undo(XCTUnwrap2(entry), resolving: resolver([present]))

        XCTAssertFalse(present.isPlayed)
    }

    // MARK: - One-time repair

    func test_repair_clearsForgedPlaysAndReportsTheCount() {
        let eps = (0..<10).map { makeEpisode("ep-\($0)", played: $0 >= 3) }
        sync.applyHiddenChanges(eps.dropFirst(3).map { HiddenStateChange(guid: $0.guid, hidden: true) }, origin: .serverDelta)

        let repaired = service.repairForgedPlayedState(in: [podcast], archivesOnComplete: { _ in false }, defaults: defaults)

        XCTAssertEqual(repaired, 7)
        for ep in eps.dropFirst(3) {
            XCTAssertFalse(ep.isPlayed, "\(ep.guid) was hidden, never listened to")
            XCTAssertTrue(sync.isHidden(guid: ep.guid), "the repair clears the forged play — it must not also unhide")
        }
    }

    func test_repair_runsOnce() {
        let ep = makeEpisode("a", played: true)
        sync.setHidden(guid: "a", hidden: true)

        XCTAssertEqual(service.repairForgedPlayedState(in: [podcast], archivesOnComplete: { _ in false }, defaults: defaults), 1)

        // A play the user makes *after* the repair, on an episode they have
        // since hidden, must survive a second launch.
        ep.isPlayed = true
        XCTAssertEqual(service.repairForgedPlayedState(in: [podcast], archivesOnComplete: { _ in false }, defaults: defaults), 0)
        XCTAssertTrue(ep.isPlayed)
    }

    /// The repair must not bank an undo entry. It is a correction of state that
    /// was never true, not a user action, and offering to "undo" it would put
    /// the false played flags back.
    func test_repair_banksNoUndoEntry() {
        makeEpisode("a", played: true)
        sync.setHidden(guid: "a", hidden: true)

        _ = service.repairForgedPlayedState(in: [podcast], archivesOnComplete: { _ in false }, defaults: defaults)

        XCTAssertEqual(undoStore.entries(), [])
    }
}

/// Non-throwing unwrap so these tests read without `try` on every line.
private func XCTUnwrap2<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) -> T {
    guard let value else {
        XCTFail("expected a non-nil undo entry", file: file, line: line)
        fatalError("unreachable")
    }
    return value
}
