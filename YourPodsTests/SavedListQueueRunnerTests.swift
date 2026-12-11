import XCTest
import AVFoundation
import SwiftData
@testable import YourPods

/// Play and Add to Up Next from a playlist (`SavedListQueueRunner`).
///
/// Everything is production except the doubles the clip tests use (`ClipAddTests`): a real `AudioManager` and `PlayerManager`, a
/// URL resolver that answers at once, no audio session, and a silent WAV on disk behind every address, so a play is a real load
/// that ends. Up Next is filled on the device and reaches the server through the normal queue sync; nothing here calls the lists
/// queue route.
@MainActor
final class SavedListQueueRunnerTests: XCTestCase {

    private var audio: AudioManager!
    private var player: PlayerManager!
    /// Answers at once, unless a test holds an address to park that episode's load.
    private var resolver: GatedURLResolver!

    private let account = "listener@example.com"
    private let feed = "https://saved-list-queue-runner.invalid/feed.xml"

    /// No real audio session: activating the shared one would outlive the test and leak into every later class.
    private struct NoopSession: AudioSessionActivating { func activate() async {} }

    override func setUp() async throws {
        try await super.setUp()
        clearAudioPersistenceDefaults()
        let suite = "SavedListQueueRunner.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let file = try PlayableAudioFixture(seconds: 120, sampleRate: 8_000)
        let resolver = GatedURLResolver()
        self.resolver = resolver
        let audio = AudioManager(urlResolver: resolver, sessionActivator: NoopSession(), queueDefaults: defaults)
        let fileURL = file.url
        audio.assetFactory = { _, _ in AVURLAsset(url: fileURL) }
        addTeardownBlock { @MainActor in
            audio.stop()
            defaults.removePersistentDomain(forName: suite)
            file.cleanUp()
        }
        try await audio.awaitQueueRestoration()
        self.audio = audio
        player = PlayerManager(audioManager: audio)
        player.queuePushDebounce = .zero
        player.clipDeclarationSwitch = { true }
        player.ultraIsEnabled = { true }
        player.accessibilityAnnouncer = { _ in }
    }

    override func tearDown() async throws {
        player = nil
        audio = nil
        resolver = nil
        clearAudioPersistenceDefaults()
        try await super.tearDown()
    }

    // MARK: - Builders

    private func url(_ name: String) -> String { "https://saved-list-queue-runner.invalid/\(name).mp3" }

    /// An episode row of a playlist whose guid is `guid` (nil: the feed gave it none).
    private func episodeItem(_ name: String, guid: String?, artUrl: String = "", locked: Bool = false, refused: Bool = false,
                             kind: String = "episode", episodeUrl: String? = nil) -> SavedListItem {
        SavedListItem(id: "item-\(name)", kind: kind, podcastUrl: feed, episodeUrl: episodeUrl ?? url(name), episodeGuid: guid,
                      title: "Episode \(name)", podcastTitle: "Show", artUrl: artUrl, clip: nil, locked: locked, refused: refused)
    }

    /// An episode row whose guid is its name, so its Up Next key is the name.
    private func episodeItem(_ name: String) -> SavedListItem { episodeItem(name, guid: name) }

    private static let topicParts = [QueueClipPart(startSec: 10, endSec: 40), QueueClipPart(startSec: 70, endSec: 100)]
    /// Carries a tracker prefix and a tracking parameter: P3 would rewrite it, and a clip must keep it verbatim.
    private static let trackedSourceUrl = "https://dts.podtrac.com/redirect.mp3/saved-list-queue-runner.invalid/src.mp3?utm_source=feed"

    /// A two-part topic (10-40 s, 70-100 s) of the episode `src`.
    private func topicItem(_ name: String = "t1", guid: String? = "src") -> SavedListItem {
        SavedListItem(id: "item-\(name)", kind: "topic", podcastUrl: feed, episodeUrl: Self.trackedSourceUrl, episodeGuid: guid,
                      title: "Episode src", podcastTitle: "Show", artUrl: "https://saved-list-queue-runner.invalid/art.jpg",
                      clip: SavedListClip(id: "ultra-topic:\(name)", title: "Topic \(name)", startSec: 10, endSec: 100,
                                          parts: Self.topicParts),
                      locked: false, refused: false)
    }

    /// A moment (100-160 s) of the episode `src`, or a broken one whose range reads 0 to 0.
    private func momentItem(_ name: String = "m1", guid: String? = "src", broken: Bool = false) -> SavedListItem {
        SavedListItem(id: "item-\(name)", kind: "moment", podcastUrl: feed, episodeUrl: url("src"), episodeGuid: guid,
                      title: "Episode src", podcastTitle: "Show", artUrl: "",
                      clip: SavedListClip(id: "ultra-moment:\(name)", title: "Moment \(name)", startSec: broken ? 0 : 100,
                                          endSec: broken ? 0 : 160, parts: nil),
                      locked: false, refused: false)
    }

    private func list(_ items: [SavedListItem], bases: [String: SavedListBase] = [:]) -> SavedList {
        SavedList(id: "list-1", name: "Mix", namedAt: .distantPast, createdAt: .distantPast, items: items, bases: bases,
                  deletedLocally: false, needsReread: false, uploadBlocked: false)
    }

    /// An Up Next episode row named `id`, at 0 s (a saved place would make the load seek, and a seek is not under test).
    private func row(_ id: String) -> QueueItem {
        QueueItem(id: id, title: "Episode \(id)", podcastTitle: "Show", audioUrl: url(id), artworkUrl: nil,
                  durationSeconds: 3600, positionSeconds: 0, podcastUrl: feed, pubDate: nil)
    }

    /// Up Next rows `F0`, `F1`, … that are none of the list's.
    private func fillers(_ count: Int) -> [QueueItem] { (0..<count).map { row("F\($0)") } }

    /// The clip row the runner should make for `item`: its own copy of the clip, the episode named by the item's fields.
    private func expectedClipRow(_ item: SavedListItem) throws -> QueueItem {
        let clip = try XCTUnwrap(item.clip)
        let queueClip = try XCTUnwrap(QueueClip(id: clip.id, title: clip.title, startSec: clip.startSec, endSec: clip.endSec,
                                                parts: clip.parts, episodeGuid: item.episodeGuid))
        let run = try XCTUnwrap(UltraRun(queueClip: queueClip))
        let source = UltraRunSource(episodeGuid: item.episodeGuid ?? item.episodeUrl, podcastUrl: item.podcastUrl,
                                    audioUrl: item.episodeUrl, episodeTitle: item.title, podcastTitle: item.podcastTitle,
                                    artworkUrl: item.artUrl.isEmpty ? nil : item.artUrl, durationSeconds: nil)
        return QueueItem.clipRow(QueueClip(run: run, episodeGuid: source.episodeGuid), source: source)
    }

    private func runner(library: PodcastManager? = nil) -> SavedListQueueRunner {
        SavedListQueueRunner(player: player, library: library, account: account)
    }

    private func outcome(added: Int = 0, alreadyThere: Int = 0, unavailable: Int = 0, leftOut: Int = 0, finished: Int = 0,
                         played: Bool = false) -> SavedListQueueRunner.Outcome {
        SavedListQueueRunner.Outcome(added: added, alreadyThere: alreadyThere, unavailable: unavailable, leftOut: leftOut,
                                     finished: finished, played: played)
    }

    /// A, the listener's episode, loaded and playing through the production path, 30 s into an hour.
    private func playListenersEpisode() async {
        await audio.playEpisode(row("A"))
        audio.testableSetPlaybackState(position: 30, duration: 3600)
    }

    /// What is heard from now on: the loaded episode, then Up Next.
    private var heard: [String] { [audio.currentItem?.id].compactMap { $0 } + audio.queue.map(\.id) }

    /// Polls the main actor until `condition` holds, with a wall-clock limit for the real engine. Never sleeps.
    private func waitUntil(_ what: String, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { await Task.yield() }
        if !condition() { XCTFail("timed out waiting for \(what)", file: file, line: line) }
    }

    /// A library of episodes in memory, behind a real `PodcastManager` (the runner's one batched lookup is its
    /// `episodes(withGuids:)`).
    @MainActor
    private final class Library {
        let container: ModelContainer
        let manager: PodcastManager
        let podcast: Podcast

        init(feed: String) throws {
            container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            manager = PodcastManager(modelContext: container.mainContext)
            podcast = Podcast(url: feed, title: "Show")
            container.mainContext.insert(podcast)
        }

