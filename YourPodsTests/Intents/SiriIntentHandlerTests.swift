import XCTest
import SwiftData
@testable import YourPods

private actor SuspendedSiriPlaybackResolver: PlaybackEpisodeResolving {
    let snapshot: PlaybackEpisodeSnapshot
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var entered = false

    init(snapshot: PlaybackEpisodeSnapshot) { self.snapshot = snapshot }

    func playbackSnapshot(for id: PlaybackEpisodeIdentity) async throws -> PlaybackEpisodeSnapshot? {
        entered = true
        await withCheckedContinuation { continuation = $0 }
        return snapshot
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }

    func episodeLink(for id: PlaybackEpisodeIdentity) async throws -> String? { nil }
}

@MainActor
final class SiriIntentHandlerTests: XCTestCase {
    private var audio: AudioManager!
    private var player: PlayerManager!
    private var settings: SettingsManager!
    private var sleepTimer: SleepTimerManager!
    private var handler: SiriIntentHandler!

    override func setUp() async throws {
        try await super.setUp()
        // Clear persisted queue + current item to prevent restoreQueue() from loading stale data
        UserDefaults.standard.removeObject(forKey: "savedQueue")
        UserDefaults.standard.removeObject(forKey: "savedCurrentItem")
        UserDefaults.standard.removeObject(forKey: "savedCurrentPosition")
        UserDefaults.standard.removeObject(forKey: "savedPlaybackEventTime")
        audio = AudioManager()
        player = PlayerManager(audioManager: audio)
        settings = SettingsManager()
        sleepTimer = SleepTimerManager()
        handler = SiriIntentHandler(
            audio: audio, player: player, settings: settings, sleepTimer: sleepTimer,
            podcastManager: nil, downloadManager: nil, navigationState: nil,
            chapterCoordinator: nil)
    }

    // MARK: - Guards fire honest failures when nothing is playing

    func test_returnsNothingPlayingFailure_whenNoCurrentItem() async {
        let commands: [SiriIntentCommand] = [.pause, .skipForward, .skipBackward,
                                             .restartEpisode, .nextChapter, .previousChapter,
                                             .getCurrentEpisode, .bookmarkCurrentMoment(note: nil),
                                             .getShareLink]
        for command in commands {
            let outcome = await handler.handle(command)
            XCTAssertTrue(outcome.isFailure, "\(command) should fail with nothing playing")
            XCTAssertEqual(outcome.spokenDialog, "Nothing is playing right now.", "\(command)")
        }
    }

    func test_nextEpisode_fails_whenQueueEmpty() async {
        let outcome = await handler.handle(.nextEpisode)
        XCTAssertTrue(outcome.isFailure)
        XCTAssertEqual(outcome.spokenDialog, "Nothing next in your queue.")
    }

    // MARK: - Sleep timer

    func test_setSleepTimer_startsTimer_andClampsMinutes() async {
        let outcome = await handler.handle(.setSleepTimer(minutes: 9999))
        XCTAssertFalse(outcome.isFailure)
        XCTAssertTrue(sleepTimer.isActive)
        XCTAssertEqual(sleepTimer.selectedMinutes, 480)  // clamp 1...480
    }

    func test_extendSleepTimer_fails_whenNoTimerActive() async {
        let outcome = await handler.handle(.extendSleepTimer(minutes: 10))
        XCTAssertTrue(outcome.isFailure)
        XCTAssertEqual(outcome.spokenDialog, "There's no sleep timer running.")
    }

    func test_extendSleepTimer_addsMinutes_whenActive() async {
        sleepTimer.start(minutes: 10)
        let before = sleepTimer.remainingSeconds
        let outcome = await handler.handle(.extendSleepTimer(minutes: 5))
        XCTAssertFalse(outcome.isFailure)
        XCTAssertEqual(sleepTimer.remainingSeconds, before + 5 * 60)
    }

    func test_cancelSleepTimer_stopsTimer() async {
        sleepTimer.start(minutes: 10)
        _ = await handler.handle(.cancelSleepTimer)
        XCTAssertFalse(sleepTimer.isActive)
    }

    // MARK: - Speed

    func test_setSpeed_clampsAndApplies() async {
        _ = await handler.handle(.setSpeed(9.0))
        XCTAssertEqual(audio.playbackRate, 3.0)
        _ = await handler.handle(.setSpeed(0.1))
        XCTAssertEqual(audio.playbackRate, 0.5)
    }

    // MARK: - Open actions

    func test_openQueue_switchesToUpNextTab() async {
        let nav = NavigationState()
        let h = SiriIntentHandler(audio: audio, player: player, settings: settings,
                                  sleepTimer: sleepTimer, podcastManager: nil,
                                  downloadManager: nil, navigationState: nav,
                                  chapterCoordinator: nil)
        nav.selectedTab = .home
        let outcome = await h.handle(.openQueue)
        XCTAssertFalse(outcome.isFailure)
        XCTAssertEqual(nav.selectedTab, .upNext)
    }

    func test_openPodcast_fails_whenFeedUnknown() async {
        let nav = NavigationState()
        let h = SiriIntentHandler(audio: audio, player: player, settings: settings,
                                  sleepTimer: sleepTimer, podcastManager: nil,
                                  downloadManager: nil, navigationState: nav,
                                  chapterCoordinator: nil)
        let outcome = await h.handle(.openPodcast(feedUrl: "https://nope"))
        XCTAssertTrue(outcome.isFailure)
    }

    // MARK: - Import Podcasts

    func test_importPodcasts_opensTheReview_asAShortcutImport() async {
        let importer = PodcastImporter(library: FakeImportLibrary(), fetcher: GatedImportFetcher(answers: [:]),
                                       resolver: FakeAppleResolver(answers: [:]))
        let h = SiriIntentHandler(audio: audio, player: player, settings: settings,
                                  sleepTimer: sleepTimer, podcastManager: nil,
                                  downloadManager: nil, navigationState: nil,
                                  chapterCoordinator: nil, importer: importer)
        let outcome = await h.handle(.importPodcasts(links: [
            "https://example.com/feed.xml",
            "https://podcasts.apple.com/us/podcast/some-show/id1234567890",
        ]))

        XCTAssertFalse(outcome.isFailure)
        XCTAssertEqual(importer.review?.origin, .shortcut)
        XCTAssertEqual(importer.review?.rows.compactMap(\.candidate.feedURL), ["https://example.com/feed.xml"])
        XCTAssertEqual(importer.review?.rows.compactMap(\.candidate.appleID), [1234567890])
        importer.cancelReview()
    }

