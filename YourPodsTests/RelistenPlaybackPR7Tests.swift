import XCTest
import SwiftData
@testable import YourPods

/// asecretcompany/yourpods-source PR #7 (Gerard Rodes, "Fix replaying completed episodes from Up Next"), ported to
/// main's APIs to find which explicit-play surfaces already follow its rules. For an EXPLICIT play:
/// - (a) a completed episode is un-played through the sync path: `PodcastManager.markEpisodeAsUnplayed`, which notes
///   the relisten and sends `/playback/uncomplete` (the local-only `markEpisodeAsUnplayedLocally` does neither);
/// - (b) it then starts at 0, not at its saved end;
/// - (c) an unfinished episode resumes from its saved position;
/// - (d) an explicit timestamp ("Play from 12:34") is kept, while the completed state is still cleared.
///
/// Each test drives one surface with the arguments its call site passes; the call site is named in the test's doc
/// comment. The view call sites are private, so a row mirrors the call rather than tapping the view: when a call site
/// changes, its mirror here changes with it. The queue-item surfaces (Up Next, CarPlay Up Next, Quick Actions, search
/// preview, the shared sheet) get the rule from `PlayerManager.playExplicitQueueItem`. Auto-advance, retries and sync
/// adoption are out of scope, as they are in the PR.
///
/// Not ported: the PR's `playEpisode(played, position: 3600)` → 0 row. It contradicts rule (d) on main, where the
/// Episode entry point carries deliberate timestamps (the detail sheet's Play from, transcript and chapter taps, Ultra),
/// and no main caller hands a completed episode its own end: the surfaces pass `EpisodePlayHelper.startPosition`,
/// `CarPlayService.resumePosition` or `isPlayed ? 0 : nil`. `test_detailSheetPlayFrom_…` pins the rule-(d) side.
@MainActor
final class RelistenPlaybackPR7Tests: XCTestCase {

    private let feed = "https://relisten-pr7.example.test/feed.xml"
    private let barrierGuid = "pr7-barrier"
    private let testProfileId = "test-relisten-pr7"

    private var originalActiveProfileId: String?
    private var originalSavedProfiles: Data?
    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcastManager: PodcastManager!
    private var audioFixture: AudioPersistenceFixture!
    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!
    private var spy: RelistenPR7SyncSpy!
    private var suppressionGate: PR7SuppressionGate!