        /// The library's episode with this guid, read back from the store.
        func episode(_ guid: String) throws -> Episode? {
            try container.mainContext.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })).first
        }

        @discardableResult
        func add(guid: String, audioUrl: String, played: Bool = false) throws -> Episode {
            let episode = Episode(guid: guid, title: "Episode \(guid)", audioUrl: audioUrl, durationSeconds: 3600, podcast: podcast)
            episode.isPlayed = played
            container.mainContext.insert(episode)
            try container.mainContext.save()
            return episode
        }
    }

    // MARK: - Adding

    func test_add_appendsInListOrder() async {
        audio.replaceQueue([row("R1")])
        let items = [episodeItem("E1"), episodeItem("R1"), topicItem("t1"), episodeItem("E2")]

        let result = await runner().run(.add, list: list(items))

        XCTAssertEqual(audio.queue.map(\.id), ["R1", "E1", "ultra-topic:t1", "E2"],
                       "each new item joins at the end, in list order; the one already queued stays where it was")
        XCTAssertEqual(result, outcome(added: 3, alreadyThere: 1))
        XCTAssertNil(audio.currentItem, "Add never plays")
    }

    func test_add_onlyTheNamedItems_inListOrder() async {
        let items = [episodeItem("E1"), episodeItem("E2"), episodeItem("E3")]

        let result = await runner().run(.add, list: list(items), itemIds: ["item-E3", "item-E1"])

        XCTAssertEqual(audio.queue.map(\.id), ["E1", "E3"], "the named items, in the list's order, not the names' order")
        XCTAssertEqual(result, outcome(added: 2))
    }

    // MARK: - Play Again, the default

    /// Each episode a run gives a new Up Next row gets exactly
    /// one `/queue/add` on a Pro account that can write the queue: a library episode played here (through the single
    /// `addToQueue`'s relisten, which also un-plays it here), a library episode not played here (it may be finished on another
    /// device), and an episode the library does not hold. One table row each, so a double add shows as two.
    func test_playAgain_add_eachNewEpisodeRow_sendsExactlyOneQueueAdd() async throws {
        let rows: [(why: String, name: String, inLibrary: Bool, played: Bool)] = [
            ("a library episode played here", "L1", true, true),
            ("a library episode not played here", "L2", true, false),
            ("an episode the library does not hold", "X1", false, false),
        ]
        for row in rows {
            audio.replaceQueue([])
            let library = try Library(feed: feed)
            if row.inLibrary { try library.add(guid: row.name, audioUrl: url(row.name), played: row.played) }
            library.manager.subscriptions = [library.podcast]   // the local un-play touches a followed show's episode
            player.podcastManager = library.manager
            let spy = try wireProClient(skip: nil)

            let result = await runner(library: library.manager).run(.add, list: list([episodeItem(row.name)]))

            XCTAssertEqual(result, outcome(added: 1), row.why)
            XCTAssertEqual(audio.queue.map(\.id), [row.name], row.why)
            XCTAssertEqual(audio.queue.first?.durationSeconds, row.inLibrary ? 3600 : nil,
                           "\(row.why): a library episode's row is the library's (a row built from the item has no length)")
            let adds = await addsAfterSettling(spy)
            XCTAssertEqual(adds, [QueueAddSpy.Add(episodeUrl: url(row.name), addToTop: false)], "\(row.why): exactly one /queue/add")
            let uncompletes = await spy.uncompletes
            XCTAssertEqual(uncompletes, [], "\(row.why): /queue/add alone, never also an un-complete")
            if row.inLibrary {
                XCTAssertFalse(try XCTUnwrap(library.episode(row.name)).isPlayed, "\(row.why): unplayed here after the run")
            }
            player.podcastManager = nil
        }
    }

    func test_playAgain_add_clipRow_sendsNoQueueAdd() async throws {
        let spy = try wireProClient(skip: nil)

        let result = await runner().run(.add, list: list([topicItem("t1"), momentItem("m1")]))

        XCTAssertEqual(result, outcome(added: 2))
        let adds = await addsAfterSettling(spy)
        XCTAssertEqual(adds, [], "a clip row: the queue push carries it, never /queue/add")
    }

    func test_playAgain_add_alreadyThere_sendsNoQueueAdd() async throws {
        let library = try Library(feed: feed)
        try library.add(guid: "L1", audioUrl: url("L1"), played: true)
        try library.add(guid: "L2", audioUrl: url("L2"))
        player.podcastManager = library.manager
        audio.replaceQueue([row("L1"), row("L2"), row("X0")])
        let spy = try wireProClient(skip: nil)

        let result = await runner(library: library.manager).run(.add, list: list([episodeItem("L1"), episodeItem("L2"),
                                                                                   episodeItem("X0"), episodeItem("X1")]))

        XCTAssertEqual(result, outcome(added: 1, alreadyThere: 3))
        let adds = await addsAfterSettling(spy)
        XCTAssertEqual(adds, [QueueAddSpy.Add(episodeUrl: url("X1"), addToTop: false)],
                       "Add leaves a row already there alone: only the new row is added")
        XCTAssertTrue(try XCTUnwrap(library.episode("L1")).isPlayed, "a row left alone is not relistened")
    }

    /// Play's first item is placed (and its add enqueued) before it plays and before the rest go on top, so its add goes first
    /// through the serial sender, and its playback push, fenced on it, waits for that one add only.
    func test_playAgain_play_firstItemsAddIsEnqueuedFirst() async throws {
        let library = try Library(feed: feed)
        try library.add(guid: "L2", audioUrl: url("L2"))
        player.podcastManager = library.manager
        let spy = try wireProClient(skip: nil)

        let result = await runner(library: library.manager).run(.play, list: list([episodeItem("L2"), episodeItem("X1"),
                                                                                    episodeItem("X2")]))

        XCTAssertEqual(result, outcome(added: 3, played: true))
        XCTAssertEqual(audio.currentItem?.id, "L2")
        let adds = await addsAfterSettling(spy)
        XCTAssertEqual(adds, [QueueAddSpy.Add(episodeUrl: url("L2"), addToTop: true),
                              QueueAddSpy.Add(episodeUrl: url("X2"), addToTop: true),
                              QueueAddSpy.Add(episodeUrl: url("X1"), addToTop: true)],
                       "the first item's add first, then the rest as they go on top (in reverse), each exactly once")
        let most = await spy.maxInFlight
        XCTAssertEqual(most, 1, "paced: one add at a time")
    }

    /// At runner level: the server never judges `/queue/add` stale, so a now-playing push that lands first
    /// is undone by the late add. Play's first item's add is enqueued before the row plays, and the load's now-playing push for it
    /// waits for that add: the add lands, then the push goes out.
    func test_playAgain_play_theFirstItemsAddLands_beforeItsNowPlayingPush() async throws {
        let spy = try wireProClient(skip: nil)
        await spy.holdAdds()
        let queueRunner = runner()
        let target = list([episodeItem("X1"), episodeItem("X2")])

        let run = Task { @MainActor in await queueRunner.run(.play, list: target) }
        await waitUntilAsync("X1's add in flight") { await spy.heldAdds == 1 }
        await waitUntil("X1 to load") { self.audio.currentItem?.id == "X1" }
        for _ in 0..<200 { await Task.yield() }
        let early = await spy.events
        XCTAssertFalse(early.contains("sync nowPlaying=true \(url("X1"))"),
                       "X1's now-playing push went out before its add landed: \(early)")
        await spy.releaseAdds()
        let result = await run.value
        await waitUntilAsync("X1's now-playing push") { await spy.events.contains("sync nowPlaying=true \(self.url("X1"))") }

        XCTAssertTrue(result.played)
        let events = await spy.events
        let landed = try XCTUnwrap(events.firstIndex(of: "add.landed \(url("X1"))"), "\(events)")
        let push = try XCTUnwrap(events.firstIndex(of: "sync nowPlaying=true \(url("X1"))"), "\(events)")
        XCTAssertLessThan(landed, push, "add, then push: \(events)")
    }

    /// A Sync-tier account may not write the queue: its run keeps today's behaviour exactly, with no `/queue/add` at all
    /// and `/playback/uncomplete` only for the episode finished here.
    func test_playAgain_queueWritesBlocked_sendsNoQueueAdd_andUncompletesOnlyTheOnePlayedHere() async throws {
        let library = try Library(feed: feed)
        try library.add(guid: "L1", audioUrl: url("L1"), played: true)
        try library.add(guid: "L2", audioUrl: url("L2"))
        library.manager.subscriptions = [library.podcast]
        player.podcastManager = library.manager
        let spy = try wireProClient(skip: false)
        player.settingsManager?.proSettingsReadGated = true
        XCTAssertTrue(player.queueWritesBlocked, "precondition: the account's queue writes are blocked")

        let result = await runner(library: library.manager).run(.add, list: list([episodeItem("L1"), episodeItem("L2"),
                                                                                   episodeItem("X1")]))

        XCTAssertEqual(result, outcome(added: 3))
        await waitUntilAsync("L1's un-complete") { await spy.uncompletes == [self.url("L1")] }
        await waitUntil("every write settled") {
            !["L1", "L2", "X1"].contains { self.player.hasPendingRelistenWrite(episodeUrl: self.url($0)) }
        }
        let adds = await spy.adds
        XCTAssertEqual(adds, [], "a blocked account never sends /queue/add")
        let uncompletes = await spy.uncompletes
        XCTAssertEqual(uncompletes, [url("L1")], "only the episode finished here is un-completed")
    }

    /// The runner reads the setting from the player's settings: none, or Play Again, places a finished episode; Skip leaves it out.
    func test_theRunner_followsTheSetting() async throws {
        let rows: [(skip: Bool?, expected: SavedListQueueRunner.Outcome, queue: [String])] = [
            (nil, outcome(added: 1), ["L1"]),
            (false, outcome(added: 1), ["L1"]),
            (true, outcome(finished: 1), []),
        ]
        for row in rows {
            audio.replaceQueue([])
            let library = try Library(feed: feed)
            try library.add(guid: "L1", audioUrl: url("L1"), played: true)
            _ = try wireProClient(skip: row.skip)

            let result = await runner(library: library.manager).run(.add, list: list([episodeItem("L1")]))

            XCTAssertEqual(result, row.expected, "skip = \(String(describing: row.skip))")
            XCTAssertEqual(audio.queue.map(\.id), row.queue, "skip = \(String(describing: row.skip))")
        }
    }

    // MARK: - Skip (under playlistSkipFinished)

    func test_skip_add_libraryPlayedHere_isSkipped_countedFinished_noServerWrite() async throws {
        let library = try Library(feed: feed)
        try library.add(guid: "L1", audioUrl: url("L1"), played: true)
        try library.add(guid: "L2", audioUrl: url("L2"))
        player.podcastManager = library.manager
        let spy = try wireProClient(skip: true)

        let result = await runner(library: library.manager).run(.add, list: list([episodeItem("L1"), episodeItem("L2")]))

        XCTAssertEqual(result, outcome(added: 1, finished: 1))
        XCTAssertEqual(audio.queue.map(\.id), ["L2"], "the episode played here is left out")
        XCTAssertTrue(try XCTUnwrap(library.episode("L1")).isPlayed, "and stays played")
        let adds = await addsAfterSettling(spy)
        XCTAssertEqual(adds, [], "Skip sends no /queue/add")
        let uncompletes = await spy.uncompletes
        XCTAssertEqual(uncompletes, [])
    }

    func test_skip_add_nonLibrary_placed_noQueueAdd() async throws {
        let library = try Library(feed: feed)
        player.podcastManager = library.manager
        let spy = try wireProClient(skip: true)

        let result = await runner(library: library.manager).run(.add, list: list([episodeItem("X1"), episodeItem("G0", guid: nil)]))

        XCTAssertEqual(result, outcome(added: 2))
        XCTAssertEqual(audio.queue.map(\.id), ["X1", url("G0")])
        let adds = await addsAfterSettling(spy)
        XCTAssertEqual(adds, [], "placed with no server write: the queue push's droppedItems settles one finished elsewhere")
    }

    /// The followed show's own episode (same guid, same feed) at another enclosure, played here: finished, not placed. The
    /// batched lookup's same-feed match is what `subscribedEpisode(feedURL:guid:)` would find, without a fetch per item.
    func test_skip_add_nonLibraryFollowedPlayedHere_isFinished() async throws {
        let library = try Library(feed: feed)
        try library.add(guid: "F1", audioUrl: url("F1-old-enclosure"), played: true)
        library.manager.subscriptions = [library.podcast]
        player.podcastManager = library.manager
        let spy = try wireProClient(skip: true)

        let result = await runner(library: library.manager).run(.add, list: list([episodeItem("F1"), episodeItem("X1")]))

        XCTAssertEqual(result, outcome(added: 1, finished: 1))
        XCTAssertEqual(audio.queue.map(\.id), ["X1"])
        let adds = await addsAfterSettling(spy)
        XCTAssertEqual(adds, [])
    }

    /// The run's one batched lookup outlives the yields between items, so a show deleted mid-run leaves a
    /// deleted episode in `held`. Skip's played-here test reads nothing of it (no trap) and does not count it as played here.
    /// Deleting a show deletes its episodes at once (cascade), so a live episode whose show is deleted cannot be built: the
    /// episode guard always answers first, and `isPlayedHere`'s show guard is the codebase's defensive convention, not reachable
    /// from a test.
    func test_skip_add_aShowDeletedMidRun_neitherTrapsNorCountsItsEpisodeAsPlayed() async throws {
        let library = try Library(feed: feed)
        try library.add(guid: "F1", audioUrl: url("F1-old-enclosure"), played: true)
        _ = try wireProClient(skip: true)
        // Once X0 is placed (after the batched lookup), the show is deleted and the delete saved.
        let deleter = Task { @MainActor [audio] in
            while !Task.isCancelled {
                if let audio, audio.queue.contains(where: { $0.id == "X0" }) {
                    library.container.mainContext.delete(library.podcast)
                    try? library.container.mainContext.save()
                    return
                }
                await Task.yield()
            }
        }

        let result = await runner(library: library.manager).run(.add, list: list([episodeItem("X0"), episodeItem("F1")]))
        deleter.cancel()
        await deleter.value

        XCTAssertEqual(result, outcome(added: 2), "F1's deleted episode is not the listener's played episode: F1 is placed")
        XCTAssertEqual(audio.queue.map(\.id), ["X0", "F1"])
    }

    func test_skip_play_playedFirstItem_isSkipped_nextPlays() async throws {
        let library = try Library(feed: feed)
        try library.add(guid: "L1", audioUrl: url("L1"), played: true)
        let spy = try wireProClient(skip: true)
        audio.replaceQueue([row("R1")])

        let result = await runner(library: library.manager).run(.play, list: list([episodeItem("L1"), episodeItem("E2"),
                                                                                    episodeItem("E3")]))

        XCTAssertEqual(result, outcome(added: 2, finished: 1, played: true))
        XCTAssertEqual(audio.currentItem?.id, "E2", "the first item not played here plays")
        XCTAssertEqual(audio.queue.map(\.id), ["E3", "R1"])
        let reads = await spy.reads
        XCTAssertEqual(reads, [], "this client has no per-episode read")
    }

    func test_skip_play_nonLibraryFirst_completedOnServer_isSkipped() async throws {
        let spy = try wireProClient(skip: true)
        await spy.enableReads()
        await spy.answerRead(url("X1"), .row(completed: true))

        let result = await runner().run(.play, list: list([episodeItem("X1"), episodeItem("X2"), episodeItem("X3")]))

        XCTAssertEqual(result, outcome(added: 2, finished: 1, played: true))
        XCTAssertEqual(audio.currentItem?.id, "X2", "the server holds X1 finished: X2 plays")
        XCTAssertEqual(audio.queue.map(\.id), ["X3"])
        let reads = await spy.reads
        XCTAssertEqual(reads, [url("X1"), url("X2")], "each first-slot candidate is read in turn, one at a time")
    }

    func test_skip_play_nonLibraryFirst_readAnswers_playsUnlessCompleted() async throws {
        let rows: [(why: String, reads: Bool, answer: QueueAddSpy.Read)] = [
            ("no row", true, .noRow),
            ("completed: false", true, .row(completed: false)),
            ("completed absent", true, .row(completed: nil)),
            ("the read fails", true, .fails),
            ("a client without the read", false, .row(completed: true)),
        ]
        for row in rows {
            audio.stop()
            audio.replaceQueue([])
            let spy = try wireProClient(skip: true)
            if row.reads { await spy.enableReads() }
            await spy.answerRead(url("X1"), row.answer)

            let result = await runner().run(.play, list: list([episodeItem("X1"), episodeItem("X2")]))

            XCTAssertEqual(result, outcome(added: 2, played: true), row.why)
            XCTAssertEqual(audio.currentItem?.id, "X1", "\(row.why): X1 plays")
            let reads = await spy.reads
            XCTAssertEqual(reads, row.reads ? [url("X1")] : [], row.why)
        }
    }

    func test_skip_onlyPlaysFirstSlotReads() async throws {
        let rows: [(mode: SavedListQueueRunner.Mode, reads: [String])] = [
            (.play, ["X1"]),
            (.add, []),
        ]
        for row in rows {
            audio.stop()
            audio.replaceQueue([])
            let spy = try wireProClient(skip: true)
            await spy.enableReads()

            let result = await runner().run(row.mode, list: list([episodeItem("X1"), episodeItem("X2"), episodeItem("X3")]))

            XCTAssertEqual(result, outcome(added: 3, played: row.mode == .play), "\(row.mode)")
            let reads = await spy.reads
            XCTAssertEqual(reads, row.reads.map(url), "\(row.mode): only Play's first slot reads")
        }
    }

    /// Under Skip a finished episode counts `finished` wherever it sits. One already in Up Next is left where
    /// it is: Add leaves it, and Play neither moves nor plays it.
    func test_EDGE_skip_finishedAndAlreadyInUpNext_countsFinished_leftInPlace() async throws {
        let rows: [(mode: SavedListQueueRunner.Mode, expected: SavedListQueueRunner.Outcome, current: String?, queue: [String])] = [
            (.add, outcome(added: 1, finished: 1), nil, ["R1", "L1", "E2"]),
            (.play, outcome(added: 1, finished: 1, played: true), "E2", ["R1", "L1"]),
        ]
        for scenario in rows {
            audio.stop()
            let library = try Library(feed: feed)
            try library.add(guid: "L1", audioUrl: url("L1"), played: true)
            _ = try wireProClient(skip: true)
            audio.replaceQueue([row("R1"), row("L1")])

            let result = await runner(library: library.manager).run(scenario.mode, list: list([episodeItem("L1"), episodeItem("E2")]))

            XCTAssertEqual(result, scenario.expected, "\(scenario.mode)")
            XCTAssertEqual(audio.currentItem?.id, scenario.current, "\(scenario.mode)")
            XCTAssertEqual(audio.queue.map(\.id), scenario.queue, "\(scenario.mode): L1 stays where it was")
        }
    }

    func test_add_episodeNotInLibrary_isAnExternalItem_withGuidlessIdBeingTheUrl() async throws {
        let library = try Library(feed: feed)
        try library.add(guid: "L1", audioUrl: url("L1"))
        let art = "https://saved-list-queue-runner.invalid/x1.jpg"
        let items = [
            episodeItem("X1", guid: "X1", artUrl: art),
            episodeItem("G0", guid: nil),
            // The library's guid, another enclosure: not the library's episode.
            episodeItem("L1-moved", guid: "L1", episodeUrl: url("L1-moved")),
        ]

        let result = await runner(library: library.manager).run(.add, list: list(items))

        XCTAssertEqual(result, outcome(added: 3))
        XCTAssertEqual(audio.queue.map(\.id), ["X1", url("G0"), "L1"], "a guid-less episode's id is its enclosure URL")
        XCTAssertEqual(audio.queue.map(\.audioUrl), [url("X1"), url("G0"), url("L1-moved")])
        XCTAssertEqual(audio.queue.map(\.durationSeconds), [nil, nil, nil], "none is the library's episode")
        let x1 = try XCTUnwrap(audio.queue.first)
        XCTAssertEqual(x1.podcastUrl, feed)
        XCTAssertEqual(x1.title, "Episode X1")
        XCTAssertEqual(x1.podcastTitle, "Show")
        XCTAssertEqual(x1.artworkUrl, art)
        XCTAssertNil(audio.queue[1].artworkUrl, "an empty art URL is no artwork")
    }

    func test_add_clipItem_becomesAClipRowWithTheItemsCopy() async throws {
        let topic = topicItem("t1")
        let moment = momentItem("m1", guid: nil)
        let expected = [try expectedClipRow(topic), try expectedClipRow(moment)]

        let result = await runner().run(.add, list: list([topic, moment]))

        XCTAssertEqual(result, outcome(added: 2))
        XCTAssertEqual(audio.queue, expected)
        XCTAssertEqual(audio.queue.first?.queueClip?.parts, Self.topicParts, "the topic keeps its parts")
        XCTAssertEqual(audio.queue.first?.audioUrl, Self.trackedSourceUrl, "the enclosure is verbatim, never P3-stripped")
        XCTAssertEqual(audio.queue.last?.queueClip?.episodeGuid, url("src"), "a guid-less clip names its episode by URL")
    }

    // MARK: - Skipping

    func test_add_skipsLockedRefusedAndUnknownKind_andCountsThem() async {
        let items = [
            episodeItem("E1", guid: "E1", locked: true),
            episodeItem("E2", guid: "E2", refused: true),
            episodeItem("E3", guid: "E3", kind: "chapter"),
            momentItem("broken", broken: true),
            episodeItem("E4"),
        ]

        let result = await runner().run(.add, list: list(items))

        XCTAssertEqual(result, outcome(added: 1, unavailable: 4))
        XCTAssertEqual(audio.queue.map(\.id), ["E4"])
    }

    func test_add_clipWithoutCanQueueClips_isUnavailable() async {
        let rows: [(name: String, declared: Bool, ultraOn: Bool)] = [
            ("the declaration switch is off", false, true),
            ("the Ultra store is off", true, false),
        ]
        for row in rows {
            audio.replaceQueue([])
            player.clipDeclarationSwitch = { row.declared }
            player.ultraIsEnabled = { row.ultraOn }

            let result = await runner().run(.add, list: list([topicItem("t1"), episodeItem("E1")]))

            XCTAssertEqual(result, outcome(added: 1, unavailable: 1), row.name)
            XCTAssertEqual(audio.queue.map(\.id), ["E1"], row.name)
        }
    }

    // MARK: - Playing

    func test_play_putsItemsOnTopInListOrder_andPlaysTheFirst() async {
        await playListenersEpisode()
        audio.replaceQueue([row("R1"), row("R2")])

        let result = await runner().run(.play, list: list([episodeItem("E1"), topicItem("t1"), episodeItem("E2")]))

        XCTAssertEqual(audio.currentItem?.id, "E1", "the first item plays")
        XCTAssertEqual(audio.queue.map(\.id), ["ultra-topic:t1", "E2", "A", "R1", "R2"],
                       "Up Next reads the rest of the list, then the interrupted episode, then what was there (planner's call 15)")
        XCTAssertEqual(result, outcome(added: 3, played: true))
    }

    /// Stands in for the run player at the one point the driver reads back: the first run of a session opens it and sets the
    /// listener's episode aside (`UltraRunPlayer.play` → `beginSegmentSession()`). No part loads, so the test ends the clip.
    @MainActor
    private final class ParkingRunner: UpNextRunPlaying {
        var onUpNextEnded: ((String, UltraUpNextOutcome) -> Void)?
        private(set) var played: [String] = []
        private let audio: AudioManager

        init(audio: AudioManager) { self.audio = audio }

        func play(_ run: UltraRun, source: UltraRunSource, origin: UltraRunOrigin) {
            if !audio.isInSegmentSession { audio.beginSegmentSession() }
            played.append(run.clipId)
        }

        func upNextSessionEnded(restoredParked: Bool) {}
    }

    func test_play_clipFirst_whileAnEpisodePlays_pinsWhereTheInterruptedEpisodeGoes() async {
        let runner = ParkingRunner(audio: audio)
        let driver = UltraUpNextDriver(host: player, runner: runner)
        player.upNextDriver = driver
        audio.clipRowRouter = { [weak driver] row, entry in driver?.enter(row, entry) }
        await playListenersEpisode()
        audio.replaceQueue([row("R1")])

        let result = await self.runner().run(.play, list: list([topicItem("t1"), episodeItem("E1")]))

        XCTAssertEqual(result, outcome(added: 2, played: true))
        XCTAssertEqual(runner.played, ["ultra-topic:t1"], "the topic plays as a tap on its Up Next row does")
        XCTAssertEqual(driver.parked?.item.id, "A", "the tap set the listener's episode aside")
        XCTAssertEqual(audio.queue.map(\.id), ["E1", "ultra-topic:t1", "R1"],
                       "E1 goes on top, above the clip row that plays; A is set aside, not in Up Next")

        // The topic plays to its end: the driver goes on to the head of Up Next.
        runner.onUpNextEnded?("ultra-topic:t1", .done)
        await waitUntil("E1 to load") { audio.currentItem?.id == "E1" }

        XCTAssertEqual(heard, ["E1", "A", "R1"],
                       "planner's call 15: the list plays through (the topic, then E1) before the interrupted episode A comes back")
    }

    func test_play_firstItemLocked_playsTheNextPlayable() async {
        audio.replaceQueue([row("R1")])

        let result = await runner().run(.play, list: list([episodeItem("E0", guid: "E0", locked: true), episodeItem("E1"),
                                                           episodeItem("E2")]))

        XCTAssertEqual(audio.currentItem?.id, "E1")
        XCTAssertEqual(audio.queue.map(\.id), ["E2", "R1"])
        XCTAssertEqual(result, outcome(added: 2, unavailable: 1, played: true))
    }

    func test_play_alreadyQueuedRowsMoveToTop() async throws {
        let topic = topicItem("t1")
        let topicRow = try expectedClipRow(topic)
        audio.replaceQueue([row("R1"), topicRow, row("E2"), row("R2"), row("E1")])

        let result = await runner().run(.play, list: list([episodeItem("E1"), topic, episodeItem("E2")]))

        XCTAssertEqual(audio.currentItem?.id, "E1")
        XCTAssertEqual(audio.queue.map(\.id), ["ultra-topic:t1", "E2", "R1", "R2"], "queued rows move up; none is copied")
        XCTAssertEqual(result, outcome(alreadyThere: 3, played: true))
    }

    func test_play_firstItemIsTheLoadedEpisode_playsOn_andTheRestGoOnTop() async {
        await audio.playEpisode(row("A"), autoPlay: false)
        audio.replaceQueue([row("R1")])
        XCTAssertFalse(audio.intendsPlayback, "precondition: A is loaded, paused")

        let result = await runner().run(.play, list: list([episodeItem("A"), episodeItem("E1")]))

        XCTAssertEqual(result, outcome(added: 1, alreadyThere: 1, played: true))
        XCTAssertEqual(audio.currentItem?.id, "A", "nothing is interrupted")
        XCTAssertTrue(audio.intendsPlayback, "the loaded episode plays on")
        XCTAssertEqual(audio.queue.map(\.id), ["E1", "R1"], "the rest goes on top; A is not put in Up Next")
    }

    /// Up Next's own rows never restart a playing clip (`QueueView`'s clip row opens Details instead), and neither does a
    /// playlist whose first item is that clip: it plays on, as the loaded episode does, and the rest go on top.
    func test_play_firstItemIsThePlayingClip_playsOn_andTheRestGoOnTop() async throws {
        let runner = ParkingRunner(audio: audio)
        let driver = UltraUpNextDriver(host: player, runner: runner)
        player.upNextDriver = driver
        audio.clipRowRouter = { [weak driver] row, entry in driver?.enter(row, entry) }
        await playListenersEpisode()
        let topic = topicItem("t1")
        let topicRow = try expectedClipRow(topic)
        audio.replaceQueue([topicRow, row("R1")])
        // The listener taps the topic in Up Next: it plays, and A is set aside.
        await audio.playEpisode(topicRow, initialPosition: 0, preserveCurrent: true)
        XCTAssertEqual(driver.playingRowId, "ultra-topic:t1", "precondition: the topic plays")
        XCTAssertEqual(runner.played, ["ultra-topic:t1"], "precondition: one run started")

        let result = await self.runner().run(.play, list: list([topic, episodeItem("E1")]))

        XCTAssertEqual(result, outcome(added: 1, alreadyThere: 1, played: true))
        XCTAssertEqual(runner.played, ["ultra-topic:t1"], "the playing clip is not restarted")
        XCTAssertEqual(driver.playingRowId, "ultra-topic:t1", "the topic plays on")
        XCTAssertEqual(driver.parked?.item.id, "A", "A is still set aside")
        XCTAssertEqual(audio.queue.map(\.id), ["E1", "ultra-topic:t1", "R1"], "the rest goes on top")
    }

    func test_play_firstItemDoesNotStart_leavesTheRestOut_andSaysNothing() async {
        // No clip router is installed, so the topic's row cannot start.
        audio.replaceQueue([row("R1")])

        let result = await runner().run(.play, list: list([topicItem("t1"), episodeItem("E1")]))

        XCTAssertEqual(result, outcome(added: 1, leftOut: 1))
        XCTAssertEqual(audio.queue.map(\.id), ["ultra-topic:t1", "R1"],
                       "the rest is not put on top of a first item that did not start")
        XCTAssertNil(audio.currentItem)
        XCTAssertNil(savedListQueueAnnouncement(.play, result), "a placed row the player would not start: the player says so itself")
    }

    /// A row's Play on an episode that is finished and already in Up Next starts nothing, and says why.
    func test_skip_play_singleRowFinishedAndQueued_announcesEverythingIsAlreadyPlayed() async throws {
        let library = try Library(feed: feed)
        try library.add(guid: "L1", audioUrl: url("L1"), played: true)
        _ = try wireProClient(skip: true)
        audio.replaceQueue([row("R1"), row("L1")])

        let result = await runner(library: library.manager).run(.play, list: list([episodeItem("L1")]), itemIds: ["item-L1"])

        XCTAssertEqual(result, outcome(finished: 1))
        XCTAssertNil(audio.currentItem, "nothing plays")
        XCTAssertEqual(audio.queue.map(\.id), ["R1", "L1"], "L1 is left where it is")
        XCTAssertEqual(savedListQueueAnnouncement(.play, result), "Everything here is already played")
    }

    /// A run cancelled while Play's first slot reads the server's row places and plays nothing after the
    /// read; that item and the rest count as left out, as Add counts a cancelled run.
    func test_skip_play_cancelledDuringTheFirstSlotsRead_leavesTheRestOut() async throws {
        let spy = try wireProClient(skip: true)
        await spy.enableReads()
        await spy.holdReads()
        let queueRunner = runner()
        let target = list([episodeItem("X1"), episodeItem("X2")])

        let run = Task { @MainActor in await queueRunner.run(.play, list: target) }
        await waitUntilAsync("the first slot's read is held") { await spy.heldReads == 1 }
        run.cancel()
        await spy.releaseReads()
        let result = await run.value

        XCTAssertEqual(result, outcome(leftOut: 2), "nothing placed after the read; X1 and X2 left out")
        XCTAssertNil(audio.currentItem, "nothing plays")
        XCTAssertEqual(audio.queue.map(\.id), [], "nothing was placed")
    }

    /// Under Play Again, Play moving a queued library episode that is not played here sends no add: the row
    /// is not new, and `addToQueue`'s move of an unplayed episode writes nothing.
    func test_playAgain_play_movingAQueuedUnplayedLibraryEpisode_sendsNoQueueAdd() async throws {
        let library = try Library(feed: feed)
        try library.add(guid: "L2", audioUrl: url("L2"))
        player.podcastManager = library.manager
        let spy = try wireProClient(skip: nil)
        audio.replaceQueue([row("R1"), row("L2")])

        let result = await runner(library: library.manager).run(.play, list: list([episodeItem("L2")]))

        XCTAssertEqual(result, outcome(alreadyThere: 1, played: true))
        XCTAssertEqual(audio.currentItem?.id, "L2")
        let adds = await addsAfterSettling(spy)
        XCTAssertEqual(adds, [], "a move sends no /queue/add")
    }

    // MARK: - Sharing the main actor

    /// Each placement is the app's own single-item entry point, with its per-item store work, so a run gives the main actor
    /// back between items rather than holding it for the whole playlist. A task that records Up Next whenever it gets the main
    /// actor sees it part-filled, which a run that never yielded would not let it see.
    func test_aRunYieldsTheMainActorBetweenItems() async {
        let rows: [(mode: SavedListQueueRunner.Mode, items: [String], partial: [[String]])] = [
            (.add, ["E1", "E2", "E3"], [["E1"], ["E1", "E2"]]),
            // Play: E1 plays, then the rest go on top in reverse (E4, then E3, then E2).
            (.play, ["E1", "E2", "E3", "E4"], [["E4"], ["E3", "E4"]]),
        ]
        for scenario in rows {
            audio.replaceQueue([])
            final class Seen { var states: [[String]] = [] }
            let seen = Seen()
            let watcher = Task { @MainActor [audio] in
                while !Task.isCancelled {
                    let now = audio?.queue.map(\.id) ?? []
                    if seen.states.last != now { seen.states.append(now) }
                    await Task.yield()
                }
            }

            _ = await runner().run(scenario.mode, list: list(scenario.items.map { episodeItem($0) }))
            watcher.cancel()
            await watcher.value

            XCTAssertTrue(seen.states.contains { scenario.partial.contains($0) },
                          "\(scenario.mode): another main-actor task ran between two placements; it saw \(seen.states)")
        }
    }

    // MARK: - Room, read again before every placement

    /// Up Next can grow while the first item loads (a feed refresh's auto-queue, a Pro pull). The room and what is already there
    /// are read again before each placement, so the run never takes Up Next past 200 or pushes a row out, and an item that turned
    /// up meanwhile is already there and still moves to the top.
    func test_play_roomShrinksDuringTheFirstLoad_neverExceeds200() async {
        await playListenersEpisode()
        let before = fillers(PlayerManager.maxQueueSyncItems - 4)
        audio.replaceQueue(before)
        await resolver.hold(url("E1"))
        let target = list([episodeItem("E1"), episodeItem("E2"), episodeItem("E3"), episodeItem("E4")])
        let queueRunner = runner()

        let run = Task { @MainActor in await queueRunner.run(.play, list: target) }
        await resolver.waitUntilHolding(url("E1"))
        // While E1 loads: something else queues two rows, one of them an item of the list.
        audio.appendToQueue([row("G0"), row("E3")])
        await resolver.release(url("E1"), keepHolding: false)
        let result = await run.value

        XCTAssertEqual(audio.currentItem?.id, "E1")
        XCTAssertLessThanOrEqual(audio.queue.count, PlayerManager.maxQueueSyncItems, "Up Next went past its 200 rows")
        let after = Set(heard)
        let lost = (before.map(\.id) + ["A", "G0", "E3"]).filter { !after.contains($0) }
        XCTAssertEqual(lost, [], "an existing row was removed")
        XCTAssertEqual(Array(audio.queue.prefix(3).map(\.id)), ["E2", "E3", "A"],
                       "E2 fits in the one row left and E3, queued meanwhile, moves up with it, above the interrupted episode")
        XCTAssertEqual(result, outcome(added: 2, alreadyThere: 1, leftOut: 1, played: true),
                       "E3 turned up already there, and E4 no longer fits")
    }

    /// Which of the rest fit is planned once, after the first item starts, but Up Next can still
    /// grow while the rest go on top one at a time, with the main actor given back between them. Each placement reads the room
    /// again, so the run never takes Up Next past 200: an item planned in that no longer fits is left out.
    func test_play_roomShrinksWhileTheRestGoOnTop_neverExceeds200() async {
        await playListenersEpisode()
        let before = fillers(PlayerManager.maxQueueSyncItems - 5)
        audio.replaceQueue(before)
        // The rest go on top in reverse. Once E4, the first of them, is there, something else fills Up Next's last rows.
        let filler = Task { @MainActor [audio] in
            while !Task.isCancelled {
                if let audio, audio.queue.contains(where: { $0.id == "E4" }) {
                    let free = PlayerManager.maxQueueSyncItems - audio.queue.count
                    audio.appendToQueue((0..<free).map { self.row("G\($0)") })
                    return
                }
                await Task.yield()
            }
        }

        let result = await runner().run(.play, list: list([episodeItem("E1"), episodeItem("E2"), episodeItem("E3"),
                                                           episodeItem("E4")]))
        filler.cancel()
        await filler.value

        XCTAssertEqual(audio.currentItem?.id, "E1")
        XCTAssertLessThanOrEqual(audio.queue.count, PlayerManager.maxQueueSyncItems, "Up Next went past its 200 rows")
        XCTAssertEqual(Array(audio.queue.prefix(2).map(\.id)), ["E4", "A"], "E4 went on top before Up Next filled")
        XCTAssertFalse(audio.queue.contains { ["E2", "E3"].contains($0.id) }, "E3 and E2 no longer fit")
        XCTAssertEqual(result, outcome(added: 2, leftOut: 2, played: true), "E1 and E4 placed, E3 and E2 left out")
    }

    func test_add_roomShrinksBetweenItems_neverExceeds200() async {
        let before = fillers(PlayerManager.maxQueueSyncItems - 3)
        audio.replaceQueue(before)
        // Between two of the run's items, something else fills Up Next.
        let filler = Task { @MainActor [audio] in
            while !Task.isCancelled {
                if let audio, audio.queue.contains(where: { $0.id == "E1" }) {
                    audio.appendToQueue([self.row("G0"), self.row("G1")])
                    return
                }
                await Task.yield()
            }
        }

        let result = await runner().run(.add, list: list([episodeItem("E1"), episodeItem("E2"), episodeItem("E3")]))
        filler.cancel()
        await filler.value

        XCTAssertLessThanOrEqual(audio.queue.count, PlayerManager.maxQueueSyncItems, "Up Next went past its 200 rows")
        XCTAssertEqual(audio.queue.map(\.id), before.map(\.id) + ["E1", "G0", "G1"], "no existing row was removed")
        XCTAssertEqual(result, outcome(added: 1, leftOut: 2))
    }

    // MARK: - Waiting for Up Next

    /// A run started while Up Next is still being read from disk waits for it. Up Next reads empty while it loads, so counting
    /// then would call a queued item new and see room that is not there.
    func test_aRunStartedWhileUpNextIsStillLoading_waitsForItBeforeCounting() async throws {
        let fixture = try AudioPersistenceFixture()
        defer { try? fixture.cleanUp() }
        let restored = fillers(PlayerManager.maxQueueSyncItems - 2) + [row("E2")]
        let snapshot = QueueSnapshot(revision: 1, queue: restored, currentItem: nil, position: 0,
                                     playbackEventTime: .distantPast, heardSinceStart: 0, leftByNext: [])
        _ = try await QueueSnapshotStore(fileURL: fixture.fileURL).write(snapshot)
        let gate = SnapshotTestGate()
        let parked = expectation(description: "the queue read is held")
        let loading = AudioManager(urlResolver: GatedURLResolver(), sessionActivator: NoopSession(), queueDefaults: fixture.defaults,
                                   queueSnapshotStore: QueueSnapshotStore(fileURL: fixture.fileURL, beforeLoad: {
                                       parked.fulfill()
                                       await gate.park()
                                   }))
        addTeardownBlock { @MainActor in loading.stop() }
        await fulfillment(of: [parked], timeout: 5)
        let loadingPlayer = PlayerManager(audioManager: loading)
        loadingPlayer.clipDeclarationSwitch = { true }
        loadingPlayer.ultraIsEnabled = { true }
        let waiting = expectation(description: "the run waits for the restore")
        waiting.assertForOverFulfill = false
        loading.queueRestorationWaitObserver = { waiting.fulfill() }
        let target = list([episodeItem("E1"), episodeItem("E2"), episodeItem("E3")])
        let account = account

        let run = Task { @MainActor in
            await SavedListQueueRunner(player: loadingPlayer, library: nil, account: account).run(.add, list: target)
        }
        await fulfillment(of: [waiting], timeout: 5)
        XCTAssertTrue(loading.queue.isEmpty, "precondition: Up Next still reads empty while it loads")
        await gate.release()
        let result = await run.value

        XCTAssertEqual(result, outcome(added: 1, alreadyThere: 1, leftOut: 1),
                       "counted against the restored Up Next: E2 is already there, and there is room for one more")
        XCTAssertEqual(loading.queue.map(\.id), restored.map(\.id) + ["E1"])
    }

    // MARK: - Room in Up Next (Review Focus 4)

    func test_play_takesOnlyWhatFits_fromTheFront() async {
        await playListenersEpisode()
        let before = fillers(PlayerManager.maxQueueSyncItems - 2)
        audio.replaceQueue(before)

        let result = await runner().run(.play, list: list([episodeItem("E1"), episodeItem("E2"), episodeItem("E3")]))

        XCTAssertEqual(result, outcome(added: 2, leftOut: 1, played: true))
        XCTAssertEqual(audio.currentItem?.id, "E1")
        XCTAssertEqual(audio.queue.map(\.id), ["E2", "A"] + before.map(\.id), "the first two fit; the third is left out")
        XCTAssertLessThanOrEqual(audio.queue.count, PlayerManager.maxQueueSyncItems)
    }

    func test_play_noRoom_playsNothing_andSaysUpNextIsFull() async {
        await playListenersEpisode()
        let before = fillers(PlayerManager.maxQueueSyncItems)
        audio.replaceQueue(before)

        let result = await runner().run(.play, list: list([episodeItem("E1"), episodeItem("E2")]))

        XCTAssertEqual(result, outcome(leftOut: 2))
        XCTAssertEqual(audio.currentItem?.id, "A", "nothing plays")
        XCTAssertEqual(audio.queue.map(\.id), before.map(\.id), "Up Next is untouched")
        XCTAssertEqual(savedListQueueAnnouncement(.play, result), "Up Next is full")
    }

    func test_neverRemovesExistingRows() async {
        let rows: [(name: String, mode: SavedListQueueRunner.Mode, queued: Int, alsoQueued: [String], expected: SavedListQueueRunner.Outcome)] = [
            ("Add with one row of room", .add, PlayerManager.maxQueueSyncItems - 1, [], outcome(added: 1, leftOut: 2)),
            ("Play with one row of room", .play, PlayerManager.maxQueueSyncItems - 1, [], outcome(added: 1, leftOut: 2, played: true)),
            ("Play with a full Up Next that holds the second item", .play, PlayerManager.maxQueueSyncItems - 1, ["E2"],
             outcome(alreadyThere: 1, leftOut: 2, played: true)),
        ]
        for scenario in rows {
            await playListenersEpisode()
            let before = fillers(scenario.queued) + scenario.alsoQueued.map { row($0) }
            audio.replaceQueue(before)

            let result = await runner().run(scenario.mode,
                                            list: list([episodeItem("E1"), episodeItem("E2"), episodeItem("E3")]))

            XCTAssertEqual(result, scenario.expected, scenario.name)
            let after = Set(heard)
            let lost = before.map(\.id).filter { !after.contains($0) }
            XCTAssertEqual(lost, [], "\(scenario.name): an existing row was removed to make room")
            XCTAssertLessThanOrEqual(audio.queue.count, PlayerManager.maxQueueSyncItems, scenario.name)
        }
    }

    // MARK: - Unsynced clips

    func test_unsyncedClipItem_triggersAPassBeforeQueueing() async throws {
        let rows: [(name: String, synced: Bool)] = [
            ("a clip item the server may not hold", false),
            ("a clip item this account already synced", true),
        ]
        for row in rows {
            audio.replaceQueue([])
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("saved-list-queue-runner-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let library = SavedListLibrary(store: SavedListFileStore(directory: directory))
            await library.load()
            let server = FakeListServer()
            let engine = SavedListSyncEngine(library: library, debounce: .zero)
            engine.gate = { [account] in (client: server, account: account, isCurrent: { true }) }
            player.savedListEngine = engine
            let moment = momentItem("m1")
            let draft = SavedListItemDraft(podcastUrl: moment.podcastUrl, episodeUrl: moment.episodeUrl,
                                           episodeGuid: moment.episodeGuid, title: moment.title,
                                           podcastTitle: moment.podcastTitle, artUrl: moment.artUrl, clip: moment.clip)
            let made = try library.create(name: "Mix", drafts: [draft])
            if let clip = moment.clip { server.clips[clip.id] = clip }
            final class Seen { var queueAtPass: [String]? }
            let seen = Seen()
            server.script(.fetchLists, .before { [audio] _ in seen.queueAtPass = audio?.queue.map(\.id) })
            var target = made
            if row.synced {
                target.bases[account] = SavedListBase(version: 1, name: "Mix", itemIds: made.items.map(\.id), appliedAt: .distantPast)
            }

            let result = await runner().run(.add, list: target)

            XCTAssertEqual(result, outcome(added: 1), row.name)
            XCTAssertEqual(audio.queue.map(\.id), ["ultra-moment:m1"], row.name)
            if row.synced {
                XCTAssertEqual(server.calls, [], "\(row.name): no pass")
            } else {
                XCTAssertEqual(server.count(.fetchLists), 1, "\(row.name): one pass")
                XCTAssertEqual(seen.queueAtPass, [], "\(row.name): the pass ran before the clip was queued")
            }
            await engine.waitUntilIdle()
            await library.flushPendingWrites()
            player.savedListEngine = nil
        }
    }

    // MARK: - Announcements

    func test_announcement_table() {
        let rows: [(mode: SavedListQueueRunner.Mode, outcome: SavedListQueueRunner.Outcome, expected: String?)] = [
            (.play, outcome(added: 3, played: true), nil),
            (.play, outcome(added: 1, unavailable: 1, leftOut: 2, played: true), nil),
            (.play, outcome(unavailable: 3), "Nothing here can be played"),
            (.play, outcome(), "Nothing here can be played"),
            (.play, outcome(leftOut: 2), "Up Next is full"),
            (.play, outcome(unavailable: 1, leftOut: 2), "Up Next is full"),
            (.add, outcome(added: 1), "Added 1 to Up Next"),
            (.add, outcome(added: 3), "Added 3 to Up Next"),
            (.add, outcome(added: 2, alreadyThere: 1), "Added 2 to Up Next"),
            (.add, outcome(alreadyThere: 2), "Already in Up Next"),
            (.add, outcome(added: 2, leftOut: 3), "Added 2 to Up Next. Up Next is full: 3 left out"),
            (.add, outcome(leftOut: 2), "Up Next is full: 2 left out"),
            (.add, outcome(added: 1, unavailable: 2), "Added 1 to Up Next. 2 can't be played"),
            (.add, outcome(unavailable: 1), "1 can't be played"),
            (.add, outcome(alreadyThere: 1, unavailable: 1, leftOut: 1),
             "Already in Up Next. Up Next is full: 1 left out. 1 can't be played"),
            (.add, outcome(), nil),
            // What Skip left out, after the added / already-there part and before the left-out / unavailable parts.
            (.add, outcome(added: 2, finished: 1), "Added 2 to Up Next. 1 already played"),
            (.add, outcome(finished: 3), "3 already played"),
            (.add, outcome(alreadyThere: 1, leftOut: 1, finished: 2), "Already in Up Next. 2 already played. Up Next is full: 1 left out"),
            (.add, outcome(added: 1, unavailable: 1, finished: 1), "Added 1 to Up Next. 1 already played. 1 can't be played"),
            (.play, outcome(finished: 2), "Everything here is already played"),
            (.play, outcome(unavailable: 1, finished: 2), "Nothing here can be played"),
            (.play, outcome(leftOut: 1, finished: 1), "Up Next is full"),
            (.play, outcome(added: 1, finished: 1, played: true), nil),
            // A first row placed (or already there) that the player refused to start: the player reported it.
            (.play, outcome(alreadyThere: 1, finished: 1), nil),
            (.play, outcome(added: 1, finished: 2), nil),
        ]
        for row in rows {
            XCTAssertEqual(savedListQueueAnnouncement(row.mode, row.outcome), row.expected, "\(row.mode) \(row.outcome)")
        }
    }

    // MARK: - The screen (read from source)

    /// The screen cannot be built in a test without the whole app behind it, so its wiring is pinned by reading the source (as
    /// `ClipAddTests` does for its menu); the interactive check is the controller's.
    func test_detailView_wiresTheHeaderAndEveryPlayableRowThroughTheRunner() throws {
        let url = SourceScanning.repoRoot(from: #filePath)
            .appendingPathComponent("YourPods/YourPods/Views/SavedLists/SavedListDetailView.swift")
        let text = String(SourceScanning.masked(try String(contentsOf: url, encoding: .utf8), keepStrings: true))
            .filter { !$0.isWhitespace }

        XCTAssertTrue(text.contains(#"Button{runQueue(.play)}label:{Label("Play",systemImage:"play.fill")"#), "header Play → .play")
        XCTAssertTrue(text.contains(#"Button{runQueue(.add)}label:{Label("AddtoUpNext",systemImage:"text.badge.plus")"#),
                      "header Add to Up Next → .add")
        XCTAssertFalse(text.contains(".disabled(true)"), "the header buttons are no longer drawn disabled for good")
        XCTAssertEqual(text.components(separatedBy: ".disabled(!canRun)").count - 1, 2,
                       "both header buttons are disabled while a run is out or no item can play")
        XCTAssertTrue(text.contains("letcanRun=!queueRunIsOut&&list.items.contains{SavedListItemState.of($0,canQueueClips:canQueueClips)==.playable}"))
        XCTAssertTrue(text.contains("letcanRun=state==.playable&&!queueRunIsOut"), "a row offers its actions only while it can play")
        XCTAssertTrue(text.contains("onPlay:canRun?{runQueue(.play,itemIds:[item.id])}:nil"), "a row's Play → .play with its id")
        XCTAssertTrue(text.contains("onAddToUpNext:canRun?{runQueue(.add,itemIds:[item.id])}:nil"),
                      "a row's Add to Up Next → .add with its id")
        XCTAssertTrue(text.contains("guard!queueRunIsOutelse{"), "a press that reaches a disabled control does nothing")
        XCTAssertTrue(text.contains("ifletannouncement=savedListQueueAnnouncement(mode,outcome){AccessibilityNotification.Announcement(announcement).post()"),
                      "VoiceOver hears the outcome")
    }

    // MARK: - The Pro client

    /// Wires a Pro client that records its writes, as the app does, with the launch pull cancelled. `skip` attaches a settings
    /// manager on its own suite with `playlistSkipFinished` set; nil attaches none (the default, Play Again).
    private func wireProClient(skip: Bool?) throws -> QueueAddSpy {
        let keys = Self.syncStateKeys
        keys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        addTeardownBlock { keys.forEach { UserDefaults.standard.removeObject(forKey: $0) } }
        let spy = QueueAddSpy()
        player.setSyncClient(spy, deviceId: "test-device")
        player.cancelInFlightPlaybackSync()
        player.settingsManager = nil
        if let skip {
            let suite = "SavedListQueueRunner.settings.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
            let settings = SettingsManager(defaults: defaults)
            settings.playlistSkipFinished = skip
            player.settingsManager = settings
        }
        XCTAssertFalse(player.queueWritesBlocked, "precondition: a Pro account that can write the queue")
        return spy
    }

    /// The `/queue/add` calls the run made, once all of them have gone out. A control add is enqueued in the playlist lane after
    /// the run; the lane sends one at a time in the order enqueued, so once the control is sent every earlier playlist add
    /// has been: a "no add" is then a real one, and the control proves the spy sees adds at all.
    private func addsAfterSettling(_ spy: QueueAddSpy, file: StaticString = #filePath, line: UInt = #line) async -> [QueueAddSpy.Add] {
        XCTAssertTrue(player.enqueueExternalItem(row("CONTROL"), playNext: false, playlistLane: true), "the control joins Up Next",
                      file: file, line: line)
        let control = url("CONTROL")
        await waitUntilAsync("the control add", file: file, line: line) { await spy.adds.contains { $0.episodeUrl == control } }
        let adds = await spy.adds
        XCTAssertEqual(adds.last?.episodeUrl, control, "the control is the last add", file: file, line: line)
        return adds.filter { $0.episodeUrl != control }
    }

    private func waitUntilAsync(_ what: String, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line,
                                _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() > deadline { XCTFail("timed out waiting for \(what)", file: file, line: line); return }
            await Task.yield()
        }
    }

    /// The sync state a push writes to `.standard` regardless of the queue's own suite; cleared as `ClipAddTests` clears it.
    private static let syncStateKeys = [
        "proQueueSyncCompleted", "proQueueVersion", "hasCompletedInitialQueuePull",
        "proQueueReadGated", "proQueueServerVerdict", "proSettingsReadGated",
        SettingsManager.proTierAccountKey, PlayerManager.proQueueSyncServerGuidsKey,
    ]

    /// A Pro client that records every `POST /queue/add` (in order, and how many were in flight at once), every
    /// `/playback/uncomplete` and every per-episode read, and answers a queue push as a Pro server does. It has no per-episode
    /// read until a test enables it.
    private actor QueueAddSpy: SyncClient {
        struct Add: Equatable {
            let episodeUrl: String
            let addToTop: Bool
        }
        /// How `getPlaybackState(episodeUrl:)` answers for an episode.
        enum Read { case noRow, row(completed: Bool?), fails }

        private(set) var adds: [Add] = []
        private(set) var uncompletes: [String] = []
        private(set) var reads: [String] = []
        private(set) var maxInFlight = 0
        private var inFlight = 0
        private var readsEnabled = false
        private var readAnswers: [String: Read] = [:]

        var supportsQueueSync: Bool { true }
        var supportsSettingsSync: Bool { false }
        var supportsPlaybackReconciliation: Bool { readsEnabled }

        func enableReads() { readsEnabled = true }
        private var holdsReads = false
        private var parkedReads: [CheckedContinuation<Void, Never>] = []
        var heldReads: Int { parkedReads.count }
        func holdReads() { holdsReads = true }
        func releaseReads() { holdsReads = false; parkedReads.forEach { $0.resume() }; parkedReads = [] }
        func answerRead(_ episodeUrl: String, _ answer: Read) { readAnswers[episodeUrl] = answer }

        func getPlaybackState(episodeUrl: String) async throws -> ProPlaybackState? {
            reads.append(episodeUrl)
            if holdsReads { await withCheckedContinuation { parkedReads.append($0) } }
            switch readAnswers[episodeUrl] ?? .noRow {
            case .noRow: return nil
            case .fails: throw URLError(.notConnectedToInternet)
            case .row(let completed):
                return ProPlaybackState(podcastUrl: "https://saved-list-queue-runner.invalid/feed.xml", episodeUrl: episodeUrl,
                                        episodeGuid: nil, positionSec: 0, durationSec: nil, title: nil, podcastTitle: nil,
                                        artUrl: nil, updatedAt: nil, nowPlaying: nil, completed: completed, hidden: nil,
                                        clientUpdatedAt: nil, version: nil)
            }
        }

        func uncompletePlayback(podcastUrl: String, episodeUrl: String, episodeGuid: String?, clientUpdatedAt: Date?) async throws {
            uncompletes.append(episodeUrl)
        }

        func getQueueWithVersion(declaration: QueueClipDeclaration?) async throws -> QueueSyncPullResult {
            QueueSyncPullResult(items: [], version: 10)
        }

        func syncQueue(items: [QueueSyncItem], baseVersion: Int64?, declaration: QueueClipDeclaration?) async throws -> QueueSyncResult {
            QueueSyncResult(items: items, droppedItems: [], version: 11)
        }

        func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
            try await syncQueue(items: items, baseVersion: nil, declaration: nil)
        }

        func getQueue() async throws -> [QueueSyncItem] { [] }

        @discardableResult
        func addToQueue(item: QueueSyncItem, addToTop: Bool) async throws -> Int? {
            adds.append(Add(episodeUrl: item.episodeUrl, addToTop: addToTop))
            inFlight += 1
            maxInFlight = max(maxInFlight, inFlight)
            defer { inFlight -= 1 }
            if holdsAdds { await withCheckedContinuation { parkedAdds.append($0) } }
            for _ in 0..<3 { await Task.yield() }
            events.append("add.landed \(item.episodeUrl)")
            return nil
        }

        /// What reached the server, in order: `add.landed <url>` and `sync nowPlaying=<flag> <url>`.
        private(set) var events: [String] = []
        private var holdsAdds = false
        private var parkedAdds: [CheckedContinuation<Void, Never>] = []
        var heldAdds: Int { parkedAdds.count }
        func holdAdds() { holdsAdds = true }
        func releaseAdds() { holdsAdds = false; parkedAdds.forEach { $0.resume() }; parkedAdds = [] }

        @discardableResult
        func syncPlayback(podcastUrl: String, episodeUrl: String, episodeGuid: String?,
                          positionSec: Double?, durationSec: Double?, nowPlaying: Bool?,
                          completed: Bool?, deviceId: String?, clientUpdatedAt: Date?,
                          baseVersion: Int64?, metadata: PlaybackRowMetadata?) async throws -> ProPlaybackSyncResponse? {
            events.append("sync nowPlaying=\(nowPlaying.map(String.init) ?? "nil") \(episodeUrl)")
            return nil
        }

        func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
        func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
            SubscriptionDelta(add: [], remove: [], timestamp: 0)
        }
        func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
        func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    }
}