    func test_importPodcasts_failsHonestly_withoutAnImporter() async {
        let outcome = await handler.handle(.importPodcasts(links: ["https://example.com/feed.xml"]))
        XCTAssertTrue(outcome.isFailure)
        XCTAssertEqual(outcome.spokenDialog, "YourPods isn't ready yet. Try again in a moment.")
    }

    func test_playEpisodeResolvesExactFeedAndGUIDThroughCanonicalPlayer() async throws {
        try await withCanonicalPlaybackFixture(played: true) { f in
            let otherPodcast = Podcast(url: "https://other.example/feed", title: "Other show")
            let otherEpisode = Episode(guid: "shared", title: "Wrong episode",
                audioUrl: "https://other.example/wrong.mp3", durationSeconds: 500,
                podcast: otherPodcast)
            f.container.mainContext.insert(otherPodcast)
            f.container.mainContext.insert(otherEpisode)
            XCTAssertTrue(f.container.mainContext.safeSave())
            await f.armExistingClipAndQueue()
            let timer = SleepTimerManager()
            let h = SiriIntentHandler(audio: f.audio, player: f.player, settings: f.settings,
                sleepTimer: timer, podcastManager: f.podcasts, downloadManager: nil,
                navigationState: nil, chapterCoordinator: nil, playbackResolver: f.resolver)

            let outcome = await h.handle(.playEpisode(feedUrl: "https://one.example/feed", guid: "shared"))
            XCTAssertFalse(outcome.isFailure)
            await f.drainHandoff()
            XCTAssertEqual(f.audio.currentItem?.title, "Live episode")
            XCTAssertEqual(f.audio.currentItem?.podcastUrl, "https://one.example/feed")
            XCTAssertEqual(f.audio.currentPosition, 9, accuracy: 0.001)
            XCTAssertFalse(f.episode.isPlayed)
            await f.drainRelisten()
            let uncompleted = await f.spy.uncompletedGUIDs.filter { $0 != "barrier" }
            XCTAssertEqual(uncompleted, ["shared"])
        }
    }

    func test_playEpisodeWithoutResolverDeclinesBeforeMutatingPlayback() async {
        let before = audio.currentItem
        let outcome = await handler.handle(.playEpisode(feedUrl: "https://one.example/feed", guid: "shared"))
        XCTAssertTrue(outcome.isFailure)
        XCTAssertEqual(outcome.spokenDialog, "That episode isn't available to play.")
        XCTAssertEqual(audio.currentItem, before)
    }

    func test_playEpisodeWithUnknownFeedDoesNotSelectAnotherShowWithSameGUID() async throws {
        try await withCanonicalPlaybackFixture(played: true) { f in
            await f.armExistingClipAndQueue()
            let timer = SleepTimerManager()
            let h = SiriIntentHandler(audio: f.audio, player: f.player, settings: f.settings,
                sleepTimer: timer, podcastManager: f.podcasts, downloadManager: nil,
                navigationState: nil, chapterCoordinator: nil, playbackResolver: f.resolver)
            let before = f.captureObservableState()
            let outcome = await h.handle(.playEpisode(feedUrl: "https://unknown.example/feed", guid: "shared"))
            XCTAssertTrue(outcome.isFailure)
            XCTAssertEqual(outcome.spokenDialog, "That episode isn't available to play.")
            await f.drainHandoff()
            XCTAssertEqual(f.captureObservableState(), before)
        }
    }

    func test_playEpisodeWithDuplicateFeedAndGUIDDeclinesBeforeAnyPlaybackMutation() async throws {
        try await withCanonicalPlaybackFixture(played: true) { f in
            let duplicate = Episode(guid: "shared", title: "Ambiguous episode",
                audioUrl: "https://one.example/ambiguous.mp3", durationSeconds: 500,
                podcast: f.podcast)
            duplicate.isPlayed = true
            f.container.mainContext.insert(duplicate)
            XCTAssertTrue(f.container.mainContext.safeSave())
            await f.armExistingClipAndQueue()
            let timer = SleepTimerManager()
            let h = SiriIntentHandler(audio: f.audio, player: f.player, settings: f.settings,
                sleepTimer: timer, podcastManager: f.podcasts, downloadManager: nil,
                navigationState: nil, chapterCoordinator: nil, playbackResolver: f.resolver)
            let before = f.captureObservableState()

            let outcome = await h.handle(.playEpisode(feedUrl: f.podcast.url, guid: "shared"))

            XCTAssertTrue(outcome.isFailure, "Two same-feed rows with one GUID must never select a winner")
            XCTAssertEqual(outcome.spokenDialog, "That episode isn't available to play.")
            XCTAssertEqual(f.captureObservableState(), before)
            XCTAssertTrue(duplicate.isPlayed)
            XCTAssertFalse(duplicate.isInteracted)
            XCTAssertTrue(f.actualAssetURLs.isEmpty)
        }
    }

    func test_playEpisodeSupersededDuringResolutionCannotRestartAfterStop() async throws {
        try await withCanonicalPlaybackFixture(played: true) { f in
            await f.armExistingClipAndQueue()
            let suspended = SuspendedSiriPlaybackResolver(snapshot: try await f.snapshot())
            let timer = SleepTimerManager()
            let h = SiriIntentHandler(audio: f.audio, player: f.player, settings: f.settings,
                sleepTimer: timer, podcastManager: f.podcasts, downloadManager: nil,
                navigationState: nil, chapterCoordinator: nil, playbackResolver: suspended)
            let request = Task {
                await h.handle(.playEpisode(feedUrl: "https://one.example/feed", guid: "shared"))
            }
            let entered = await transcriptPoll("Siri episode resolution reached read-only actor") {
                await suspended.entered
            }
            if !entered {
                await suspended.release()
                _ = await request.value
                return
            }
            _ = await h.handle(.stop)
            let afterStop = f.captureObservableState()
            await suspended.release()
            let outcome = await request.value
            await f.drainHandoff()
            XCTAssertTrue(outcome.isFailure)
            XCTAssertEqual(f.captureObservableState(), afterStop)
            XCTAssertTrue(f.actualAssetURLs.isEmpty)
            XCTAssertTrue(f.episode.isPlayed)
        }
    }

