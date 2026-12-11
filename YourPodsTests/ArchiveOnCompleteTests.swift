import XCTest
import SwiftData
@testable import YourPods

/// Archive on Complete: an episode that finishes naturally is hidden when the setting is on.
///
/// The setting has always been stored, synced and offered as a toggle, and the web player is the only
/// client that acted on it. iOS now matches it: when an episode plays to the
/// end, or Skip Outro skips its outro, it is hidden (`archiveOnComplete`). Every other
/// way an episode becomes played is deliberately left alone: marking it played by hand, the next
/// button, leaving it near the end, and a completion that arrived over sync. Those are statements about
/// listening, not about the episode having run out, and `HiddenPlayedRepair` is only safe to opt out
/// for archiving podcasts while that holds.
///
/// The effective setting is the show's own override, else the global default (the web ignores the
/// global; noted for the server side).
@MainActor
final class ArchiveOnCompleteTests: XCTestCase {

    private let feedUrl = "https://example.com/archive-feed"
    private var audioManagers: [AudioManager] = []
    private var tempDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        clearDefaults()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("archive-on-complete-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        audioManagers.forEach { $0.stop() }
        audioManagers = []
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        clearDefaults()
        try await super.tearDown()
    }

    /// Everything the fixtures write to `UserDefaults.standard`: the queue `AudioManager` persists, the hidden
    /// set, the action map, the profile, the global default, and the pending pushes (keyed by profile id).
    private func clearDefaults() {
        let defaults = UserDefaults.standard
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition", "hiddenEpisodeGuids", "episodeActionMap",
                    "activeProfileId", "serverProfiles", "defaultArchiveOnComplete"] {
            defaults.removeObject(forKey: key)
        }
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix("pendingHiddenPushes_") || key.hasPrefix("pendingFavoritePushes_") {
            defaults.removeObject(forKey: key)
        }
    }

    // MARK: - Fixtures

    private struct World {
        let container: ModelContainer
        let podcastManager: PodcastManager
        let settings: SettingsManager
        let audioManager: AudioManager
        let playerManager: PlayerManager
        let podcast: Podcast
        let first: Episode
        let second: Episode
    }

    private func audioUrl(_ guid: String) -> String { "https://example.com/\(guid).mp3" }

    private func item(_ guid: String) -> QueueItem {
        QueueItem(id: guid, title: "Episode \(guid)", podcastTitle: "Archive Show", audioUrl: audioUrl(guid),
                  artworkUrl: nil, durationSeconds: 3600, positionSeconds: 0, podcastUrl: feedUrl, pubDate: nil)
    }

    /// A show with `ep-1` and `ep-2`, a `PlayerManager` wired to the `PodcastManager` as the app wires them,
    /// and `ep-1` current with `ep-2` queued behind it.
    ///
    /// The `PlayerManager` is built before any position is staged: its init resets the audio manager's live
    /// position (see `SkipCompletesByPositionTests.playerManager`).
    private func makeWorld(perPodcast: Bool? = true, global: Bool = false, profile: ProfileType? = nil) async throws -> World {
        clearDefaults()
        if let profile {
            let serverProfile = ServerProfile(id: "archive-test", name: "Archive test", baseUrl: "https://sync.example.com",
                                              username: "u", deviceId: "test-device", profileType: profile)
            UserDefaults.standard.set(try JSONEncoder().encode([serverProfile]), forKey: "serverProfiles")
            UserDefaults.standard.set("archive-test", forKey: "activeProfileId")
        }
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let podcastManager = PodcastManager(modelContext: context)
        let settings = SettingsManager()
        settings.defaultArchiveOnComplete = global
        podcastManager.settingsManager = settings

        let podcast = Podcast(url: feedUrl, title: "Archive Show")
        context.insert(podcast)
        podcast.effectiveSettings.archiveOnComplete = perPodcast
        let first = Episode(guid: "ep-1", title: "Episode ep-1", audioUrl: audioUrl("ep-1"), durationSeconds: 3600, podcast: podcast)
        let second = Episode(guid: "ep-2", title: "Episode ep-2", audioUrl: audioUrl("ep-2"), durationSeconds: 3600, podcast: podcast)
        context.insert(first)
        context.insert(second)
        try context.save()
        podcastManager.subscriptions = [podcast]

        let audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        audioManagers.append(audioManager)
        let playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = podcastManager
        playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: tempDir.appendingPathComponent("baselines-\(UUID().uuidString).json"))
        audioManager.currentItem = item("ep-1")
        audioManager.appendToQueue([item("ep-2")])
        return World(container: container, podcastManager: podcastManager, settings: settings, audioManager: audioManager,
                     playerManager: playerManager, podcast: podcast, first: first, second: second)
    }

    /// `wantsPlayback` is what lets the auto-advance run: the queue transition declines to autoplay for a
    /// listener who never asked for playback, and `isPlaying` alone does not record that.
    private func stage(_ world: World, at position: TimeInterval, playing: Bool = true) {
        world.audioManager.testableSetPlaybackState(position: position, duration: 3600)
        world.audioManager.setWantsPlaybackForTest(playing)
        world.audioManager.isPlaying = playing
    }

    private func isHidden(_ world: World, _ guid: String = "ep-1") -> Bool {
        world.podcastManager.episodeActionSync.isHidden(guid: guid)
    }

    private func pollUntil(_ condition: @escaping () -> Bool, timeout: TimeInterval = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }

    // MARK: - The effective setting

    func test_effectiveSetting_table() async throws {
        // perPodcast, global, expected
        let rows: [(Bool?, Bool, Bool)] = [
            (true, false, true),
            (nil, true, true),
            (false, true, false),
            (nil, false, false),
        ]
        for (perPodcast, global, expected) in rows {
            let world = try await makeWorld(perPodcast: perPodcast, global: global)
            XCTAssertEqual(world.podcastManager.archivesOnComplete(podcastUrl: feedUrl), expected,
                           "per-podcast \(String(describing: perPodcast)), global \(global): the show's own choice wins, else the global default")
        }
    }

    /// EDGE: a show that is not in the library falls back to the global default, and with no
    /// `SettingsManager` there is nothing to ask, so the answer is off.
    func test_effectiveSetting_edges() async throws {
        let world = try await makeWorld(perPodcast: nil, global: true)
        XCTAssertTrue(world.podcastManager.archivesOnComplete(podcastUrl: "https://example.com/not-subscribed"),
                      "an episode played from a show that is not subscribed still follows the global default")

        world.podcastManager.settingsManager = nil
        XCTAssertFalse(world.podcastManager.archivesOnComplete(podcastUrl: feedUrl),
                       "without a SettingsManager the app cannot know the user asked for archiving, so it does not hide")
    }

    /// The show's switch reads the same resolved value the hide does (`PodcastSettingsSheet`'s getter calls it), so
    /// a show with no override of its own shows the global default instead of Off while archiving applies.
    func test_resolvedArchiveOnComplete_table() {
        // override, global default (nil: nothing to ask), expected
        let rows: [(Bool?, Bool?, Bool)] = [
            (true, false, true),
            (false, true, false),
            (nil, true, true),
            (nil, false, false),
            (nil, nil, false),
            (true, nil, true),
        ]
        for (override, global, expected) in rows {
            var settings = PodcastSettings()
            settings.archiveOnComplete = override
            XCTAssertEqual(settings.resolvedArchiveOnComplete(globalDefault: global), expected,
                           "override \(String(describing: override)), global \(String(describing: global))")
        }
    }

    // MARK: - Natural completion hides

    func test_playingToTheEnd_withArchiveOn_hidesTheEpisode_whichIsPlayed() async throws {
        let world = try await makeWorld(perPodcast: true)
        stage(world, at: 3599)
        XCTAssertFalse(isHidden(world), "precondition")
        XCTAssertFalse(world.first.isPlayed, "precondition")

        world.audioManager.testableDeliverEndOfItem()

        XCTAssertTrue(isHidden(world), "the item ran out with Archive on Complete on, and the episode is still in the lists")
        XCTAssertTrue(world.first.isPlayed, "a natural completion still marks the episode played; the hide is in addition to that")
        XCTAssertFalse(isHidden(world, "ep-2"), "only the episode that finished is hidden")
        _ = await pollUntil { world.audioManager.currentItem?.id == "ep-2" }
    }

    /// The controls for the test above: the same ending with archiving off, by either route, hides nothing.
    /// Without them a hide that fired for every completion would pass.
    func test_playingToTheEnd_withArchiveOff_leavesTheEpisodeVisible() async throws {
        // perPodcast, global
        let rows: [(Bool?, Bool)] = [(false, true), (nil, false)]
        for (perPodcast, global) in rows {
            let world = try await makeWorld(perPodcast: perPodcast, global: global)
            stage(world, at: 3599)

            world.audioManager.testableDeliverEndOfItem()

            XCTAssertTrue(world.first.isPlayed, "per-podcast \(String(describing: perPodcast)), global \(global): precondition, it completed")
            XCTAssertFalse(isHidden(world), "per-podcast \(String(describing: perPodcast)), global \(global): archiving is off, so it stays visible")
            _ = await pollUntil { world.audioManager.currentItem?.id == "ep-2" }
        }
    }

    func test_skipOutro_withArchiveOn_hidesTheEpisode() async throws {
        let world = try await makeWorld(perPodcast: true)
        world.audioManager.skipOutroSeconds = 120
        stage(world, at: 3400)
        XCTAssertFalse(world.audioManager.testableShouldSkipOutro(), "precondition: the outro mark (3480s) is not reached yet")

        world.audioManager.testablePlayerTick(3490)

        XCTAssertTrue(isHidden(world), "Skip Outro finished the episode, and with Archive on Complete on that hides it")
        XCTAssertTrue(world.first.isPlayed)
        _ = await pollUntil { world.audioManager.currentItem?.id == "ep-2" }
    }

    /// The last episode in Up Next ends with nothing to advance to. The hide must not hang on there being a next
    /// episode: both endings stop the player, and both still finished the episode.
    func test_theLastEpisode_withNothingQueued_isHidden_table() async throws {
        struct Row {
            let name: String
            let position: TimeInterval
            let finish: @MainActor (World) -> Void
        }
        let rows: [Row] = [
            Row(name: "the item runs out", position: 3599, finish: { world in
                world.audioManager.testableDeliverEndOfItem()
            }),
            Row(name: "Skip Outro reaches its mark", position: 3400, finish: { world in
                world.audioManager.skipOutroSeconds = 120
                world.audioManager.testablePlayerTick(3490)
            }),
        ]
        for row in rows {
            let world = try await makeWorld(perPodcast: true)
            world.audioManager.replaceQueue([])
            stage(world, at: row.position)
            XCTAssertTrue(world.audioManager.queue.isEmpty, "[\(row.name)] precondition: nothing queued after the episode")

            row.finish(world)

            XCTAssertTrue(world.first.isPlayed, "[\(row.name)] precondition: it completed")
            XCTAssertTrue(isHidden(world), "[\(row.name)] the last episode finished, and with nothing to advance to it must still be hidden")
        }
    }

    /// The web order is completion push, then hide, then advance. The hide has to be in place before the next
    /// episode starts to load, not after: a list refreshed by the advance would still show the finished one.
    func test_theEpisodeIsHidden_beforeTheNextOneBecomesCurrent() async throws {
        let world = try await makeWorld(perPodcast: true)
        stage(world, at: 3599)
        var hiddenWhenLeaving: Bool?
        var hiddenWhenNextBecameCurrent: Bool?
        let originalWillChange = world.audioManager.onItemWillChange
        world.audioManager.onItemWillChange = { outgoing in
            if outgoing.id == "ep-1" { hiddenWhenLeaving = self.isHidden(world) }
            originalWillChange?(outgoing)
        }
        let originalChanged = world.audioManager.onItemChanged
        world.audioManager.onItemChanged = { changed in
            if changed?.id == "ep-2" { hiddenWhenNextBecameCurrent = self.isHidden(world) }
            originalChanged?(changed)
        }

        world.audioManager.testableDeliverEndOfItem()

        XCTAssertTrue(isHidden(world), "hidden by the time the end-of-item handler returns, before the transition task has run")
        let advanced = await pollUntil { hiddenWhenNextBecameCurrent != nil }
        XCTAssertTrue(advanced, "precondition: the queue moved on to ep-2")
        XCTAssertEqual(hiddenWhenLeaving, true, "hidden when the player let go of ep-1")
        XCTAssertEqual(hiddenWhenNextBecameCurrent, true, "hidden when ep-2 became current")
    }

    // MARK: - Every other way to become played never hides

    /// With archiving on, each route below leaves the episode played and visible. Each is a listener's or a
    /// device's statement about the episode, not the episode running out.
    func test_otherCompletions_neverHide_table() async throws {
        struct Row {
            let name: String
            let playing: Bool
            let run: @MainActor (ArchiveOnCompleteTests, World) async -> Void
            let settled: @MainActor (World) -> Bool
        }
        let advances: @MainActor (World) -> Bool = { $0.audioManager.currentItem?.id == "ep-2" }
        let rows: [Row] = [
            Row(name: "next-by-position inside the completion window", playing: true,
                run: { _, world in world.audioManager.skipToNext(intent: .byPosition) }, settled: advances),
            Row(name: "leaving the episode near its end (the leave hook)", playing: false,
                run: { test, world in await world.audioManager.playEpisode(test.item("ep-2")) }, settled: advances),
            Row(name: "markCurrentEpisodeAsPlayed with Up Next non-empty", playing: true,
                run: { _, world in world.playerManager.markCurrentEpisodeAsPlayed() }, settled: advances),
            Row(name: "markEpisodeAsPlayed", playing: true,
                run: { test, world in world.podcastManager.markEpisodeAsPlayed(podcastUrl: test.feedUrl, episodeGuid: "ep-1") },
                settled: { _ in true }),
            Row(name: "markCurrentEpisodeAsPlayed(fromSync: true)", playing: true,
                run: { _, world in world.playerManager.markCurrentEpisodeAsPlayed(fromSync: true) }, settled: { _ in true }),
            Row(name: "applyPlaybackAdopt with completed: true", playing: false,
                run: { test, world in
                    world.playerManager.applyPlaybackAdopt(.init(episodeUrl: test.audioUrl("ep-1"), position: 3600, completed: true, version: 7))
                }, settled: { _ in true }),
        ]

        for row in rows {
            let world = try await makeWorld(perPodcast: true)
            stage(world, at: 3540, playing: row.playing)
            XCTAssertTrue(world.podcastManager.archivesOnComplete(podcastUrl: feedUrl), "[\(row.name)] precondition: archiving is on")

            await row.run(self, world)
            let settled = await pollUntil { row.settled(world) }

            XCTAssertTrue(settled, "[\(row.name)] precondition: the route finished")
            XCTAssertTrue(world.first.isPlayed, "[\(row.name)] precondition: the route marked the episode played, so it is a real completion route")
            XCTAssertFalse(isHidden(world), "[\(row.name)] marking an episode played is not it running out, and must not hide it")
        }
    }

    // MARK: - The archive itself

    func test_archive_doesNotMarkPlayed() async throws {
        let world = try await makeWorld(perPodcast: true)

        world.podcastManager.archiveOnCompletionIfEnabled(podcastUrl: feedUrl, episodeGuid: "ep-1", audioUrl: audioUrl("ep-1"))

        XCTAssertTrue(isHidden(world))
        XCTAssertFalse(world.first.isPlayed,
                       "hiding is a visibility decision. The caller's completion marks the play, and the hide must not forge one (HiddenPlayedSeparationTests)")
    }

    func test_archive_withArchiveOff_doesNothing() async throws {
        let world = try await makeWorld(perPodcast: false, global: true)

        world.podcastManager.archiveOnCompletionIfEnabled(podcastUrl: feedUrl, episodeGuid: "ep-1", audioUrl: audioUrl("ep-1"))

        XCTAssertFalse(isHidden(world), "the setting is read at the moment of completion")
    }

    /// EDGE: a toggle-based implementation would unhide it. The user, or another device, already hid it.
    func test_archive_onAnAlreadyHiddenEpisode_keepsItHidden() async throws {
        let world = try await makeWorld(perPodcast: true, profile: .yourpodsPro)
        _ = world.podcastManager.episodeActionSync.applyHiddenChanges([HiddenStateChange(guid: "ep-1", hidden: true)],
                                                                     origin: .localUserAction)
        XCTAssertTrue(isHidden(world), "precondition")

        world.podcastManager.archiveOnCompletionIfEnabled(podcastUrl: feedUrl, episodeGuid: "ep-1", audioUrl: audioUrl("ep-1"))

        XCTAssertTrue(isHidden(world), "archiving an episode that is already hidden must not toggle it back")
        XCTAssertTrue(world.podcastManager.episodeActionSync.pendingHiddenGuids().isEmpty,
                      "nothing changed, so there is nothing to push")
    }

    /// Hidden locally on every profile; a pending hide push only on a YourPods profile, whose
    /// sync drains it. Any other profile has no drain, so an entry recorded there would never be sent or cleared.
    func test_archive_pendingPush_onlyOnAYourPodsProfile() async throws {
        // profile (nil is Vault: no account, no sync), expected pending
        let rows: [(ProfileType?, Bool)] = [(.yourpodsPro, true), (nil, false), (.gpodder, false), (.gpodderNet, false)]
        for (profile, expectPending) in rows {
            let world = try await makeWorld(perPodcast: true, profile: profile)

            world.podcastManager.archiveOnCompletionIfEnabled(podcastUrl: feedUrl, episodeGuid: "ep-1", audioUrl: audioUrl("ep-1"))

            XCTAssertTrue(isHidden(world), "\(String(describing: profile)): hidden locally on every profile")
            let pending = world.podcastManager.episodeActionSync.pendingHiddenPushes()
            XCTAssertEqual(world.podcastManager.episodeActionSync.pendingHiddenGuids(), expectPending ? ["ep-1"] : [],
                           "\(String(describing: profile)): a pending hide push only where the profile's sync drains it")
            if expectPending {
                XCTAssertEqual(pending["ep-1"]?.episodeUrl, audioUrl("ep-1"))
                XCTAssertEqual(pending["ep-1"]?.podcastUrl, feedUrl)
                XCTAssertEqual(pending["ep-1"]?.hidden, true)
            }
        }
    }
}
