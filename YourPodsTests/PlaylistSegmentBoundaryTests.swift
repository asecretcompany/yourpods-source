import XCTest
import MediaPlayer
@testable import YourPods

/// A bounded segment is a `QueueItem`
/// carrying `startSec`/`endSec`, played continuously against the ORIGINAL episode audio.
///
/// It reuses the clip bound (`ClipPlaybackState`) rather than adding a parallel mechanism:
/// the item's range arms the same bound, with one difference — at its end a segment
/// reports the hand-off instead of pausing. So the contract is
/// the clip's, plus:
/// - reaching `endSec` reports the end once and never completes, advances Up Next, or
///   marks anything played;
/// - next / previous (the player, the lock screen, headphones, CarPlay) go to the next
///   or previous segment, never to Up Next;
/// - a seek never drops the bound, and a resume after the last moment re-arms it — the
///   player can never run on into uncurated episode audio;
/// - `episode.playbackUrl` is fetched verbatim: P3 never rewrites it;
/// - a segment never joins Up Next, never persists as the episode to resume, and never
///   takes part in the leave hooks.
///
/// Every segment here starts at 0 so the load never reaches `await player.seek` — which
/// hangs xcodebuild on an asset that never loads — and the playhead is then placed with
/// the position seam. Ticks go through `testablePlayerTick`, the observer's own body.
@MainActor
final class PlaylistSegmentBoundaryTests: XCTestCase {
    private var fixture: AudioPersistenceFixture!

    override func setUp() async throws {
        try await super.setUp()
        fixture = try AudioPersistenceFixture()
        clearPersistedQueue()
    }

    override func tearDown() async throws {
        clearPersistedQueue()
        try fixture.cleanUp()
        fixture = nil
        try await super.tearDown()
    }