    func test_playEpisodeAwaitsPreparationAndReportsSupersessionBeforeSuccess() async throws {
        try await withCanonicalPlaybackFixture(played: true) { f in
            await f.armExistingClipAndQueue()
            let gate = TranscriptTestGate()
            f.audio.refreshLocalAudioSources = { await gate.hold() }
            let timer = SleepTimerManager()
            let h = SiriIntentHandler(audio: f.audio, player: f.player, settings: f.settings,
                sleepTimer: timer, podcastManager: f.podcasts, downloadManager: nil,
                navigationState: nil, chapterCoordinator: nil, playbackResolver: f.resolver)
            var completed: IntentOutcome?
            let request = Task {
                let outcome = await h.handle(.playEpisode(feedUrl: "https://one.example/feed", guid: "shared"))
                completed = outcome
                return outcome
            }
            let entered = await transcriptPoll("Siri playback reached checked-source refresh") {
                gate.arrived
            }
            if !entered {
                gate.open()
                _ = await request.value
                return
            }
            XCTAssertNil(completed, "The bridge must await preparation before reporting success")
            _ = await h.handle(.stop)
            let afterStop = f.captureObservableState()
            gate.open()
            let outcome = await request.value
            await f.drainHandoff()
            XCTAssertTrue(outcome.isFailure, "A superseded preparation must report failure")
            XCTAssertEqual(f.captureObservableState(), afterStop)
            XCTAssertTrue(f.actualAssetURLs.isEmpty)
            XCTAssertTrue(f.episode.isPlayed)
        }
    }

    // MARK: - Stop

    /// "Hey Siri, stop YourPods" is the listener ending playback, so it owes what any other stop
    /// owes: the open listening segment recorded (`AudioManager.stop()` nils `currentItem`, after
    /// which the segment can never be closed), the position flushed, and the Pro server told
    /// nothing is playing here.
    func test_stop_recordsTheListen_flushesTheProgress_andClearsTheServersNowPlaying() async throws {
        let profile = "test-siri-stop"
        UserDefaults.standard.set(profile, forKey: "activeProfileId")
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("siri-stop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
            UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(profile)")
            try? FileManager.default.removeItem(at: tempDir)
            try? FileManager.default.removeItem(at: EpisodeActionSyncService.actionMapFileURL(forProfile: profile))
            try? FileManager.default.removeItem(at: EpisodeActionSyncService.completionOutboxFileURL(forProfile: profile))
        }
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcasts = PodcastManager(modelContext: container.mainContext)
        let podcast = Podcast(url: "https://a/feed", title: "Pod")
        container.mainContext.insert(podcast)
        let episode = Episode(guid: "stop-ep", title: "Stop Episode", audioUrl: "https://a/stop-ep.mp3",
                              durationSeconds: 7200, podcast: podcast)
        container.mainContext.insert(episode)
        try container.mainContext.save()
        podcasts.associateWithCurrentProfile(url: podcast.url)
        podcasts.loadSubscriptions()

        var now = Date(timeIntervalSince1970: 1_800_000_000)
        player.segmentClock = { now }
        player.podcastManager = podcasts
        player.playbackBaselines = PlaybackBaselineStore(fileURL: tempDir.appendingPathComponent("baselines.json"))
        let client = CASMockSyncClient()
        player.setSyncClient(client, deviceId: "device")
        await player.playbackSyncTask?.value

        let item = QueueItem(id: "stop-ep", title: "Stop Episode", podcastTitle: "Pod",
                             audioUrl: "https://a/stop-ep.mp3", artworkUrl: nil,
                             durationSeconds: 7200, positionSeconds: 0,
                             podcastUrl: "https://a/feed", pubDate: nil)
        audio.currentItem = item
        audio.testableSetPlaybackState(position: 600, duration: 7200)
        audio.onItemChanged?(item)               // the segment opens at 600
        now.addTimeInterval(2400)
        audio.currentPosition = 3000             // forty minutes later, phone locked

        let outcome = await handler.handle(.stop)

        XCTAssertFalse(outcome.isFailure)
        XCTAssertNil(audio.currentItem)
        let deadline = Date().addingTimeInterval(10)
        var events = await player.statsBuffer.pending
        var clear = await client.pushes.first { $0.nowPlaying == false }
        while (events.isEmpty || clear == nil) && Date() < deadline {
            await Task.yield()
            events = await player.statsBuffer.pending
            clear = await client.pushes.first { $0.nowPlaying == false }
        }
        XCTAssertEqual(events.map(\.contentSec), [2400], "the forty minutes were never recorded as listening")
        XCTAssertEqual(events.first?.episodeGuid, "stop-ep")
        XCTAssertEqual(episode.listenedSeconds, 3000, "the position was not flushed before the engine let go")
        XCTAssertEqual(clear?.episodeUrl, "https://a/stop-ep.mp3", "the server still shows this episode as now playing")
    }

    // MARK: - Queue transitions

    /// Siri's reply has to name the episode that is playing and may only come once playback is
    /// established. `AudioManager.skipToNext` only starts the transition `Task`: read straight
    /// away, `currentItem` is still the episode being skipped, and an `AudioPlaybackIntent` that
    /// completes having started no audio gets the app foregrounded instead (WidgetPlaybackBridge).
    func test_nextEpisode_namesTheEpisodeItStarts_andReturnsOnceItIsLoaded() async throws {
        let world = try PlayableSiriWorld(settings: settings, sleepTimer: sleepTimer)
        defer { world.cleanUp() }
        world.audio.currentItem = makeItem(id: "g1", title: "One")
        world.audio.appendToQueue([world.playable(makeItem(id: "g2", title: "Two"))])

        let outcome = await world.handler.handle(.nextEpisode)

        XCTAssertEqual(outcome.spokenDialog, "Playing Two.")
        XCTAssertEqual(world.audio.currentItem?.id, "g2", "returned before the next episode was loaded")
        XCTAssertFalse(world.audio.isAdvancingQueue)
    }