    override func setUp() async throws {
        try await super.setUp()
        // A YourPods profile, as in `ReAddRelistenTests`: the un-play's server half is `/playback/uncomplete`.
        originalActiveProfileId = UserDefaults.standard.string(forKey: "activeProfileId")
        originalSavedProfiles = UserDefaults.standard.data(forKey: "serverProfiles")
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        var profiles = ServerProfile.loadSaved().filter { $0.id != testProfileId }
        profiles.append(ServerProfile(id: testProfileId, name: "PR 7 relisten",
            baseUrl: "https://relisten-pr7.example.test", username: "listener", profileType: .yourpodsPro))
        UserDefaults.standard.set(try JSONEncoder().encode(profiles), forKey: "serverProfiles")
        removeProfileState()

        container = try ModelContainer(for: Podcast.self, Episode.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        // Every listener play waits in discovery suppression; an armed gate parks one there.
        let gate = PR7SuppressionGate()
        suppressionGate = gate
        podcastManager = PodcastManager(modelContext: context, discoverySuppressionWillCommit: { await gate.hold() })
        podcastManager.settingsManager = SettingsManager()
        audioFixture = try AudioPersistenceFixture()
        audioManager = try await audioFixture.makeManager()
        playerManager = PlayerManager(audioManager: audioManager, migrationDefaults: audioFixture.defaults,
                                      allowsLaunchMigrations: false)
        playerManager.podcastManager = podcastManager
        // Production wires the player's client through PodcastManager.
        podcastManager.playerManager = playerManager
        spy = RelistenPR7SyncSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        // Let the launch pull finish before any row is seeded. On a YourPods profile it prunes every Up Next row whose
        // GUID is played here (`proFinishedUpNextIds`, PlayerManager.swift:3318-3322), and left running it raced the
        // Up Next row's own fence. Seeding afterwards models the state a played row is tapped in: between pulls.
        await playerManager.playbackSyncTask?.value
    }

    override func tearDown() async throws {
        suppressionGate?.open()
        await spy?.releaseUncompletes()
        audioManager?.stop()
        _ = try? await audioManager?.flushQueuePersistence()
        podcastManager?.episodeActionSync.clearActionMapAndConflicts()
        removeProfileState()
        UserDefaults.standard.set(originalActiveProfileId, forKey: "activeProfileId")
        UserDefaults.standard.set(originalSavedProfiles, forKey: "serverProfiles")
        try? audioFixture?.cleanUp()
        spy = nil
        suppressionGate = nil
        playerManager = nil
        audioManager = nil
        audioFixture = nil
        podcastManager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func removeProfileState() {
        for key in ["subscriptionUrls_\(testProfileId)", "lastEpisodeActionSync_\(testProfileId)",
                    "pendingUncompletes_\(testProfileId)"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        for url in [EpisodeActionSyncService.actionMapFileURL(forProfile: testProfileId),
                    EpisodeActionSyncService.completionOutboxFileURL(forProfile: testProfileId),
                    PlaybackBaselineStore.fileURL(forProfile: testProfileId),
                    PlaybackBaselineStore.sharedStopsFileURL,
                    PlaybackBaselineStore.sharedDismissedFileURL] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Fixture helpers

    private typealias Row = (guid: String, isPlayed: Bool, listenedSeconds: Int)

    /// One followed show holding `rows`, plus a played barrier episode (see `observePlay`). The first row is the newest.
    @discardableResult
    private func insertShow(_ rows: [Row], feed: String? = nil) -> Podcast {
        let feedURL = feed ?? self.feed
        let podcast = Podcast(url: feedURL, title: "PR 7 Show")
        context.insert(podcast)
        let newest = Date(timeIntervalSince1970: 1_800_000_000)
        for (index, row) in (rows + [(barrierGuid, true, 3600)]).enumerated() {
            let episode = Episode(guid: row.guid, title: "Episode \(row.guid)",
                audioUrl: Self.audioURL(row.guid, feed: feedURL),
                pubDate: newest.addingTimeInterval(TimeInterval(-86_400 * index)),
                durationSeconds: 3600, podcast: podcast)
            episode.isPlayed = row.isPlayed
            episode.listenedSeconds = row.listenedSeconds
            context.insert(episode)
        }
        try! context.save()
        podcastManager.associateWithCurrentProfile(url: podcast.url)
        podcastManager.loadSubscriptions()
        return podcast
    }

    private static func audioURL(_ guid: String, feed: String) -> String {
        "\(feed.replacingOccurrences(of: "/feed.xml", with: ""))/\(guid).mp3"
    }

    private func episode(_ guid: String, feed: String? = nil) -> Episode {
        let feedURL = feed ?? self.feed
        let descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })
        let match = (try? context.fetch(descriptor))?.first { $0.podcast?.url == feedURL }
        return match!
    }

    private struct Observed {
        let adopted: Bool
        let actionFailed: Bool
        /// The engine's position when it adopted the episode: the seek target (`currentPosition` is set just before
        /// `currentItem` in `AudioManager.playEpisode`).
        let startPosition: TimeInterval?
        let loadedItemIsPlayed: Bool?
        /// Guids that reached `/playback/uncomplete`, the barrier's own excluded.
        let uncompletedGuids: [String]
    }

    /// Starts a play, reads the engine at adoption, stops it, then un-plays the barrier episode and waits for its
    /// `/playback/uncomplete`. Every un-complete is dispatched FIFO from the main actor, so once the barrier's has
    /// landed, any the play dispatched has landed too: "none was sent" is an observation, not a race.
    private func observePlay(of guid: String, in feed: String? = nil,
                             _ start: () -> Task<Void, Never>?) async -> Observed {
        let feedURL = feed ?? self.feed
        let task = start()
        @MainActor func isLoaded() -> Bool {
            audioManager.currentItem?.id == guid && audioManager.currentItem?.podcastUrl == feedURL
        }
        let deadline = Date().addingTimeInterval(10)
        while !isLoaded(), !playerManager.listenerActionFailed, Date() < deadline {
            await Task.yield()
        }
        let adopted = isLoaded()
        let startPosition = adopted ? audioManager.currentPosition : nil
        let loadedItemIsPlayed = adopted ? audioManager.currentItem?.isPlayed : nil
        let actionFailed = playerManager.listenerActionFailed
        audioManager.stop()
        await task?.value

        let barrierLanded = expectation(description: "the barrier's /playback/uncomplete landed")
        await spy.setUncompleteFulfillment(barrierLanded, forGuid: barrierGuid)
        podcastManager.markEpisodeAsUnplayed(podcastUrl: feedURL, episodeGuid: barrierGuid)
        await fulfillment(of: [barrierLanded], timeout: 5)
        let uncompleted = await spy.uncompleteGuids.filter { $0 != barrierGuid }
        return Observed(adopted: adopted, actionFailed: actionFailed, startPosition: startPosition,
                        loadedItemIsPlayed: loadedItemIsPlayed, uncompletedGuids: uncompleted)
    }

    private func drain(_ task: Task<Bool, Never>?) -> Task<Void, Never>? {
        task.map { task in Task { _ = await task.value } }
    }

    /// Waits for the armed gate to park a tap inside its discovery-suppression await, runs `during` there, then lets
    /// the tap go on.
    @discardableResult
    private func duringSuppression(_ during: () -> Void, file: StaticString = #filePath, line: UInt = #line) async -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while !suppressionGate.parked, Date() < deadline { await Task.yield() }
        guard suppressionGate.parked else {
            XCTFail("harness: the tap never reached discovery suppression", file: file, line: line)
            suppressionGate.open()
            return false
        }
        during()
        suppressionGate.open()
        return true
    }

    /// A completion applied to the library row behind the listener's back: another device's finish, pulled.
    private func markPlayedBehindTheTap(_ guid: String) {
        let row = episode(guid)
        row.isPlayed = true
        XCTAssertTrue(context.safeSave(), "harness: the pulled completion must save")
    }

    /// Mirrors CarPlay Up Next's `playQueueItem(tappedId:fallback:)` (CarPlayService.swift:1336-1361): the row
    /// resolved against the live queue, then `playExplicitQueueItem(live, preserveCurrent: true)`, with no fence.
    private func carPlayUpNextTap(_ row: QueueItem) -> Task<Void, Never>? {
        let live = CarPlayService.resolveQueueItemForTap(id: row.id, in: audioManager.queue, fallback: row)
        return drain(playerManager.playExplicitQueueItem(live, preserveCurrent: true))
    }

    /// Mirrors `UpNextQueueRow.play()` (QueueView.swift:674-679): the row's tap (`onActivate: play`, :701), its
    /// context-menu Play (:702-706) and its VoiceOver "Play" action (:762) all run this one body. It passes no
    /// position: the row's own saved position is a resume, which `playExplicitQueueItem` decides.
    private func upNextRowPlay(_ item: QueueItem) -> Task<Void, Never>? {
        let player = playerManager!
        guard let live = player.queue.first(where: { $0.matchesExactSource(item) }) else { return nil }
        return drain(player.playExplicitQueueItem(live, preserveCurrent: true,
            requiringCurrentRequest: { player.queue.contains { $0.matchesExactSource(live) } }))
    }

    /// Mirrors Home's Quick Actions `.playTopOfQueue` (QuickActionsSection.swift:143-160): with nothing loaded, the
    /// head of Up Next through the same entry point as the row's tap, fenced on nothing having loaded meanwhile.
    private func quickActionPlayTopOfQueue() -> Task<Void, Never>? {
        let player = playerManager!
        guard let next = player.queue.first, !next.isClipRow else { return nil }
        return drain(player.playExplicitQueueItem(next, preserveCurrent: true, requiringCurrentRequest: {
            player.audioManager.currentItem == nil && player.queue.first?.matchesExactSource(next) == true
        }))
    }

    // MARK: - Assertions, one per rule

    private func assertHarness(_ o: Observed, _ surface: String, file: StaticString, line: UInt) -> Bool {
        XCTAssertFalse(o.actionFailed, "[\(surface)] harness: the listener action was refused", file: file, line: line)
        XCTAssertTrue(o.adopted, "[\(surface)] harness: the engine never adopted the episode", file: file, line: line)
        return o.adopted && !o.actionFailed
    }

    /// Rules (a) and (b), or (a) and (d) when `start` is a deliberate timestamp.
    private func assertRelisten(_ o: Observed, _ episode: Episode, startsAt start: TimeInterval, _ surface: String,
                                file: StaticString = #filePath, line: UInt = #line) {
        guard assertHarness(o, surface, file: file, line: line) else { return }
        XCTAssertFalse(episode.isPlayed,
            "[\(surface)] (a-local) an explicit play of a completed episode must un-play it", file: file, line: line)
        XCTAssertEqual(episode.listenedSeconds, 0,
            "[\(surface)] (a-local) the un-play must reset its saved position", file: file, line: line)
        XCTAssertTrue(podcastManager.episodeActionSync.hasRecentLocalRelisten(guid: episode.guid, audioUrl: episode.audioUrl),
            "[\(surface)] (a-sync) the un-play must go through markEpisodeAsUnplayed, which notes the relisten",
            file: file, line: line)
        XCTAssertEqual(o.uncompletedGuids, [episode.guid],
            "[\(surface)] (a-sync) exactly one /playback/uncomplete must reach the server", file: file, line: line)
        XCTAssertEqual(o.loadedItemIsPlayed, false,
            "[\(surface)] (a) the loaded item must not carry isPlayed into now-playing pushes", file: file, line: line)
        let rule = start == 0 ? "(b) a relisten must start at 0, not at the saved end" : "(d) the explicit timestamp must be kept"
        XCTAssertEqual(o.startPosition, start, "[\(surface)] \(rule)", file: file, line: line)
    }

    /// Rule (c), and no un-play of an episode that was never completed.
    private func assertResume(_ o: Observed, _ episode: Episode, from saved: Int, _ surface: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        guard assertHarness(o, surface, file: file, line: line) else { return }
        XCTAssertEqual(o.startPosition, TimeInterval(saved),
            "[\(surface)] (c) an unfinished episode must resume from its saved position", file: file, line: line)
        XCTAssertFalse(episode.isPlayed, "[\(surface)] (c) it stays unplayed", file: file, line: line)
        XCTAssertEqual(episode.listenedSeconds, saved,
            "[\(surface)] (c) its saved position must not be reset", file: file, line: line)
        XCTAssertEqual(o.uncompletedGuids, [],
            "[\(surface)] (c) an unfinished episode must send no /playback/uncomplete", file: file, line: line)
    }

    // MARK: - Library and podcast episode rows

    /// LibraryEpisodeListView.swift:194 (and PodcastDetailView.swift:693, AllRecentEpisodesView.swift:96,
    /// EpisodePreviewSection.swift:198, DownloadsView.swift:319): `playEpisode(episode, position:
    /// EpisodePlayHelper.startPosition(isPlayed: episode.isPlayed))`.
    func test_libraryRow_completedEpisode_relistensFromZero() async {
        insertShow([("lib-done", true, 3600)])
        let target = episode("lib-done")
        let o = await observePlay(of: target.guid) {
            playerManager.playEpisode(target, position: EpisodePlayHelper.startPosition(isPlayed: target.isPlayed))
        }
        assertRelisten(o, target, startsAt: 0, "library row")
    }

    func test_libraryRow_unfinishedEpisode_resumes() async {
        insertShow([("lib-part", false, 900)])
        let target = episode("lib-part")
        let o = await observePlay(of: target.guid) {
            playerManager.playEpisode(target, position: EpisodePlayHelper.startPosition(isPlayed: target.isPlayed))
        }
        assertResume(o, target, from: 900, "library row")
    }

    /// RecentlyUpdatedSection.swift:170 and the Control Center media suggestion (YourPodsApp.swift:1349):
    /// `playEpisode(episode)` with no position. The QueueItem is built before the un-play, so this is the row that
    /// checks `QueueItem.from(episode:)` zeroes a completed episode's position (QueueItem.swift:412).
    func test_nilPositionPlay_completedEpisode_relistensFromZero() async {
        insertShow([("recent-done", true, 3600)])
        let target = episode("recent-done")
        let o = await observePlay(of: target.guid) { playerManager.playEpisode(target) }
        assertRelisten(o, target, startsAt: 0, "playEpisode, no position")
    }

    // MARK: - Episode detail sheet

    /// EpisodeDetailSheet.swift:174 (Replay Episode, :781-786): `playEpisode(episode, position: isPlayed ? 0 : nil)`.
    func test_detailSheetReplay_completedEpisode_relistensFromZero() async {
        insertShow([("sheet-done", true, 3600)])
        let target = episode("sheet-done")
        let o = await observePlay(of: target.guid) {
            playerManager.playEpisode(target, position: target.isPlayed ? 0 : nil, settingsOverride: nil)
        }
        assertRelisten(o, target, startsAt: 0, "detail sheet Replay")
    }

    /// EpisodeDetailSheet.swift:191-199 (`playFromTimestamp`, the "Play from 12:34" button a known shared episode's deep
    /// link opens, DeepLinkRouter.swift:52-53) and :180-183 (a transcript or chapter tap): `playEpisode(episode,
    /// position: target)`. Rule (d) on the Episode path — the reason the PR's "explicit end position → 0" row is not
    /// ported.
    func test_detailSheetPlayFrom_completedEpisode_keepsTimestampAndUnplays() async {
        insertShow([("sheet-from", true, 3600)])
        let target = episode("sheet-from")
        XCTAssertTrue(PlayFromOffer.isOffered(seconds: 754, durationSeconds: target.durationSeconds),
                      "precondition: the sheet offers Play from 12:34")
        let o = await observePlay(of: target.guid) {
            playerManager.playEpisode(target, position: TimeInterval(754), settingsOverride: nil)
        }
        assertRelisten(o, target, startsAt: 754, "detail sheet Play from")
    }

    // MARK: - Up Next row: tap, context-menu Play, VoiceOver Play

    /// The PR's own scenario, as injected state: a queue row still holding the end position after its episode was
    /// completed.
    func test_upNextRow_staleRowOfCompletedEpisode_relistensFromZero() async throws {
        insertShow([("upnext-stale", true, 3600)])
        let target = episode("upnext-stale")
        let row = try XCTUnwrap(QueueItem.from(episode: target, positionSeconds: 3600))
        audioManager.appendToQueue([row])
        let o = await observePlay(of: target.guid) { upNextRowPlay(row) }
        assertRelisten(o, target, startsAt: 0, "Up Next row, stale row")
    }

    /// The same gap, built from production calls only: Add to Queue on an episode paused 10 s from its end, then the
    /// library's Mark Played (LibraryEpisodeListView.swift:216 → `PodcastManager.markEpisodeAsPlayed`, which leaves the
    /// Up Next row in place; only a later Pro or gPodder sync prunes it, and Vault never does), then a tap on the row.
    func test_upNextRow_markedPlayedWhileQueued_relistensFromZero() async throws {
        insertShow([("upnext-marked", false, 3590)])
        let target = episode("upnext-marked")
        playerManager.addToQueue(target)
        podcastManager.markEpisodeAsPlayed(podcastUrl: feed, episodeGuid: target.guid)
        XCTAssertTrue(target.isPlayed, "precondition: Mark Played completed the episode")
        let row = try XCTUnwrap(audioManager.queue.first { $0.id == target.guid },
                                "precondition: Mark Played left the episode in Up Next")
        XCTAssertEqual(row.positionSeconds, 3590, "precondition: the row keeps the position it was queued with")
        let o = await observePlay(of: target.guid) { upNextRowPlay(row) }
        assertRelisten(o, target, startsAt: 0, "Up Next row, marked played while queued")
    }

    func test_upNextRow_unfinishedEpisode_resumes() async throws {
        insertShow([("upnext-part", false, 900)])
        let target = episode("upnext-part")
        let row = try XCTUnwrap(QueueItem.from(episode: target))
        audioManager.appendToQueue([row])
        let o = await observePlay(of: target.guid) { upNextRowPlay(row) }
        assertResume(o, target, from: 900, "Up Next row")
    }

    /// The PR's GUID-collision row: a completed episode in another feed with the same GUID must not turn an
    /// unfinished queue row into a relisten. It guards the exact feed + GUID lookup in `playExplicitQueueItem`.
    func test_upNextRow_sameGuidInAnotherFeed_doesNotFalseRelisten() async throws {
        let otherFeed = "https://relisten-pr7-mirror.example.test/feed.xml"
        insertShow([("pr7-shared-guid", true, 3600)], feed: otherFeed)
        insertShow([("pr7-shared-guid", false, 900)])
        let completedTwin = episode("pr7-shared-guid", feed: otherFeed)
        let target = episode("pr7-shared-guid")
        let row = try XCTUnwrap(QueueItem.from(episode: target))
        audioManager.appendToQueue([row])
        let o = await observePlay(of: target.guid) { upNextRowPlay(row) }
        guard assertHarness(o, "Up Next row, same GUID", file: #filePath, line: #line) else { return }
        XCTAssertEqual(o.startPosition, 900, "[Up Next row, same GUID] (c) the unfinished row must resume")
        XCTAssertFalse(target.isPlayed, "[Up Next row, same GUID] (c) the tapped episode stays unplayed")
        XCTAssertEqual(target.listenedSeconds, 900, "[Up Next row, same GUID] (c) its position is kept")
        XCTAssertTrue(completedTwin.isPlayed, "[Up Next row, same GUID] the other feed's episode stays completed")
        XCTAssertEqual(o.uncompletedGuids, [], "[Up Next row, same GUID] no /playback/uncomplete may be sent")
    }

    // MARK: - CarPlay

    /// CarPlayService.swift:996-1004 and :1165-1171 (Recent and podcast episode lists) → `playEpisode(_:from:)`
    /// (:1310-1319): `playEpisode(live, position: CarPlayService.resumePosition(for: live))`.
    func test_carPlayEpisodeList_completedEpisode_relistensFromZero() async throws {
        insertShow([("cp-list-done", true, 3600)])
        let live = try XCTUnwrap(podcastManager.subscribedEpisode(feedURL: feed, guid: "cp-list-done"))
        let o = await observePlay(of: live.guid) {
            playerManager.playEpisode(live, position: CarPlayService.resumePosition(for: live))
        }
        assertRelisten(o, live, startsAt: 0, "CarPlay episode list")
    }

    func test_carPlayEpisodeList_unfinishedEpisode_resumes() async throws {
        insertShow([("cp-list-part", false, 900)])
        let live = try XCTUnwrap(podcastManager.subscribedEpisode(feedURL: feed, guid: "cp-list-part"))
        let o = await observePlay(of: live.guid) {
            playerManager.playEpisode(live, position: CarPlayService.resumePosition(for: live))
        }
        assertResume(o, live, from: 900, "CarPlay episode list")
    }

    /// CarPlay Up Next, through `carPlayUpNextTap`.
    func test_carPlayUpNext_staleRowOfCompletedEpisode_relistensFromZero() async throws {
        insertShow([("cp-queue-stale", true, 3600)])
        let target = episode("cp-queue-stale")
        let row = try XCTUnwrap(QueueItem.from(episode: target, positionSeconds: 3600))
        audioManager.appendToQueue([row])
        let o = await observePlay(of: target.guid) { carPlayUpNextTap(row) }
        assertRelisten(o, target, startsAt: 0, "CarPlay Up Next")
    }

    func test_carPlayUpNext_unfinishedEpisode_resumes() async throws {
        insertShow([("cp-queue-part", false, 900)])
        let target = episode("cp-queue-part")
        let row = try XCTUnwrap(QueueItem.from(episode: target))
        audioManager.appendToQueue([row])
        let o = await observePlay(of: target.guid) { carPlayUpNextTap(row) }
        assertResume(o, target, from: 900, "CarPlay Up Next")
    }

    /// A relisten marks the episode interacted, as `prepareExplicitPlayback` does. A row that
    /// reached Up Next without this device touching the episode (a synced queue row), then finished elsewhere, must
    /// not re-enter Recently Updated (`!isPlayed && !isInteracted`) once the relisten un-plays it.
    func test_upNextRow_relistenOfAnUntouchedEpisode_marksItInteracted_soItStaysOutOfRecentlyUpdated() async throws {
        insertShow([("upnext-untouched", true, 3600)])
        let target = episode("upnext-untouched")
        let row = try XCTUnwrap(QueueItem.from(episode: target, positionSeconds: 3600))
        audioManager.appendToQueue([row])
        XCTAssertFalse(target.isInteracted, "precondition: this device never touched the episode")
        let o = await observePlay(of: target.guid) { upNextRowPlay(row) }
        assertRelisten(o, target, startsAt: 0, "Up Next row, untouched episode")
        XCTAssertTrue(target.isInteracted,
            "[Up Next row, untouched episode] the relisten must mark the episode interacted, as the Episode path does")
        // Home's call (RecentlyUpdatedSection.recentFilterResult), with `now` inside the episode's 3-month window.
        let recent = RecentlyUpdatedFilter.filter(
            episodes: podcastManager.subscriptions.flatMap { $0.episodes },
            limit: 50,
            isHidden: { self.podcastManager.episodeActionSync.isHidden(guid: $0.guid) },
            now: try XCTUnwrap(target.pubDate))
        XCTAssertFalse(recent.episodes.contains { $0.guid == target.guid },
            "[Up Next row, untouched episode] a relistened episode must not re-enter Recently Updated")
    }

    // MARK: - Played state is the tap's

    /// The played state is read at the tap, as the Episode path reads it. A completion that lands while the
    /// tap waits in discovery suppression (another device's finish, applied by a pull) is not a relisten the listener
    /// chose: it stays, and no `/playback/uncomplete` undoes it. CarPlay Up Next has no fence to end the tap instead.
    func test_carPlayUpNext_completionLandingDuringTheTap_isNotUnplayed() async throws {
        insertShow([("cp-race", false, 900)])
        let target = episode("cp-race")
        let row = try XCTUnwrap(QueueItem.from(episode: target))
        audioManager.appendToQueue([row])
        suppressionGate.arm()
        let o = await observePlay(of: target.guid) {
            let tap = carPlayUpNextTap(row)
            return Task {
                await self.duringSuppression { self.markPlayedBehindTheTap("cp-race") }
                await tap?.value
            }
        }
        guard assertHarness(o, "CarPlay Up Next, completion during the tap", file: #filePath, line: #line) else { return }
        XCTAssertTrue(target.isPlayed,
            "[CarPlay Up Next, completion during the tap] the finish that landed after the tap must stay")
        XCTAssertFalse(podcastManager.episodeActionSync.hasRecentLocalRelisten(guid: target.guid, audioUrl: target.audioUrl),
            "[CarPlay Up Next, completion during the tap] no relisten may be noted")
        XCTAssertEqual(o.uncompletedGuids, [],
            "[CarPlay Up Next, completion during the tap] no /playback/uncomplete may undo another device's finish")
    }

    /// A tap superseded while it waits in discovery suppression un-plays nothing. A second play takes the listener
    /// selection during the first tap's await; the first tap's completed episode stays completed, with its position.
    func test_upNextRow_tapSupersededDuringItsAwait_unplaysNothing() async throws {
        insertShow([("upnext-superseded", true, 3600), ("upnext-second", false, 900)])
        let superseded = episode("upnext-superseded")
        let row = try XCTUnwrap(QueueItem.from(episode: superseded, positionSeconds: 3600))
        audioManager.appendToQueue([row])
        suppressionGate.arm()
        let o = await observePlay(of: "upnext-second") {
            let first = upNextRowPlay(row)
            return Task {
                var second: Task<Void, Never>?
                await self.duringSuppression { second = self.playerManager.playEpisode(self.episode("upnext-second")) }
                await first?.value
                await second?.value
            }
        }
        guard assertHarness(o, "superseded Up Next tap", file: #filePath, line: #line) else { return }
        XCTAssertTrue(superseded.isPlayed, "[superseded Up Next tap] the superseded tap must not un-play its episode")
        XCTAssertEqual(superseded.listenedSeconds, 3600, "[superseded Up Next tap] its saved position is untouched")
        XCTAssertFalse(podcastManager.episodeActionSync.hasRecentLocalRelisten(guid: superseded.guid,
                                                                              audioUrl: superseded.audioUrl),
            "[superseded Up Next tap] no relisten may be noted")
        XCTAssertEqual(o.uncompletedGuids, [], "[superseded Up Next tap] no /playback/uncomplete may be sent")
    }

    /// The un-complete is fenced before the load can push. The un-play runs before the engine
    /// call, so by the time the engine adopts the episode its `/playback/uncomplete` is registered as a relisten write,
    /// and every playback push for the episode waits for it to land (`pushPlaybackWithCAS`). The write is held in
    /// flight here so the fence is observable at adoption.
    func test_upNextRow_relisten_isFencedBeforeTheLoadCanPush() async throws {
        insertShow([("upnext-fence", true, 3600)])
        let target = episode("upnext-fence")
        let audioURL = try XCTUnwrap(target.audioUrl)
        let row = try XCTUnwrap(QueueItem.from(episode: target, positionSeconds: 3600))
        audioManager.appendToQueue([row])
        await spy.setHoldUncompletes(true)
        let tap = upNextRowPlay(row)
        let deadline = Date().addingTimeInterval(10)
        while audioManager.currentItem?.id != target.guid, !playerManager.listenerActionFailed, Date() < deadline {
            await Task.yield()
        }
        XCTAssertEqual(audioManager.currentItem?.id, target.guid, "harness: the engine adopts the episode")
        XCTAssertTrue(playerManager.hasPendingRelistenWrite(episodeUrl: audioURL),
            "[Up Next row, fence] the un-complete must be fenced when the load adopts the episode, before it can push")
        audioManager.stop()
        await spy.releaseUncompletes()
        await tap?.value
        let uncompleted = await spy.uncompleteGuids
        XCTAssertEqual(uncompleted, [target.guid], "[Up Next row, fence] control: the held un-complete was the relisten's")
    }

    // MARK: - Quick Actions: Play top of Up Next

    /// The Up Next head as Quick Actions plays it, holding the end position of an episode completed since it was queued.
    func test_quickActionPlayTopOfQueue_staleRowOfCompletedEpisode_relistensFromZero() async throws {
        insertShow([("qa-stale", true, 3600)])
        let target = episode("qa-stale")
        let row = try XCTUnwrap(QueueItem.from(episode: target, positionSeconds: 3600))
        audioManager.appendToQueue([row])
        XCTAssertNil(audioManager.currentItem, "precondition: Quick Actions offers Play only with nothing loaded")
        let o = await observePlay(of: target.guid) { quickActionPlayTopOfQueue() }
        assertRelisten(o, target, startsAt: 0, "Quick Actions play top of Up Next")
    }

    func test_quickActionPlayTopOfQueue_unfinishedEpisode_resumes() async throws {
        insertShow([("qa-part", false, 900)])
        let target = episode("qa-part")
        let row = try XCTUnwrap(QueueItem.from(episode: target))
        audioManager.appendToQueue([row])
        XCTAssertNil(audioManager.currentItem, "precondition: Quick Actions offers Play only with nothing loaded")
        let o = await observePlay(of: target.guid) { quickActionPlayTopOfQueue() }
        assertResume(o, target, from: 900, "Quick Actions play top of Up Next")
    }

    // MARK: - Siri / App Intents

    /// SiriIntentHandler.swift:254-296 (`.playEpisode`, the OS 27 audio intent at PlaybackIntents.swift:400):
    /// `PlaybackEpisodeResolver.playbackSnapshot` → `PlayerManager.playResolvedEpisode`.
    func test_siriPlayEpisode_completedEpisode_relistensFromZero() async throws {
        insertShow([("siri-ep-done", true, 3600)])
        let target = episode("siri-ep-done")
        let resolved = try await PlaybackEpisodeResolver(container: container)
            .playbackSnapshot(for: PlaybackEpisodeIdentity(feedURL: feed, guid: target.guid))
        let snapshot = try XCTUnwrap(resolved, "precondition: the resolver projects the library episode")
        let o = await observePlay(of: target.guid) {
            Task { _ = await playerManager.playResolvedEpisode(snapshot) }
        }
        assertRelisten(o, target, startsAt: 0, "Siri play episode")
    }

    func test_siriPlayEpisode_unfinishedEpisode_resumes() async throws {
        insertShow([("siri-ep-part", false, 900)])
        let target = episode("siri-ep-part")
        let resolved = try await PlaybackEpisodeResolver(container: container)
            .playbackSnapshot(for: PlaybackEpisodeIdentity(feedURL: feed, guid: target.guid))
        let snapshot = try XCTUnwrap(resolved, "precondition: the resolver projects the library episode")
        let o = await observePlay(of: target.guid) {
            Task { _ = await playerManager.playResolvedEpisode(snapshot) }
        }
        assertResume(o, target, from: 900, "Siri play episode")
    }

    /// SiriIntentHandler.swift:232-247 (`.playPodcast`): the newest playable episode, then `playEpisodeAwaitingLoad`.
    func test_siriPlayPodcast_completedLatestEpisode_relistensFromZero() async throws {
        let podcast = insertShow([("siri-pod-done", true, 3600)])
        let latest = try XCTUnwrap(SiriLibraryReads.latestPlayableEpisode(of: podcast))
        XCTAssertEqual(latest.guid, "siri-pod-done", "precondition: Siri picks the completed episode as the newest")
        let o = await observePlay(of: latest.guid) {
            Task { _ = await playerManager.playEpisodeAwaitingLoad(latest) }
        }
        assertRelisten(o, latest, startsAt: 0, "Siri play podcast")
    }

    // MARK: - Search preview streaming

    /// PodcastSearchView.swift:778-781 (`PodcastPreviewSheet.streamEpisode`), on a show the listener follows: the
    /// preview sheet opens for any search result (PodcastSearchView.swift:90). It starts at 0 only because
    /// `PreviewEpisode.makeQueueItem` builds every item at 0 (:893).
    func test_searchPreview_completedLibraryEpisode_unplaysAndStartsAtZero() async {
        insertShow([("search-done", true, 3600)])
        let target = episode("search-done")
        let preview = PreviewEpisode(guid: target.guid, title: target.title, pubDate: target.pubDate, description: nil,
            audioUrl: target.audioUrl, imageUrl: nil, durationSeconds: 3600, chaptersUrl: nil, transcriptUrl: nil)
        let result = PodcastSearchResult(title: "PR 7 Show", feedUrl: feed, artworkUrl: nil, author: nil, genre: nil,
                                         description: nil, websiteUrl: nil)
        let o = await observePlay(of: target.guid) {
            let tempItem = playerManager.preparedExternalItem(
                preview.makeQueueItem(audioUrl: target.audioUrl!, podcast: result))
            return drain(playerManager.playExplicitQueueItem(tempItem))
        }
        assertRelisten(o, target, startsAt: 0, "search preview")
    }

    // MARK: - Shared-episode sheet

    /// SharedEpisodePreviewSheet.swift:124-131 (`play(from:)`), the sheet for a show the listener does not follow
    /// (DeepLinkRouter.swift:46-64): `playExplicitQueueItem(preparedExternalItem(shared.toQueueItem(positionSeconds:
    /// t)), explicitPosition: t, preserveCurrent: false)`.
    func test_sharedSheet_playFrom_unfollowedShow_keepsTimestamp() async {
        insertShow([])   // the barrier's show; the shared episode's show is not followed
        let elsewhere = "https://relisten-pr7-elsewhere.example.test/feed.xml"
        let shared = SharedEpisode(guid: "shared-new", title: "Shared", podcastTitle: "Elsewhere", podcastAuthor: nil,
            audioUrl: Self.audioURL("shared-new", feed: elsewhere), feedUrl: elsewhere, artworkUrl: nil,
            durationSeconds: 3600, episodeDescription: nil, startSec: 754, pubDate: nil)
        let o = await observePlay(of: shared.guid, in: elsewhere) {
            let item = playerManager.preparedExternalItem(shared.toQueueItem(positionSeconds: 754))
            return drain(playerManager.playExplicitQueueItem(item, explicitPosition: TimeInterval(754),
                                                             preserveCurrent: false))
        }
        guard assertHarness(o, "shared sheet Play from", file: #filePath, line: #line) else { return }
        XCTAssertEqual(o.startPosition, 754, "[shared sheet Play from] (d) the explicit timestamp must be kept")
        XCTAssertEqual(o.uncompletedGuids, [], "[shared sheet Play from] nothing to un-play for an unknown episode")
    }

    /// The PR's `honorsExplicitUserPosition` row through the same sheet call, for an episode the library holds as
    /// completed. Main routes a FOLLOWED show's link to the detail sheet instead (`.knownEpisode`), so this sheet sees
    /// a library episode only when the listener follows the show from inside it (its Follow Show button) before
    /// pressing Play from.
    func test_sharedSheet_playFrom_completedLibraryEpisode_keepsTimestampAndUnplays() async {
        insertShow([("shared-done", true, 3600)])
        let target = episode("shared-done")
        let shared = SharedEpisode(guid: target.guid, title: target.title, podcastTitle: "PR 7 Show", podcastAuthor: nil,
            audioUrl: target.audioUrl!, feedUrl: feed, artworkUrl: nil, durationSeconds: 3600, episodeDescription: nil,
            startSec: 754, pubDate: nil)
        let o = await observePlay(of: target.guid) {
            let item = playerManager.preparedExternalItem(shared.toQueueItem(positionSeconds: 754))
            return drain(playerManager.playExplicitQueueItem(item, explicitPosition: TimeInterval(754),
                                                             preserveCurrent: false))
        }
        assertRelisten(o, target, startsAt: 754, "shared sheet Play from, library episode")
    }
}

/// Parks the next listener discovery suppression, once per `arm()`, so a test can act inside a tap's await.
@MainActor
private final class PR7SuppressionGate {
    private var armed = false
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var parked = false

    func arm() { armed = true }

    func hold() async {
        guard armed else { return }
        armed = false
        parked = true
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        continuation?.resume()
        continuation = nil
    }
}

/// Records `/playback/uncomplete`. Everything else answers as an empty server.
private actor RelistenPR7SyncSpy: SyncClient {
    var uncompleteGuids: [String] = []
    private var uncompleteExpectation: XCTestExpectation?
    private var uncompleteExpectationGuid: String?
    private var holdUncompletes = false
    private var heldUncompletes: [CheckedContinuation<Void, Never>] = []

    /// While set, every `/playback/uncomplete` stays in flight until `releaseUncompletes()`.
    func setHoldUncompletes(_ hold: Bool) { holdUncompletes = hold }
    func releaseUncompletes() {
        holdUncompletes = false
        heldUncompletes.forEach { $0.resume() }
        heldUncompletes.removeAll()
    }

    func setUncompleteFulfillment(_ exp: XCTestExpectation, forGuid guid: String) {
        uncompleteExpectation = exp
        uncompleteExpectationGuid = guid
    }

    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { false }
    var supportsPlaybackReconciliation: Bool { false }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        QueueSyncResult(items: [], droppedItems: [])
    }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    func deleteQueueItem(episodeUrl: String) async throws {}
    func addToQueue(item: QueueSyncItem, addToTop: Bool) async throws -> Int? { nil }

    func uncompletePlayback(podcastUrl: String, episodeUrl: String, episodeGuid: String?,
                            clientUpdatedAt: Date?) async throws {
        uncompleteGuids.append(episodeGuid ?? episodeUrl)
        if holdUncompletes { await withCheckedContinuation { heldUncompletes.append($0) } }
        guard episodeGuid == uncompleteExpectationGuid else { return }
        uncompleteExpectation?.fulfill()
        uncompleteExpectation = nil
        uncompleteExpectationGuid = nil
    }
}