    private func clearPersistedQueue() {
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition", "savedPlaybackEventTime"] {
            fixture.defaults.removeObject(forKey: key)
        }
    }

    private static let duration = 3600

    private func regular(_ id: String, position: Int = 0) -> QueueItem {
        QueueItem(id: id, title: "Episode \(id)", podcastTitle: "Pod",
                  audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil,
                  durationSeconds: Self.duration, positionSeconds: position,
                  podcastUrl: "https://example.com/feed", pubDate: nil)
    }

    private func segment(_ moment: String, end: Int = 90, url: String? = nil,
                         privacyMode: Bool = false, skipOutro: Int = 0) -> QueueItem {
        QueueItem(id: QueueItem.playlistSegmentIdPrefix + moment, title: "Moment \(moment)",
                  podcastTitle: "Pod", audioUrl: url ?? "https://cdn.example.com/\(moment).mp3",
                  artworkUrl: nil, durationSeconds: Self.duration, positionSeconds: 0,
                  podcastUrl: "https://example.com/feed", pubDate: nil,
                  skipOutroSeconds: skipOutro, privacyMode: privacyMode,
                  startSec: 0, endSec: end)
    }

    private func manager() -> AudioManager {
        AudioManager(urlResolver: GatedURLResolver(), queueDefaults: fixture.defaults,
                     queueSnapshotStore: QueueSnapshotStore(fileURL: fixture.fileURL, legacy: QueueLegacyState(capturing: fixture.defaults)))
    }

    /// `manager()` once its queue restoration has landed, as it has long before any run in the app. Until it lands, an Up Next
    /// edit and a Play are deferred (`deferQueueOperation`), and on a loaded machine that can be after the test's assertions.
    private func readyManager() async -> AudioManager {
        let manager = manager()
        do { try await manager.awaitQueueRestoration() } catch { XCTFail("queue restoration failed: \(error)") }
        return manager
    }

    /// `m1` loaded through the production path inside a session, playing, playhead at `at`.
    private func playingSegment(_ item: QueueItem? = nil, at position: TimeInterval) async -> (AudioManager, [SegmentPlaybackEvent]) {
        let manager = await readyManager()
        manager.beginSegmentSession()
        await manager.playEpisode(item ?? segment("m1"))
        manager.testableSetPlaybackState(position: position, duration: TimeInterval(Self.duration))
        return (manager, [])
    }

    // MARK: - QueueItem stays backward-compatible

    /// Queues persisted by every earlier build have no range keys; they must decode as
    /// ordinary episodes.
    func test_aQueueItemPersistedBeforeSegments_decodesAsAnOrdinaryEpisode() throws {
        let legacy = #"""
        {"id":"g1","title":"T","podcastTitle":"P","audioUrl":"https://e/1.mp3","podcastUrl":"https://e/f",
         "positionSeconds":42,"skipIntroSeconds":0,"skipOutroSeconds":0,"playbackSpeed":1,"privacyMode":false}
        """#
        let item = try JSONDecoder().decode(QueueItem.self, from: Data(legacy.utf8))

        XCTAssertNil(item.startSec)
        XCTAssertNil(item.endSec)
        XCTAssertFalse(item.isPlaylistSegment)
        XCTAssertNil(item.segmentRange)
    }

    /// Round-trips through the same encoder `persistQueue` uses; an older build decoding
    /// it ignores the two extra keys (`JSONDecoder` skips unknown keys).
    func test_aSegmentItem_roundTripsItsRange() throws {
        let data = try JSONEncoder().encode(segment("m1", end: 90))
        let back = try JSONDecoder().decode(QueueItem.self, from: data)

        XCTAssertEqual(back.startSec, 0)
        XCTAssertEqual(back.endSec, 90)
        XCTAssertEqual(back.segmentRange, PlaybackClipRange(startSec: 0, endSec: 90, onEnd: .handOff))
    }

    /// The watch wire is an explicit dictionary, not `Codable`: no segment key reaches the
    /// watch (the one key added since is the feed's `podcastUrl`), and the phone does not
    /// hand the watch a playlist moment to download.
    func test_theWatchQueuePayload_isUnchanged_andNeverCarriesASegment() async {
        let payload = WatchService.queueItemPayload(segment("m1"), autoDownload: true)
        XCTAssertEqual(Set(payload.keys), ["id", "title", "album", "artist", "duration", "position", "url",
                                           "artUri", "autoDownload", "isAvailableOnPhone", "podcastUrl"])

        let (manager, _) = await playingSegment(at: 10)
        manager.appendToQueue([regular("up-next")])
        let service = WatchService.shared
        let previous = service.audioManager
        service.audioManager = manager
        defer { service.audioManager = previous }
        let ids = service.buildQueuePayload().compactMap { $0["id"] as? String }
        XCTAssertEqual(ids, ["up-next"], "a playlist moment must not be sent to the watch as the current episode")
    }

    // MARK: - The bound

    func test_aSegmentItem_armsAHandOffBound_fromItsOwnRange() async {
        let (manager, _) = await playingSegment(at: 0)

        XCTAssertEqual(manager.clipState,
                       .armed(itemId: QueueItem.playlistSegmentIdPrefix + "m1",
                              range: PlaybackClipRange(startSec: 0, endSec: 90, onEnd: .handOff)))
    }

    func test_reachingTheSegmentEnd_handsOff_withoutPausingCompletingOrTouchingUpNext() async {
        let (manager, _) = await playingSegment(at: 89.5)
        manager.appendToQueue([regular("up-next")])
        var events: [SegmentPlaybackEvent] = []
        var completed: [String] = []
        manager.onSegmentEvent = { events.append($0) }
        manager.onEpisodeCompleted = { completed.append($0.id) }

        manager.testablePlayerTick(90)

        XCTAssertEqual(events, [.reachedEnd(itemId: QueueItem.playlistSegmentIdPrefix + "m1")])
        XCTAssertEqual(completed, [], "a moment ending must never complete the episode")
        XCTAssertEqual(manager.queue.map(\.id), ["up-next"], "a moment ending must never consume Up Next")
        XCTAssertEqual(manager.currentItem?.id, QueueItem.playlistSegmentIdPrefix + "m1",
                       "the playlist, not the engine, decides what plays next")
        XCTAssertTrue(manager.wantsPlaybackForTest, "handing off is not a pause — the next moment loads straight in")
    }

    func test_EDGE_theSegmentEndIsReportedOnce() async {
        let (manager, _) = await playingSegment(at: 89.5)
        var events: [SegmentPlaybackEvent] = []
        manager.onSegmentEvent = { events.append($0) }

        manager.testablePlayerTick(90)
        manager.testablePlayerTick(90.5)

        XCTAssertEqual(events.count, 1, "two reports would advance the playlist twice")
    }

    /// A moment whose end is the file's end arrives as an end-of-item notification.
    func test_naturalEndOfItem_insideASegment_handsOff_notACompletion() async {
        let (manager, _) = await playingSegment(segment("m1", end: 3600), at: 3600)
        manager.appendToQueue([regular("up-next")])
        var events: [SegmentPlaybackEvent] = []
        var completed: [String] = []
        manager.onSegmentEvent = { events.append($0) }
        manager.onEpisodeCompleted = { completed.append($0.id) }

        manager.testableDeliverEndOfItem()

        XCTAssertEqual(events, [.reachedEnd(itemId: QueueItem.playlistSegmentIdPrefix + "m1")])
        XCTAssertEqual(completed, [])
        XCTAssertEqual(manager.queue.map(\.id), ["up-next"])
    }

    /// Unlike a clip, a seek (drift nudge, scrubbing) keeps the bound: the moment still
    /// ends at its end, and a seek past it moves on to the next moment.
    func test_aSeek_neverDropsTheSegmentBound() async {
        let (manager, _) = await playingSegment(at: 40)
        var events: [SegmentPlaybackEvent] = []
        manager.onSegmentEvent = { events.append($0) }

        manager.seek(to: 2000)
        manager.testablePlayerTick(2000)

        XCTAssertEqual(events, [.reachedEnd(itemId: QueueItem.playlistSegmentIdPrefix + "m1")],
                       "a seek outside the moment must not release playback into uncurated audio")
    }

    func test_skipOutro_neverFiresInASegment() async {
        let (manager, _) = await playingSegment(segment("m1", end: 3590, skipOutro: 30), at: 3575)
        manager.appendToQueue([regular("up-next")])
        var completed: [String] = []
        manager.onEpisodeCompleted = { completed.append($0.id) }

        XCTAssertFalse(manager.testableShouldSkipOutro())
        manager.testablePlayerTick(3575)

        XCTAssertEqual(completed, [])
        XCTAssertEqual(manager.queue.map(\.id), ["up-next"])
    }

    /// After the LAST moment ends the playlist pauses there. Any plain "play" — lock
    /// screen, CarPlay, headphones — must not run on past `endSec`.
    func test_EDGE_resumingAfterTheLastMoment_reArmsTheBound() async {
        let (manager, _) = await playingSegment(at: 89.5)
        var events: [SegmentPlaybackEvent] = []
        manager.onSegmentEvent = { events.append($0) }
        manager.testablePlayerTick(90)
        manager.pause()   // what the playlist does when nothing is left

        manager.play()
        manager.testableSetPlaybackState(position: 90.5, duration: TimeInterval(Self.duration))
        manager.testablePlayerTick(90.5)

        XCTAssertEqual(events.filter { if case .reachedEnd = $0 { return true } else { return false } }.count, 2,
                       "a resume at the end must hand off again, not continue the episode")
    }

    /// `testableHandlePlaybackCompleted` is the synchronous mirror many completion tests
    /// drive in place of the observer. It must end a bound exactly as production does —
    /// a moment hands off, a clip pauses — never complete the episode or pop Up Next.
    func test_theCompletionMirror_endsABound_likeProduction() async {
        let clip = PlaybackClipRange(startSec: 3500, endSec: 3600)
        let momentId = QueueItem.playlistSegmentIdPrefix + "m1"
        let cases: [(name: String, isSegment: Bool, events: [SegmentPlaybackEvent], clipAfter: ClipPlaybackState)] = [
            ("a playlist moment", true, [.reachedEnd(itemId: momentId)],
             .ended(itemId: momentId, range: PlaybackClipRange(startSec: 0, endSec: 3600, onEnd: .handOff))),
            ("a shared clip", false, [], .ended(itemId: "ep", range: clip)),
        ]
        for c in cases {
            let manager = await readyManager()
            if c.isSegment {
                manager.beginSegmentSession()
                await manager.playEpisode(segment("m1", end: 3600))
            } else {
                await manager.playEpisode(regular("ep"), clip: clip)
            }
            manager.testableSetPlaybackState(position: 3600, duration: TimeInterval(Self.duration))
            manager.appendToQueue([regular("up-next")])
            var events: [SegmentPlaybackEvent] = []
            var completed: [String] = []
            manager.onSegmentEvent = { events.append($0) }
            manager.onEpisodeCompleted = { completed.append($0.id) }

            let result = manager.testableHandlePlaybackCompleted()

            XCTAssertNil(result.next, "\(c.name): the mirror advanced Up Next at a bound's end")
            XCTAssertEqual(manager.queue.map(\.id), ["up-next"], c.name)
            XCTAssertEqual(completed, [], "\(c.name): the mirror completed the episode")
            XCTAssertEqual(events, c.events, c.name)
            XCTAssertEqual(manager.clipState, c.clipAfter, c.name)
        }
    }

    // MARK: - Routing next / previous

    func test_nextAndPrevious_inAScreenRun_goToThePlaylist_neverToUpNext() async {
        let (manager, _) = await playingSegment(at: 40)
        manager.appendToQueue([regular("up-next")])
        var events: [SegmentPlaybackEvent] = []
        var completed: [String] = []
        manager.onSegmentEvent = { events.append($0) }
        manager.onEpisodeCompleted = { completed.append($0.id) }

        manager.skipToNext(intent: .byPosition)
        manager.skipToNext(intent: .finished)
        manager.executeRemoteAction(.nextEpisode)
        manager.skipToPrevious()
        manager.executeRemoteAction(.previousEpisode)

        XCTAssertEqual(events, [.requestNext, .requestNext, .requestNext, .requestPrevious, .requestPrevious])
        XCTAssertEqual(completed, [], "no route to 'next' may complete the underlying episode")
        XCTAssertEqual(manager.queue.map(\.id), ["up-next"])
        XCTAssertFalse(manager.testableIsAdvancingQueue)
    }

    // MARK: - Pause / resume are reported

    func test_pauseAndResume_ofASegment_areReported() async {
        let (manager, _) = await playingSegment(at: 40)
        var events: [SegmentPlaybackEvent] = []
        manager.onSegmentEvent = { events.append($0) }

        manager.pause()
        manager.play()

        XCTAssertEqual(events, [.paused, .resumed])
    }

    /// Control: an ordinary episode reports nothing to the playlist.
    func test_anOrdinaryEpisode_reportsNoSegmentEvents() async {
        let manager = manager()
        await manager.playEpisode(regular("ep"))
        var events: [SegmentPlaybackEvent] = []
        manager.onSegmentEvent = { events.append($0) }

        manager.pause()
        manager.play()
        manager.skipToPrevious()

        XCTAssertEqual(events, [])
    }

    // MARK: - P3 never touches playbackUrl

    /// The segment player fetches `episode.playbackUrl` VERBATIM. URL
    /// pinning is the DAI mitigation; a stripped URL can resolve to a different ad cut.
    func test_aSegmentsURL_isFetchedVerbatim_evenWithPrivacyModeOn() async {
        let tracked = "https://dts.podtrac.com/redirect.mp3/cdn.example.com/show/ep1.mp3?sig=abc"
        let manager = manager()
        manager.beginSegmentSession()

        await manager.playEpisode(segment("m1", url: tracked, privacyMode: true))

        XCTAssertEqual(manager.testableLoadedAssetUrl(), tracked)
    }

    /// Control: the same URL on an ordinary P3 episode IS stripped.
    func test_anOrdinaryP3Episode_isStillStripped() async {
        let tracked = "https://dts.podtrac.com/redirect.mp3/cdn.example.com/show/ep1.mp3?sig=abc"
        let manager = manager()
        var item = regular("ep")
        item = QueueItem(id: item.id, title: item.title, podcastTitle: item.podcastTitle, audioUrl: tracked,
                         artworkUrl: nil, durationSeconds: Self.duration, podcastUrl: item.podcastUrl,
                         pubDate: nil, privacyMode: true)

        await manager.playEpisode(item)

        XCTAssertNotEqual(manager.testableLoadedAssetUrl(), tracked)
    }

    // MARK: - Up Next and the leave hooks

    func test_aSegment_isNeverPreservedIntoUpNext() async {
        let (manager, _) = await playingSegment(at: 40)

        await manager.playEpisode(regular("ep"), preserveCurrent: true)

        XCTAssertFalse(manager.queue.contains { $0.isPlaylistSegment }, "a moment leaked into Up Next")
    }

    /// Entering a playlist from an episode near its end is not the listener finishing it,
    /// and neither side of a moment switch is the listener leaving an episode.
    func test_theLeaveHooks_neverFireAcrossASegmentSwitch() async {
        let manager = manager()
        await manager.playEpisode(regular("ep"))
        manager.testableSetPlaybackState(position: 3590, duration: TimeInterval(Self.duration))
        var willChange: [String] = []
        var completed: [String] = []
        manager.onItemWillChange = { willChange.append($0.id) }
        manager.onEpisodeCompleted = { completed.append($0.id) }

        manager.beginSegmentSession()
        await manager.playEpisode(segment("m1"))
        await manager.playEpisode(segment("m2"))

        XCTAssertEqual(willChange, [], "the leave hook pushes the outgoing position — a playlist switch must not")
        XCTAssertEqual(completed, [], "entering a playlist near an episode's end marked it played")
    }

    // MARK: - The session

    /// A relaunch mid-playlist comes back to the listener's own episode, never a moment
    /// with no playlist around it.
    func test_duringASession_theStashedEpisodeIsPersisted_notTheSegment() async throws {
        let manager = manager()
        await manager.playEpisode(regular("ep"))
        manager.testableSetPlaybackState(position: 1234, duration: TimeInterval(Self.duration))

        manager.beginSegmentSession()
        await manager.playEpisode(segment("m1"))
        manager.testableSetPlaybackState(position: 45, duration: TimeInterval(Self.duration))
        _ = try await manager.flushQueuePersistence()

        let data = try XCTUnwrap(fixture.defaults.data(forKey: "savedCurrentItem"))
        let saved = try JSONDecoder().decode(QueueItem.self, from: data)
        XCTAssertEqual(saved.id, "ep")
        XCTAssertEqual(saved.positionSeconds, 1234)
        XCTAssertEqual(fixture.defaults.double(forKey: "savedCurrentPosition"), 1234)
    }

    func test_EDGE_restoreQueue_dropsAPersistedSegment() async throws {
        let data = try JSONEncoder().encode(segment("m1"))
        fixture.defaults.set(data, forKey: "savedCurrentItem")

        let manager = manager()
        try await manager.restoreQueue()

        XCTAssertNil(manager.currentItem)
    }

    /// Leaving a playlist puts the listener's episode back exactly where it was, paused,
    /// without loading it — so nothing reaches the network until they press play.
    func test_endSegmentSession_restoresTheStashedEpisode_pausedAndUnloaded() async {
        let manager = manager()
        await manager.playEpisode(regular("ep"))
        manager.testableSetPlaybackState(position: 1234, duration: TimeInterval(Self.duration))
        manager.beginSegmentSession()
        await manager.playEpisode(segment("m1"))
        var changed: [String] = []
        manager.onItemChanged = { changed.append($0?.id ?? "nil") }

        manager.endSegmentSession()

        XCTAssertEqual(manager.currentItem?.id, "ep")
        XCTAssertEqual(manager.currentPosition, 1234)
        XCTAssertFalse(manager.isPlaying)
        XCTAssertFalse(manager.wantsPlaybackForTest)
        XCTAssertFalse(manager.isInSegmentSession)
        XCTAssertEqual(manager.clipState, .none)
        XCTAssertEqual(changed, [], "restoring must not announce a new episode (that triggers a now-playing push)")
    }

    func test_endSegmentSession_withNothingStashed_leavesThePlayerEmpty() async {
        let manager = manager()
        manager.beginSegmentSession()
        await manager.playEpisode(segment("m1"))

        manager.endSegmentSession()

        XCTAssertNil(manager.currentItem)
        XCTAssertFalse(manager.isInSegmentSession)
    }

    /// A session over nothing parked: the run's automatic entry from Up Next hands the episode over (plan P3) and sets
    /// nothing aside, so the end of the session has nothing to put back.
    func test_endSegmentSession_notRestoringParked_leavesThePlayerEmpty() async {
        let manager = manager()
        await manager.playEpisode(regular("ep"))
        manager.testableSetPlaybackState(position: 1234, duration: TimeInterval(Self.duration))
        manager.beginSegmentSession()
        await manager.playEpisode(segment("m1"))
        XCTAssertEqual(manager.segmentSession?.item?.id, "ep", "precondition: the episode is parked")
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [MPMediaItemPropertyTitle: "stale"]

        manager.endSegmentSession(restoringParked: false)
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo, "Now Playing is cleared, not left on the dropped episode")

        XCTAssertNil(manager.currentItem)
        XCTAssertEqual(manager.currentPosition, 0)
        XCTAssertEqual(manager.currentDuration, 0)
        XCTAssertFalse(manager.isInSegmentSession)
        XCTAssertFalse(manager.isPlaying)
        XCTAssertFalse(manager.wantsPlaybackForTest)
        XCTAssertEqual(manager.clipState, .none)
    }

    func test_beginSegmentSession_notParking_setsNothingAside() async {
        let manager = manager()
        await manager.playEpisode(regular("ep"))
        manager.testableSetPlaybackState(position: 1234, duration: TimeInterval(Self.duration))
        var left: [String] = []
        manager.onItemWillChange = { left.append($0.id) }

        manager.beginSegmentSession(parkingCurrent: false)

        XCTAssertTrue(manager.isInSegmentSession)
        XCTAssertNil(manager.segmentSession?.item, "nothing is set aside")
        XCTAssertEqual(manager.segmentSession?.position, 0)
        XCTAssertEqual(left, ["ep"], "the episode is handed over through the leave hook instead (plan P3)")
        XCTAssertFalse(manager.isPlaying)
        XCTAssertFalse(manager.wantsPlaybackForTest)
    }

    /// The hand-over is the leave hook's, not a blanket completion: an episode left near its end counts as finished, one left
    /// at 1200 s does not.
    func test_beginSegmentSession_notParking_appliesTheLeaveRuleToTheEpisodeItHandsOver() async {
        for (position, expected) in [(TimeInterval(3599), ["ep"]), (TimeInterval(1200), [])] as [(TimeInterval, [String])] {
            let manager = manager()
            await manager.playEpisode(regular("ep"))
            manager.testableSetPlaybackState(position: position, duration: TimeInterval(Self.duration))
            var completed: [String] = []
            manager.onEpisodeCompleted = { completed.append($0.id) }

            manager.beginSegmentSession(parkingCurrent: false)

            XCTAssertEqual(completed, expected, "left at \(Int(position)) s")
        }
    }

    /// A tapped clip run parks the episode, and is owed a completion only if the run hands over to an episode. So
    /// the session records, at the park, whether the episode was past its completion point, and completes nothing itself. A
    /// duration of 0 is unknown, never finished (`EpisodeCompletionRule.leavingImpliesCompletion`).
    func test_beginSegmentSession_parking_recordsWhetherTheEpisodeWasPastItsCompletionPoint_andCompletesNothing_table() async {
        let rows: [(name: String, position: TimeInterval, duration: TimeInterval, expected: UltraParkedCompletion)] = [
            ("past the completion point", 3599, TimeInterval(Self.duration), .due),
            ("half way", 1200, TimeInterval(Self.duration), .notReached),
            ("EDGE: past the point of an episode of unknown length", 3599, 0, .notReached),
        ]
        for row in rows {
            let manager = manager()
            await manager.playEpisode(regular("ep"))
            manager.testableSetPlaybackState(position: row.position, duration: row.duration)
            var completed: [String] = []
            manager.onEpisodeCompleted = { completed.append($0.id) }

            manager.beginSegmentSession()

            XCTAssertEqual(manager.segmentSession?.parkedCompletion, row.expected, row.name)
            XCTAssertEqual(completed, [], "\(row.name): parking completes nothing, the hand-over decides")
            XCTAssertEqual(manager.segmentSession?.item?.id, "ep", "\(row.name): precondition: the episode is parked")
        }
    }

    /// The listener chose an episode (a list, CarPlay, Siri): the playlist is over.
    func test_playingAnOrdinaryEpisode_endsTheSession() async {
        let (manager, _) = await playingSegment(at: 40)
        var events: [SegmentPlaybackEvent] = []
        manager.onSegmentEvent = { events.append($0) }

        await manager.playEpisode(regular("ep"))

        // On purpose: the engine tells a play-over from a stop, so the run can tell Keep listening from Stop.
        XCTAssertEqual(events, [.sessionReplaced(byItemId: "ep")])
        XCTAssertFalse(manager.isInSegmentSession)
        XCTAssertEqual(manager.clipState, .none)
    }

    func test_stop_endsTheSession() async {
        let (manager, _) = await playingSegment(at: 40)
        var events: [SegmentPlaybackEvent] = []
        manager.onSegmentEvent = { events.append($0) }

        manager.stop()

        XCTAssertEqual(events, [.sessionEnded])
        XCTAssertFalse(manager.isInSegmentSession)
    }

    // MARK: - The playback clock across a session

    /// A clock that moves on every read, so a stamp made at any moment differs from every other.
    private final class SteppingClock {
        private var current = Date(timeIntervalSince1970: 10_000)
        func now() -> Date {
            current = current.addingTimeInterval(1)
            return current
        }
    }

    /// A run writes nothing about the listener's episode. Every part's load, play and pause stamps the playback
    /// clock and marks this launch as having observed playback, and the Pro sync and the background flush push an episode as
    /// "now playing" once it is observed. So an episode restored into the mini player and never touched must come out of a
    /// session exactly as untouched as it went in: unobserved, with the stamp it was restored with (and the same one on disk).
    func test_aSession_overARestoredEpisodeNobodyTouched_leavesItUnobserved_withTheStampItWasRestoredWith() async throws {
        let restoredStamp = Date(timeIntervalSince1970: 1_000)
        fixture.defaults.set(try JSONEncoder().encode(regular("ep", position: 1234)), forKey: "savedCurrentItem")
        fixture.defaults.set(1234.0, forKey: "savedCurrentPosition")
        fixture.defaults.set(restoredStamp, forKey: "savedPlaybackEventTime")
        let manager = AudioManager(now: SteppingClock().now, urlResolver: GatedURLResolver(), queueDefaults: fixture.defaults,
                                   queueSnapshotStore: QueueSnapshotStore(fileURL: fixture.fileURL, legacy: QueueLegacyState(capturing: fixture.defaults)))
        try await manager.restoreQueue()
        XCTAssertEqual(manager.currentItem?.id, "ep", "precondition: the episode was restored")
        XCTAssertFalse(manager.playbackObservedThisLaunch, "precondition: a restore is not an observation")
        XCTAssertEqual(manager.playbackEventTime, restoredStamp, "precondition: the stamp came from disk")

        manager.beginSegmentSession()
        await manager.playEpisode(segment("m1"))
        XCTAssertTrue(manager.playbackObservedThisLaunch, "precondition: a part's own load is an observation while the session is open")
        XCTAssertNotEqual(manager.playbackEventTime, restoredStamp, "precondition: and it stamps the clock")

        manager.endSegmentSession()

        XCTAssertFalse(manager.playbackObservedThisLaunch,
                       "the run's loads must not leave the untouched episode looking observed: the next sync would push it as now-playing")
        XCTAssertEqual(manager.playbackEventTime, restoredStamp, "the stamp is the one it was restored with")
        XCTAssertEqual(fixture.defaults.object(forKey: "savedPlaybackEventTime") as? Date, restoredStamp,
                       "and that is what the session's end persisted")
    }

    /// An episode that WAS playing is paused by the session itself, which is a real change to it: that pause's stamp and the
    /// observed flag are what come back, not the later stamps of the parts.
    func test_aSession_overAnEpisodeThatWasPlaying_keepsTheStampOfItsOwnPause_andStaysObserved() async {
        let manager = AudioManager(now: SteppingClock().now, urlResolver: GatedURLResolver(), queueDefaults: fixture.defaults,
                                   queueSnapshotStore: QueueSnapshotStore(fileURL: fixture.fileURL, legacy: QueueLegacyState(capturing: fixture.defaults)))
        await manager.playEpisode(regular("ep"))
        manager.testableSetPlaybackState(position: 1234, duration: TimeInterval(Self.duration))
        // Seeded, as the interruption tests do: the load of a made-up address never reaches the state production reaches through
        // play(), and what this test is about starts from "the listener's episode is playing".
        manager.setWantsPlaybackForTest(true)
        let beforeTheSession = manager.playbackEventTime

        manager.beginSegmentSession()
        let afterThePause = manager.playbackEventTime
        XCTAssertGreaterThan(afterThePause, beforeTheSession, "precondition: beginning the session paused it, which stamped the clock")
        await manager.playEpisode(segment("m1"))
        XCTAssertGreaterThan(manager.playbackEventTime, afterThePause, "precondition: the part's load stamped it again")

        manager.endSegmentSession()

        XCTAssertTrue(manager.playbackObservedThisLaunch, "it was observed before the run and stays so")
        XCTAssertEqual(manager.playbackEventTime, afterThePause, "the stamp is the pause the session made, not the parts' later ones")
    }

    // MARK: - A part that cannot play

    /// Stream recovery gave up on a part: the run's driver must hear it, because a failed part ends the
    /// run and never skips ahead. An ordinary episode's failure is the listener's to see and raises nothing.
    func test_exhaustedRecovery_onASegmentItem_reportsFailed_andAnEpisodeDoesNot() {
        let manager = manager()
        var events: [SegmentPlaybackEvent] = []
        manager.onSegmentEvent = { events.append($0) }

        manager.currentItem = segment("m1")
        manager.enterPlaybackFailedState()
        XCTAssertEqual(events, [.failed(itemId: QueueItem.playlistSegmentIdPrefix + "m1")],
                       "exactly one failure report, for the part that failed")

        // A fresh engine for the ordinary episode: once a failure is on screen the report is spent,
        // so reusing this one would pass whatever the item is.
        let other = self.manager()
        var otherEvents: [SegmentPlaybackEvent] = []
        other.onSegmentEvent = { otherEvents.append($0) }
        other.currentItem = regular("ep")
        other.enterPlaybackFailedState()
        XCTAssertEqual(otherEvents, [], "an ordinary episode's failure is not a segment event")
    }

    /// The same report through the production route: the retry budget is spent, the next error is terminal.
    /// One report, and no retry scheduled behind it.
    func test_spentRetryBudget_onASegmentItem_reportsFailedOnce_andRetriesNothing() {
        let manager = manager()
        manager.currentItem = segment("m1")
        manager.testableRecoveryAttempts = AudioManager.testableMaxRecoveryAttempts
        var events: [SegmentPlaybackEvent] = []
        manager.onSegmentEvent = { events.append($0) }

        manager.testableHandlePlaybackError(NSError(domain: "PlaylistSegmentBoundaryTests", code: -1))

        XCTAssertEqual(events, [.failed(itemId: QueueItem.playlistSegmentIdPrefix + "m1")])
        XCTAssertNil(manager.pendingRecoveryTaskForTest, "a failed part must not be retried past the cap")
        XCTAssertFalse(manager.intendsPlayback)
    }

    /// One stream failure reaches `handlePlaybackError` twice: `AVPlayerItemFailedToPlayToEndTime` and the item
    /// status KVO both report it. On the failure that spends the budget both reach the terminal route, but it is
    /// one failure, so the run's driver must hear one report (it would otherwise end the run twice).
    func test_theExhaustingFailure_deliveredTwice_reportsFailedOnce() {
        let manager = manager()
        manager.currentItem = segment("m1")
        manager.testableRecoveryAttempts = AudioManager.testableMaxRecoveryAttempts
        var events: [SegmentPlaybackEvent] = []
        manager.onSegmentEvent = { events.append($0) }
        let error = NSError(domain: "PlaylistSegmentBoundaryTests", code: -1)

        manager.testableHandlePlaybackError(error)
        manager.testableHandlePlaybackError(error)

        XCTAssertEqual(events, [.failed(itemId: QueueItem.playlistSegmentIdPrefix + "m1")],
                       "one terminal failure delivered twice is one report")
    }

    /// EDGE: the report is once per failure, not once per engine. Every load starts by clearing the error
    /// (`playEpisode`), and the next part's own terminal failure then reports again.
    func test_aLaterPartsFailure_afterTheErrorWasCleared_reportsAgain() {
        let manager = manager()
        manager.currentItem = segment("m1")
        manager.testableRecoveryAttempts = AudioManager.testableMaxRecoveryAttempts
        var events: [SegmentPlaybackEvent] = []
        manager.onSegmentEvent = { events.append($0) }
        let error = NSError(domain: "PlaylistSegmentBoundaryTests", code: -1)
        manager.testableHandlePlaybackError(error)

        // What the next part's load does first, without a real stream behind it.
        manager.errorMessage = nil
        manager.currentItem = segment("m2")
        manager.testableRecoveryAttempts = AudioManager.testableMaxRecoveryAttempts
        manager.testableHandlePlaybackError(error)
        manager.testableHandlePlaybackError(error)

        XCTAssertEqual(events, [.failed(itemId: QueueItem.playlistSegmentIdPrefix + "m1"),
                                .failed(itemId: QueueItem.playlistSegmentIdPrefix + "m2")])
    }

    /// The clip banner (Replay Clip / Play Full Episode) is for shared clips; offering
    /// "Play Full Episode" on a moment would run past its end.
    func test_theClipBanner_isNeverShownForASegment() async {
        let (manager, _) = await playingSegment(at: 40)

        XCTAssertEqual(ClipPlaybackBanner.visibleState(manager.clipState, for: manager.currentItem), .none)
    }

    // MARK: - One end, two observers (audit 02.9 follow-up)

    /// The reverse-order twin of `AudioManagerEpisodeSwitchTests.test_endOfItem_deliveredByBothObservers_isHandledOnce`:
    /// the notification first, then the `currentItem → nil` fallback. A hand-off keeps `isPlaying`, so the fallback
    /// still qualifies; run again, it would pause the finished moment and stamp a stop nobody made.
    func test_endOfAMoment_notificationThenFallback_isHandledOnce() async throws {
        let manager = manager()
        manager.beginSegmentSession()
        await manager.playEpisode(segment("m1", end: Self.duration), autoPlay: false)   // the engine never starts: no rate KVO
        let loaded = try XCTUnwrap(manager.testableActivePlayerItem)
        manager.testableSetPlaybackState(position: TimeInterval(Self.duration), duration: TimeInterval(Self.duration))
        manager.isPlaying = true
        manager.setWantsPlaybackForTest(true)
        var events: [SegmentPlaybackEvent] = []
        manager.onSegmentEvent = { events.append($0) }

        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: loaded)
        let deadline = Date().addingTimeInterval(5)
        while events.isEmpty, Date() < deadline { await Task.yield() }
        XCTAssertEqual(events, [.reachedEnd(itemId: QueueItem.playlistSegmentIdPrefix + "m1")], "precondition: the moment handed off")
        XCTAssertTrue(manager.isPlaying, "precondition: a hand-off keeps the playing state")
        let stamps = manager.localPlaybackEvents

        // `.advance` drops the ended item, then the fallback's block runs. Delivered through the seam, in this turn,
        // so no other engine callback (the rate KVO mirrors `isPlaying` too) can land between the two.
        manager.testableRemoveAllPlayerItems()
        manager.testableDeliverCurrentItemChanged()

        XCTAssertEqual(manager.localPlaybackEvents, stamps, "the same end, delivered again, stamps nothing")
        XCTAssertTrue(manager.isPlaying, "and pauses nothing")
        XCTAssertEqual(events.count, 1)
        manager.stop()
    }
}