    /// Mark-played already advances the queue, so the handler must not skip a second
    /// time: that logged a phantom manual-skip stat, and the dialog read the not-yet-swapped
    /// current item. "Play next" also plays when the player was paused.
    func test_markPlayedAndPlayNext_namesThePlayingEpisode_recordsNoSkip_andPlaysEvenWhenPaused() async throws {
        let world = try PlayableSiriWorld(settings: settings, sleepTimer: sleepTimer)
        defer { world.cleanUp() }
        world.audio.currentItem = makeItem(id: "g1", title: "One")
        XCTAssertFalse(world.audio.isPlaying, "precondition: paused")
        world.audio.appendToQueue([world.playable(makeItem(id: "g2", title: "Two"))])

        let outcome = await world.handler.handle(.markPlayedAndPlayNext)

        XCTAssertEqual(outcome.spokenDialog, "Marked played. Now playing Two.")
        XCTAssertEqual(world.audio.currentItem?.id, "g2", "returned before the next episode was loaded")
        XCTAssertTrue(world.audio.intendsPlayback, "'play next' loaded the episode paused")
        for _ in 0..<50 { await Task.yield() }   // a stray skip would record through a Task
        let skips = await world.player.statsBuffer.pending.filter { $0.eventType == .skipManual }
        XCTAssertEqual(skips.count, 0, "marking played is not a manual skip")
    }

    /// An episode Next left at the top of Up Next waits there, and Next and the end of an
    /// episode pass it. So "what's next", "next episode" and "mark played and play next" name the episode Next will play
    /// (`AudioManager.episodeNextWillPlay`), not the head of Up Next. Each command gets a world of its own: One was heard for
    /// 45 s, and Next left it at the top while Two started, so Up Next is [One, Three] and Three plays next.
    func test_nextEpisode_whatsNext_andMarkPlayedAndPlayNext_nameTheEpisodeNextPlays_passingALeftEpisode() async throws {
        let rows: [(command: SiriIntentCommand, dialog: String, namesGuid: String?, current: String)] = [
            (.whatsNext, "Up next is Three from Pod.", "g3", "g2"),
            (.nextEpisode, "Playing Three.", nil, "g3"),
            (.markPlayedAndPlayNext, "Marked played. Now playing Three.", nil, "g3"),
        ]
        for row in rows {
            let world = try PlayableSiriWorld(settings: settings, sleepTimer: sleepTimer)
            defer { world.cleanUp() }
            world.audio.currentItem = makeItem(id: "g1", title: "One")
            world.audio.appendToQueue([world.playable(makeItem(id: "g2", title: "Two")),
                                       world.playable(makeItem(id: "g3", title: "Three"))])
            world.audio.testableSetPlaybackState(position: 30, duration: 3600)
            world.audio.setHeardSinceStartForTest(45)
            await world.audio.skipToNext(autoPlay: false, intent: .byPosition)?.value
            XCTAssertEqual(world.audio.queue.map(\.id), ["g1", "g3"], "\(row.command): precondition, One waits at the top, left by Next")

            let outcome = await world.handler.handle(row.command)

            XCTAssertEqual(outcome.spokenDialog, row.dialog, "\(row.command)")
            if let guid = row.namesGuid {
                guard case .episode(let snap, _) = outcome else {
                    XCTFail("\(row.command): expected .episode, got \(outcome)")
                    continue
                }
                XCTAssertEqual(snap.guid, guid, "\(row.command)")
            }
            XCTAssertEqual(world.audio.currentItem?.id, row.current, "\(row.command)")
        }
    }

    /// `PlayerManager.playEpisode` only spawns the load, so "play <show>" spoke "Playing ..." and
    /// completed `perform()` before the engine had a source. It is awaited like `.playEpisode`'s.
    func test_playPodcast_returnsOnlyOncePlaybackIsEstablished() async throws {
        let world = try PlayableSiriWorld(settings: settings, sleepTimer: sleepTimer, withLibrary: true)
        defer { world.cleanUp() }

        let outcome = await world.handler.handle(.playPodcast(feedUrl: PlayableSiriWorld.feedUrl))

        XCTAssertFalse(outcome.isFailure, outcome.spokenDialog)
        XCTAssertEqual(outcome.spokenDialog, "Playing Newest from Library Show.")
        XCTAssertEqual(world.audio.currentItem?.id, "newest", "returned before the episode was loaded")
    }

    // MARK: - Library reads

    /// "Check for new episodes", "play <show>" and "download latest" ran on the main actor, from a
    /// possibly background-launched intent, and walked `Podcast.episodes` to count or to take a maximum:
    /// the whole library for a refresh (twice), a whole feed for a play. These read what they need with
    /// one bounded query each.
    private func makeLibrary() throws -> (container: ModelContainer, a: Podcast, b: Podcast) {
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let a = Podcast(url: "https://a.example/feed", title: "A")
        let b = Podcast(url: "https://b.example/feed", title: "B")
        container.mainContext.insert(a)
        container.mainContext.insert(b)
        return (container, a, b)
    }

    private func addEpisode(_ guid: String, to podcast: Podcast, in context: ModelContext,
                            audio: Bool = true, age: TimeInterval?) {
        let episode = Episode(guid: guid, title: guid, audioUrl: audio ? "https://x.example/\(guid).mp3" : nil,
                              pubDate: age.map { Date(timeIntervalSince1970: 1_800_000_000 - $0) },
                              durationSeconds: 60, podcast: podcast)
        context.insert(episode)
    }

    func test_libraryReads_episodeCount_countsEveryEpisodeRow() throws {
        let (container, a, b) = try makeLibrary()
        let context = container.mainContext
        XCTAssertEqual(SiriLibraryReads.episodeCount(in: context), 0)
        for (guid, podcast) in [("a1", a), ("a2", a), ("a3", a), ("b1", b)] {
            addEpisode(guid, to: podcast, in: context, age: 10)
        }
        try context.save()
        XCTAssertEqual(SiriLibraryReads.episodeCount(in: context), 4)
        addEpisode("b2", to: b, in: context, age: 5)
        try context.save()
        XCTAssertEqual(SiriLibraryReads.episodeCount(in: context), 5)
    }

    func test_libraryReads_latestPlayableEpisode_isTheNewestWithAudioInThatPodcast() throws {
        let (container, a, b) = try makeLibrary()
        let context = container.mainContext
        addEpisode("a-no-audio-newest", to: a, in: context, audio: false, age: 1)
        addEpisode("a-mid", to: a, in: context, age: 100)
        addEpisode("a-old", to: a, in: context, age: 1_000)
        addEpisode("a-undated", to: a, in: context, age: nil)
        addEpisode("b-newer-than-all", to: b, in: context, age: 0)
        try context.save()

        XCTAssertEqual(SiriLibraryReads.latestPlayableEpisode(of: a)?.guid, "a-mid",
                       "newest with audio, from this podcast only, an undated episode counting as the oldest")
        XCTAssertEqual(SiriLibraryReads.latestPlayableEpisode(of: b)?.guid, "b-newer-than-all")

        let empty = Podcast(url: "https://c.example/feed", title: "C")
        context.insert(empty)
        addEpisode("c-no-audio", to: empty, in: context, audio: false, age: 3)
        try context.save()
        XCTAssertNil(SiriLibraryReads.latestPlayableEpisode(of: empty))
    }

    /// The scan is the enforcement that actually runs: a 30 s main-actor watchdog cannot be reproduced
    /// in a unit test (see `MainActorLibraryTraversalGuardTests`).
    func test_siriHandler_doesNotWalkAPodcastsEpisodeRelationship() throws {
        var root = URL(fileURLWithPath: #filePath)   // …/YourPodsTests/Intents/SiriIntentHandlerTests.swift
        for _ in 0..<3 { root.deleteLastPathComponent() }
        let source = try String(contentsOf: root.appendingPathComponent(
            "YourPods/YourPods/Services/Intents/SiriIntentHandler.swift"), encoding: .utf8)
        let code = source.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        // `.episodes` the relationship, not `.episodes(` the outcome case or `episodesCompleted`.
        let relationship = try NSRegularExpression(pattern: #"\.episodes\b(?!\()"#)
        let walks = code.filter { relationship.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }
        XCTAssertEqual(walks, [], "SiriIntentHandler walks Podcast.episodes on the main actor; use SiriLibraryReads")
    }

    // MARK: - Getters

    private func makeItem(id: String, title: String) -> QueueItem {
        // Reuse/adapt the QueueItem factory from SiriIntentBridgeTests — same init caveat.
        QueueItem(id: id, title: title, podcastTitle: "Pod",
                  audioUrl: "https://a/\(id).mp3", artworkUrl: nil,
                  durationSeconds: 100, positionSeconds: 0,
                  podcastUrl: "https://feed", pubDate: nil)
    }

    func test_getQueue_returnsSnapshotsAndCountDialog() async {
        audio.appendToQueue([makeItem(id: "g1", title: "One"), makeItem(id: "g2", title: "Two")])
        let outcome = await handler.handle(.getQueue)
        guard case .episodes(let snaps, let dialog) = outcome else {
            return XCTFail("expected .episodes, got \(outcome)")
        }
        XCTAssertEqual(snaps.map(\.guid), ["g1", "g2"])
        XCTAssertEqual(dialog, "You have 2 episodes in your queue.")
    }

    func test_getQueue_returnsEmptyListWithDialog_whenQueueEmpty() async {
        let outcome = await handler.handle(.getQueue)
        guard case .episodes(let snaps, let dialog) = outcome else {
            return XCTFail("expected .episodes, got \(outcome)")
        }
        XCTAssertTrue(snaps.isEmpty)
        XCTAssertEqual(dialog, "Your queue is empty.")
    }

    func test_whatsNext_speaksFirstQueuedEpisode() async {
        audio.appendToQueue([makeItem(id: "g1", title: "One")])
        let outcome = await handler.handle(.whatsNext)
        guard case .episode(let snap, let dialog) = outcome else {
            return XCTFail("expected .episode, got \(outcome)")
        }
        XCTAssertEqual(snap.guid, "g1")
        XCTAssertEqual(dialog, "Up next is One from Pod.")
    }

    func test_whatsNext_fails_whenQueueEmpty() async {
        let outcome = await handler.handle(.whatsNext)
        XCTAssertTrue(outcome.isFailure)
        XCTAssertEqual(outcome.spokenDialog, "Nothing next in your queue.")
    }

    func test_getCurrentEpisode_returnsEpisode_whenPlaying() async {
        audio.currentItem = makeItem(id: "g1", title: "One")
        let outcome = await handler.handle(.getCurrentEpisode)
        guard case .episode(let snap, let dialog) = outcome else {
            return XCTFail("expected .episode, got \(outcome)")
        }
        XCTAssertEqual(snap.title, "One")
        XCTAssertEqual(dialog, "Now playing One from Pod.")
    }

    /// rev-a5. A show is withheld from the OS 27 schema queries when the library flags it (`requiresAuth`,
    /// `feedUsername`) or its URL is a secret, and AudioManager also treats stored Keychain credentials as private.
    /// Credentials survive unsubscribe, so resubscribing the same URL with clear flags would otherwise bring the show
    /// back to Siri by title. The Keychain is read through the player's credential-presence resolver (off the main
    /// actor); anything but `.absent` withholds. The older Shortcuts picker keeps every subscription.
    @available(iOS 27, macOS 27, *)
    func test_getPodcasts_withholdsAShowWithStoredCredentialsAndClearFlags_fromSchemaShowQuery_notFromThePicker() async throws {
        let profile = "test-siri-credentials"
        UserDefaults.standard.set(profile, forKey: "activeProfileId")
        defer {
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
            UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(profile)")
            SiriIntentBridge.shared.handler = nil
        }
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcasts = PodcastManager(modelContext: container.mainContext)   // the handler holds it weakly
        let credentialedURL = "https://creds.example/feed", unknownURL = "https://locked.example/feed"
        let openURL = "https://open.example/feed"
        for (url, title) in [(credentialedURL, "Show Credentialed"), (unknownURL, "Show Unreadable"), (openURL, "Show Open")] {
            let podcast = Podcast(url: url, title: title)   // requiresAuth false, no feedUsername: both flags clear
            container.mainContext.insert(podcast)
            podcasts.associateWithCurrentProfile(url: url)
        }
        try container.mainContext.save()
        podcasts.loadSubscriptions()
        audio.feedCredentialPresenceResolver = { url in
            url == credentialedURL ? .present : (url == unknownURL ? .unknown : .absent)
        }
        let h = SiriIntentHandler(audio: audio, player: player, settings: settings, sleepTimer: sleepTimer,
                                  podcastManager: podcasts, downloadManager: nil, navigationState: nil,
                                  chapterCoordinator: nil)
        SiriIntentBridge.shared.handler = { command in await h.handle(command) }

        let schema = try await SchemaShowQuery().entities(matching: "Show")
        XCTAssertEqual(schema.map(\.id), [openURL], "stored credentials, or an unreadable Keychain, withhold the show")
        let picker = try await PodcastEntityQuery().entities(matching: "Show")
        XCTAssertEqual(Set(picker.map(\.id)), [credentialedURL, unknownURL, openURL],
                       "the Shortcuts picker keeps every subscription")
    }

    // MARK: - Share link (audit 09.1/09.2 review)

    /// With no rich link (a private feed, or the share server failing), Siri hands over the episode's own web page,
    /// as the share sheet does; it never answers "no link" for an episode that has one.
    func test_getShareLink_fallsBackToTheEpisodePage_whenNoRichLink() async throws {
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcast = Podcast(url: "https://feed", title: "Pod")
        container.mainContext.insert(podcast)
        container.mainContext.insert(Episode(guid: "g1", title: "One", audioUrl: "https://a/g1.mp3",
                                             link: "https://show.example/one", podcast: podcast))
        try container.mainContext.save()
        audio.currentItem = makeItem(id: "g1", title: "One")
        let cases: [(name: String, presence: FeedCredentialPresence)] = [
            ("share server unavailable", .absent), ("private feed", .present),
        ]
        for c in cases {
            let presence = c.presence
            let builder = ShareLinkBuilder(
                tokenProvider: FakeAppCheckTokenProvider(result: .failure(AppCheckTokenError.unavailable)),
                client: FakeShareClient(result: .failure(ShareClientError.badResponse)),
                feedCredentialPresence: { _ in presence })
            // The link is read off the main actor through the resolver, never through PodcastManager's main context.
            let h = SiriIntentHandler(audio: audio, player: player, settings: settings, sleepTimer: sleepTimer,
                                      podcastManager: nil, downloadManager: nil, navigationState: nil,
                                      chapterCoordinator: nil, playbackResolver: PlaybackEpisodeResolver(container: container),
                                      shareLinkBuilder: builder)
            let outcome = await h.handle(.getShareLink)
            guard case .url(let url, _) = outcome else {
                XCTFail("\(c.name): no URL — \(outcome.spokenDialog)"); continue
            }
            XCTAssertEqual(url.absoluteString, "https://show.example/one", c.name)
        }
    }

    /// A private or paid feed with no public page is refused aloud: Siri says YourPods doesn't share
    /// private or paid feeds, and hands over no address, neither the feed, the enclosure nor a private page.
    func test_getShareLink_privateOrPaidFeed_withNoPublicPage_isRefusedAloud() async throws {
        let cases: [(name: String, feed: String, page: String?, presence: FeedCredentialPresence)] = [
            ("a stored credential, no episode page", "https://feed", nil, .present),
            ("a stored credential, a private episode page", "https://feed", "https://show.example/one?token=t", .present),
            ("a paid-feed host, its page on the paid host", "https://www.patreon.com/rss/show", "https://www.patreon.com/posts/one", .absent),
        ]
        for c in cases {
            let container = try ModelContainer(for: Podcast.self, Episode.self,
                                               configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let podcast = Podcast(url: c.feed, title: "Pod")
            container.mainContext.insert(podcast)
            container.mainContext.insert(Episode(guid: "g1", title: "One", audioUrl: "https://a/g1.mp3", link: c.page, podcast: podcast))
            try container.mainContext.save()
            audio.currentItem = QueueItem(id: "g1", title: "One", podcastTitle: "Pod", audioUrl: "https://a/g1.mp3", artworkUrl: nil,
                                          durationSeconds: 100, positionSeconds: 0, podcastUrl: c.feed, pubDate: nil)
            let presence = c.presence
            let client = FakeShareClient(result: .success(URL(string: "https://share.yourpods.app/s/abc")!))
            let builder = ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")), client: client,
                                           feedCredentialPresence: { _ in presence })
            let h = SiriIntentHandler(audio: audio, player: player, settings: settings, sleepTimer: sleepTimer,
                                      podcastManager: nil, downloadManager: nil, navigationState: nil,
                                      chapterCoordinator: nil, playbackResolver: PlaybackEpisodeResolver(container: container),
                                      shareLinkBuilder: builder)
            let outcome = await h.handle(.getShareLink)
            guard case .failure(let message) = outcome else {
                XCTFail("\(c.name): expected the refusal, got \(outcome)"); continue
            }
            XCTAssertEqual(message, SiriIntentHandler.privateFeedNotShared, c.name)
            XCTAssertEqual(client.createCallCount + client.authenticatedCallCount, 0, "\(c.name): reached the share server")
        }
    }

    func test_getPodcasts_failsHonestly_whenPodcastManagerMissing() async {
        let outcome = await handler.handle(.getPodcasts)
        XCTAssertTrue(outcome.isFailure)  // handler built with podcastManager: nil in setUp
    }

    // MARK: - Queue & library

    func test_clearQueue_emptiesQueue() async {
        audio.appendToQueue([makeItem(id: "g1", title: "One")])
        let outcome = await handler.handle(.clearQueue)
        XCTAssertFalse(outcome.isFailure)
        XCTAssertTrue(audio.queue.isEmpty)
        XCTAssertEqual(outcome.spokenDialog, "Queue cleared.")
    }

    func test_markPlayedAndPlayNext_fails_whenNothingPlaying() async {
        let outcome = await handler.handle(.markPlayedAndPlayNext)
        XCTAssertTrue(outcome.isFailure)
        XCTAssertEqual(outcome.spokenDialog, "Nothing is playing right now.")
    }

    func test_markPlayedAndPlayNext_marksPlayedAndStops_whenQueueEmpty() async {
        audio.currentItem = makeItem(id: "g1", title: "One")
        let outcome = await handler.handle(.markPlayedAndPlayNext)
        XCTAssertFalse(outcome.isFailure)
        XCTAssertEqual(outcome.spokenDialog, "Marked One as played.")
        XCTAssertNil(audio.currentItem)
    }

    func test_markPlayedAndPlayNext_advancesQueue_whenNextExists() async throws {
        struct NoSession: AudioSessionActivating { func activate() async {} }
        let suite = "SiriMarkPlayedAdoption-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let media = try PlayableAudioFixture()
        let audio = AudioManager(sessionActivator: NoSession(), queueDefaults: defaults)
        defer { audio.stop(); media.cleanUp(); defaults.removePersistentDomain(forName: suite) }
        let player = PlayerManager(audioManager: audio)
        let handler = SiriIntentHandler(
            audio: audio, player: player, settings: settings, sleepTimer: sleepTimer,
            podcastManager: nil, downloadManager: nil, navigationState: nil,
            chapterCoordinator: nil)
        audio.currentItem = makeItem(id: "g1", title: "One")
        var next = makeItem(id: "g2", title: "Two")
        next.localFileUrl = media.url
        audio.appendToQueue([next])
        let adopted = expectation(description: "next episode adopted after Siri mark played")
        let original = audio.onItemChanged
        audio.onItemChanged = { item in
            original?(item)
            if item?.id == "g2" { adopted.fulfill() }
        }

        let outcome = await handler.handle(.markPlayedAndPlayNext)
        XCTAssertFalse(outcome.isFailure)

        // Handler success precedes the unstructured load's final media adoption.
        await fulfillment(of: [adopted], timeout: 5)
        XCTAssertEqual(audio.currentItem?.id, "g2")
        XCTAssertTrue(audio.queue.isEmpty, "skipToNext should have popped the next item off the queue")
    }

    func test_libraryCommands_failHonestly_whenManagersMissing() async {
        // handler from setUp has podcastManager/downloadManager nil
        for command in [SiriIntentCommand.checkForNewEpisodes, .downloadQueue,
                        .downloadLatest(feedUrl: "f")] {
            let outcome = await handler.handle(command)
            XCTAssertTrue(outcome.isFailure, "\(command)")
        }
    }

    // MARK: - Listening Stats

    func test_getListeningStats_failsHonestly_whenNoCache() async {
        ListeningStatsService.clearCache()
        let outcome = await handler.handle(.getListeningStats)
        XCTAssertTrue(outcome.isFailure)
        XCTAssertEqual(outcome.spokenDialog,
                       "Stats aren't ready yet — open Listening Stats in YourPods first.")
    }

    /// Siri reads the live action map, not a cache frozen at the last Listening Stats visit (audit 10.2).
    func test_getListeningStats_countsListeningAfterTheCacheWasBuilt() async throws {
        let profileId = "siri-stats-fresh"
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let manager = PodcastManager(modelContext: container.mainContext)
        defer {
            manager.clearProfileData(profileId: profileId)      // loadActionMap migrated the blob into a profile file
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
            UserDefaults.standard.removeObject(forKey: "episodeActionMap")
            ListeningStatsService.clearCache()
        }
        ListeningStatsService.saveToCache(.empty)               // built before today's listening
        let today = EpisodeAction(podcast: "https://siri-stats.example/feed", episode: "https://siri-stats.example/1.mp3",
                                  guid: "siri-stats-1", action: "play", timestamp: Int(Date().timeIntervalSince1970),
                                  position: 600, started: 0, total: 3600, device: "t")
        UserDefaults.standard.set(try JSONEncoder().encode(["siri-stats-1": today]), forKey: "episodeActionMap")
        manager.loadActionMap()
        let h = SiriIntentHandler(audio: audio, player: player, settings: settings, sleepTimer: sleepTimer,
                                  podcastManager: manager, downloadManager: nil, navigationState: nil,
                                  chapterCoordinator: nil)

        let outcome = await h.handle(.getListeningStats)

        guard case .stats(let snapshot, _) = outcome else { return XCTFail("expected stats, got \(outcome.spokenDialog)") }
        XCTAssertEqual(snapshot.minutesToday, 10, "Siri must count listening that happened after the cache was built")
    }

    func test_downloadQueue_reportsNothingToDownload_whenQueueEmpty() async {
        // Rebuild handler WITH a real DownloadManager for this case.
        let dl = DownloadManager()
        let h = SiriIntentHandler(audio: audio, player: player, settings: settings,
                                  sleepTimer: sleepTimer, podcastManager: nil,
                                  downloadManager: dl, navigationState: nil,
                                  chapterCoordinator: nil)
        let outcome = await h.handle(.downloadQueue)
        XCTAssertEqual(outcome.spokenDialog, "Your queue is empty.")
    }

    /// Siri's downloads go through `DownloadManager.download(_:)`, so each one has a record before its transfer starts
    /// The authorization header holds the transfer at the injectable protected-feed downloader.
    func test_downloadQueue_writesARecordForEachEpisodeItStarts() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let dl = DownloadManager(downloadsDirectory: fixture.directory)
        try await dl.waitUntilReady()
        await dl.waitForSettledOperations()   // a request is decided once launch rehydration has finished
        let gate = DownloadTestGate()
        dl.protectedDownloader = { _ in await gate.wait(); throw URLError(.cancelled) }
        var item = makeItem(id: "siri-dq1", title: "Queued by Siri")
        item.authHeaders = ["Authorization": "fixture"]
        audio.appendToQueue([item])
        let h = SiriIntentHandler(audio: audio, player: player, settings: settings,
                                  sleepTimer: sleepTimer, podcastManager: nil,
                                  downloadManager: dl, navigationState: nil,
                                  chapterCoordinator: nil)

        let outcome = await h.handle(.downloadQueue)

        XCTAssertFalse(outcome.isFailure)
        XCTAssertEqual(dl.record(for: "siri-dq1")?.title, "Queued by Siri")
        XCTAssertNotNil(dl.activeDownloads["siri-dq1"])
        await gate.open()
        await dl.waitForRecordWrites()
        await dl.waitForSettledOperations()
    }

    /// "Download my queue" with one queued episode, under `policy` on a network that is `isExpensive` or not.
    /// Returns the outcome and the sessions the transport was asked to start a transfer on.
    private func downloadQueue(policy: AutoDownloadNetworkPolicy, isExpensive: Bool) async throws
        -> (IntentOutcome, [DownloadSessionKind]) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("siri-dl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = FakeDownloadTransport()
        let dl = DownloadManager(downloadsDirectory: dir, transport: fake)
        try await dl.waitUntilReady()
        await dl.waitForSettledOperations()   // a request is decided once launch rehydration has finished
        let suite = "siri-dl-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let scoped = SettingsManager(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        scoped.autoDownloadNetworkPolicy = policy
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcasts = PodcastManager(modelContext: container.mainContext)   // the handler holds it weakly
        podcasts.networkMonitor = MockNetworkMonitor(isExpensive: isExpensive)
        let h = SiriIntentHandler(audio: audio, player: player, settings: scoped, sleepTimer: sleepTimer,
                                  podcastManager: podcasts, downloadManager: dl, navigationState: nil,
                                  chapterCoordinator: nil)
        audio.appendToQueue([QueueItem(id: "siri-q", title: "Q", podcastTitle: "P", audioUrl: "https://s.example/q.mp3",
                                       artworkUrl: nil, durationSeconds: nil, podcastUrl: "", pubDate: nil)])

        let outcome = await h.handle(.downloadQueue)
        await dl.waitForSettledOperations()
        await dl.waitForRecordWrites()   // drain before the defer removes the directory
        return (outcome, fake.started.map(\.session))
    }

    func test_downloadQueue_underWiFiOnly_onCellular_waitsForWiFiInsteadOfSkipping() async throws {
        let (outcome, sessions) = try await downloadQueue(policy: .wifiOnly, isExpensive: true)

        XCTAssertFalse(outcome.isFailure)
        XCTAssertEqual(sessions, [.wifiOnly],
                       "Siri has said 'Downloading': Wi-Fi Only on cellular queues for Wi-Fi, it never skips")
    }

    /// The other policies: Siri never skips, so Cellular Only on Wi-Fi still downloads, and every
    /// policy other than Wi-Fi Only uses any network.
    func test_downloadQueue_underEveryOtherPolicy_startsAtOnceOnAnyNetwork() async throws {
        let cases: [(AutoDownloadNetworkPolicy, Bool)] = [
            (.cellularOnly, false), (.cellularOnly, true), (.wifiAndCellular, false), (.wifiAndCellular, true),
        ]
        for (index, (policy, isExpensive)) in cases.enumerated() {
            let (outcome, sessions) = try await downloadQueue(policy: policy, isExpensive: isExpensive)
            XCTAssertFalse(outcome.isFailure, "case \(index): \(policy)")
            XCTAssertEqual(sessions, [.anyNetwork], "case \(index): \(policy) expensive=\(isExpensive)")
        }
    }
}

/// A real `AudioManager` over a silent local file, with an isolated queue store, so a Siri command can be
/// awaited through a real load. `SiriIntentHandlerTests` shares its fixture with nothing else.
@MainActor
private final class PlayableSiriWorld {
    static let feedUrl = "https://library.example.com/feed"
    struct NoSession: AudioSessionActivating { func activate() async {} }

    let audio: AudioManager
    let player: PlayerManager
    let handler: SiriIntentHandler
    private let media: PlayableAudioFixture
    private let defaults: UserDefaults
    private let suite: String
    private let container: ModelContainer?

    init(settings: SettingsManager, sleepTimer: SleepTimerManager, withLibrary: Bool = false) throws {
        suite = "SiriPlayableWorld-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        media = try PlayableAudioFixture()
        audio = AudioManager(sessionActivator: NoSession(), queueDefaults: defaults)
        // Offline, so the load skips the 5 s redirect HEAD and plays the file URL directly.
        audio.networkMonitor = MockNetworkMonitor(isConnected: false)
        player = PlayerManager(audioManager: audio)
        var podcasts: PodcastManager?
        var holder: ModelContainer?
        if withLibrary {
            let container = try ModelContainer(for: Podcast.self, Episode.self,
                                               configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let manager = PodcastManager(modelContext: container.mainContext)
            let podcast = Podcast(url: Self.feedUrl, title: "Library Show")
            container.mainContext.insert(podcast)
            for (guid, title, age) in [("newest", "Newest", 0.0), ("older", "Older", 86_400.0)] {
                let episode = Episode(guid: guid, title: title, audioUrl: media.url.absoluteString,
                                      pubDate: Date(timeIntervalSince1970: 1_800_000_000 - age),
                                      durationSeconds: 1, podcast: podcast)
                container.mainContext.insert(episode)
            }
            try container.mainContext.save()
            manager.subscriptions = [podcast]
            player.podcastManager = manager
            podcasts = manager
            holder = container
        }
        container = holder
        handler = SiriIntentHandler(
            audio: audio, player: player, settings: settings, sleepTimer: sleepTimer,
            podcastManager: podcasts, downloadManager: nil, navigationState: nil,
            chapterCoordinator: nil)
    }

    /// `item` with the silent file attached, so its load does not need the network.
    func playable(_ item: QueueItem) -> QueueItem {
        var item = item
        item.localFileUrl = media.url
        return item
    }

    func cleanUp() {
        audio.stop()
        media.cleanUp()
        defaults.removePersistentDomain(forName: suite)
    }
}
