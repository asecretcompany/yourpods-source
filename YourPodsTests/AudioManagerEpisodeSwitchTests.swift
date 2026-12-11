import XCTest
import AVFoundation
import os
@testable import YourPods

/// The episode-switch window: while `playEpisode` loads a new item, `currentItem` already
/// names the INCOMING episode but the engine still holds the OUTGOING item, which keeps
/// ticking and can still report a failure. Everything the outgoing item does in that window
/// must not be attributed to the incoming episode. And the two edges beside it, where an end
/// or a media-services reset lands between one episode and the next.
///
/// Each test stages the exact window through the production entry points: the outgoing
/// episode is loaded for real (a playable local file), the incoming one is a stream parked
/// in URL resolution, and the outgoing item's clock is delivered through
/// `testableDeliverPlayerClock`, the periodic observer's own body.
@MainActor
final class AudioManagerEpisodeSwitchTests: XCTestCase {

    // MARK: - Outgoing item's clock (audio-4, audio-5, gap3-1)

    /// audio-4. The listener is 40 minutes into episode A and opens a shared clip on B
    /// (`0...30s`). A's tick used to be judged against B's clip end; `finishClip()` then
    /// called `pause()`, which abandons the in-flight load, leaving "clip ended" and no audio.
    func test_aSharedClipOpenedWhileAnotherEpisodePlaysPastItsEnd_isNotEndedByTheOutgoingEpisodesTick() async throws {
        let h = try await SwitchHarness()
        let outgoing = try await h.playOutgoingEpisode(at: 2400)
        let clip = PlaybackClipRange(startSec: 0, endSec: 30)
        let parked = await h.startSwitch(to: h.episodeB(), clip: clip)
        XCTAssertTrue(parked, "scaffolding: B's load must be parked in URL resolution")

        h.manager.testableDeliverPlayerClock(2467, from: outgoing)

        XCTAssertEqual(h.manager.clipState, .armed(itemId: "ep-b", range: clip),
                       "episode A's playhead (41:07) was judged against B's clip end (0:30): the clip ended before it began")
        XCTAssertTrue(h.manager.testableIsLoadingNewEpisode,
                      "the clip's own load was abandoned (finishClip -> pause() cancels an in-flight load)")
        XCTAssertTrue(h.manager.wantsPlaybackForTest, "the listener never paused anything")
        await h.finish()
    }

    /// Control for the test above: the attribution must not be so strict that the clip's
    /// own episode can never end its clip. Once B's load has completed, B's tick ends it.
    func test_theLoadedEpisodesOwnTick_stillEndsItsClip() async throws {
        let h = try await SwitchHarness()
        _ = try await h.playOutgoingEpisode(at: 2400)
        let clip = PlaybackClipRange(startSec: 0, endSec: 30)
        _ = await h.startSwitch(to: h.episodeB(), clip: clip)
        await h.resolver.releaseAll()
        await h.loadingB?.value
        XCTAssertEqual(h.manager.testablePlayerItemUrl, h.fixtureB.url, "scaffolding: B must be the loaded item")
        XCTAssertEqual(h.manager.clipState, .armed(itemId: "ep-b", range: clip), "scaffolding: the clip is still armed")
        let loaded = try XCTUnwrap(h.manager.testableActivePlayerItem)

        h.manager.testableDeliverPlayerClock(31, from: loaded)

        XCTAssertEqual(h.manager.clipState, .ended(itemId: "ep-b", range: clip),
                       "B's own tick past its clip end must still end the clip")
        await h.finish()
    }

    /// audio-5. Skip Outro is 30s. The listener is at 45:00 of a 60-minute episode A and
    /// taps a 20-minute episode B. A's tick (45:00 >= 19:30) used to satisfy B's outro mark:
    /// B was reported completed (played on every device) and the queue advanced back to A.
    func test_theOutgoingEpisodesTick_cannotTriggerSkipOutroForTheIncomingEpisode() async throws {
        let h = try await SwitchHarness()
        let outgoing = try await h.playOutgoingEpisode(at: 2400)
        var completed: [String] = []
        h.manager.onEpisodeCompleted = { completed.append($0.id) }
        let parked = await h.startSwitch(to: h.episodeB(duration: 1200, skipOutro: 30), preserveCurrent: true)
        XCTAssertTrue(parked, "scaffolding: B's load must be parked in URL resolution")
        XCTAssertEqual(h.manager.queue.map(\.id), ["ep-a"], "scaffolding: A was preserved at the head of Up Next")

        h.manager.testableDeliverPlayerClock(2700, from: outgoing)

        XCTAssertEqual(completed, [],
                       "A's playhead satisfied B's skip-outro mark: B was reported finished before a second of it played")
        XCTAssertEqual(h.manager.currentItem?.id, "ep-b")
        XCTAssertEqual(h.manager.queue.map(\.id), ["ep-a"], "the queue must not have advanced back to A")
        XCTAssertFalse(h.manager.testableIsAdvancingQueue)
        await h.finish()
    }

    /// gap3-1. A is playing at 41:07; the user taps B (saved at 10:00) and pauses inside the
    /// URL-resolution window (a call, a route loss, a sleep timer). A's tick used to
    /// overwrite `currentPosition`, so pause left B holding A's playhead: the next play
    /// cold-started B at 41:07 and the 5 s progress path wrote that offset to B's row.
    func test_pausingMidSwitch_leavesTheIncomingEpisodesOwnPosition_notTheOutgoingPlayhead() async throws {
        let h = try await SwitchHarness()
        let outgoing = try await h.playOutgoingEpisode(at: 2400)
        var seen: [TimeInterval] = []
        h.manager.onPositionChanged = { seen.append($0) }
        let parked = await h.startSwitch(to: h.episodeB(position: 600))
        XCTAssertTrue(parked, "scaffolding: B's load must be parked in URL resolution")

        h.manager.testableDeliverPlayerClock(2467, from: outgoing)
        h.manager.pause()

        XCTAssertEqual(h.manager.currentItem?.id, "ep-b")
        XCTAssertEqual(h.manager.currentPosition, 600, accuracy: 0.001,
                       "B was left holding episode A's playhead (41:07) as its resume position")
        XCTAssertEqual(seen, [], "A's clock was published as position progress for the incoming episode")
        await h.finish()
    }

    // MARK: - Advance re-entrancy across the load (xsurface-2)

    /// xsurface-2. Mark Played twice (CarPlay button, Siri, Mac menu): the first call advances A
    /// to B, and `playEpisode` used to clear `isAdvancingQueue` as its first statement. The second
    /// call then passed every re-entry guard, took `currentItem` (already B) as the episode being
    /// finished and reported B completed, on every device, before a second of it had played.
    /// The flag must stay up until the transition's own load returns.
    func test_aSecondSkipWhileAnAdvanceIsLoading_isRefused_andDoesNotCompleteTheIncomingEpisode() async throws {
        let h = try await SwitchHarness()
        _ = try await h.playOutgoingEpisode(at: 600)
        var completed: [String] = []
        h.manager.onEpisodeCompleted = { completed.append($0.id) }
        h.manager.appendToQueue([h.episodeB(), makeEpisode("ep-c")])

        h.manager.skipToNext()
        let parked = await waitForCalls(h.resolver, 1)
        XCTAssertTrue(parked, "scaffolding: B's load must be parked in URL resolution")
        XCTAssertEqual(h.manager.currentItem?.id, "ep-b", "scaffolding: B is the incoming episode")
        XCTAssertEqual(completed, ["ep-a"], "scaffolding: A was reported finished by the first skip")
        XCTAssertTrue(h.manager.testableIsAdvancingQueue,
                      "the advance is still in flight: the re-entry latch must stay raised for the whole load")

        h.manager.skipToNext()

        XCTAssertEqual(completed, ["ep-a"], "the second skip reported B finished before it had played")
        XCTAssertEqual(h.manager.currentItem?.id, "ep-b", "the second skip must not move the transition")
        let resolutions = await h.resolver.calls
        XCTAssertEqual(resolutions, 1, "the second skip must not start another load")
        await h.finish()
    }

    /// The latch the test above relies on must still come down: once the advance's load has
    /// returned, a later skip is an ordinary skip again. A latch left raised silently switches
    /// Skip Outro, Mark Played and every Next press off for the rest of the process.
    func test_theAdvanceLatch_comesDownWhenTheAdvancesLoadReturns() async throws {
        let h = try await SwitchHarness()
        _ = try await h.playOutgoingEpisode(at: 600)
        h.manager.appendToQueue([h.episodeB(), makeEpisode("ep-c")])
        h.manager.skipToNext()
        let parked = await waitForCalls(h.resolver, 1)
        XCTAssertTrue(parked, "scaffolding: B's load must be parked in URL resolution")

        await h.resolver.releaseAll()
        let settled = await pollUntil { !h.manager.testableIsAdvancingQueue && !h.manager.testableIsLoadingNewEpisode }

        XCTAssertTrue(settled, "the advance latch outlived the load that owned it")
        XCTAssertEqual(h.manager.testablePlayerItemUrl, h.fixtureB.url, "scaffolding: B must have loaded")
        await h.finish()
    }

    // MARK: - Up Next's head changes during an advance (xsurface-3)

    /// xsurface-3, during the load. A's end advanced to B, and B is still resolving its URL when a
    /// queue write changes the head: a Play Next, a Pro pull from the Mac menu-bar panel, a drag to
    /// the top. The load fenced itself on `queue.first == B`, so the head change made its ownership
    /// check fail with the generation unchanged, and the cleanup meant for a SUPERSEDED load ran:
    /// intent dropped, player paused and emptied. Audio stopped with B shown as the paused episode.
    func test_aQueueEditThatChangesTheHeadDuringALoad_doesNotStopThePlaybackBeingLoaded() async throws {
        let h = try await SwitchHarness()
        _ = try await h.playOutgoingEpisode(at: 600)
        h.manager.appendToQueue([h.episodeB(), makeEpisode("ep-c")])
        h.manager.skipToNext()
        let parked = await waitForCalls(h.resolver, 1)
        XCTAssertTrue(parked, "scaffolding: B's load must be parked in URL resolution")

        h.manager.insertNext([makeEpisode("ep-d")])
        XCTAssertEqual(h.manager.queue.first?.id, "ep-d", "scaffolding: the head changed during the load")
        await h.resolver.releaseAll()
        let loaded = await pollUntil { h.manager.testablePlayerItemUrl == h.fixtureB.url && !h.manager.testableIsLoadingNewEpisode }

        XCTAssertTrue(loaded, "the head change abandoned B's load and emptied the engine: silence")
        XCTAssertTrue(h.manager.wantsPlaybackForTest, "the listener never asked playback to stop")
        XCTAssertGreaterThanOrEqual(h.manager.testableEngineStartCount, 1, "the engine was never started for B")
        XCTAssertEqual(h.manager.currentItem?.id, "ep-b")
        XCTAssertEqual(h.manager.queue.map(\.id), ["ep-d", "ep-c"], "B left Up Next, and the edit stays")
        await h.finish()
    }

    // MARK: - Next never means the episode that is already loaded (gap2-1)

    /// gap2-1, interrupted load. Auto-advance reaches B and the route drops mid-load
    /// (`pause()` abandons the load). B is `currentItem`, paused, and was never played. Next
    /// (head unit, lock screen) must go on to C. It used to take `queue[0]`, which was B itself:
    /// B started again and C was never reached.
    func test_nextAfterTheLoadOfTheEpisodeAdvancedToWasInterrupted_goesPastIt() async throws {
        let h = try await SwitchHarness()
        _ = try await h.playOutgoingEpisode(at: 600)
        h.manager.appendToQueue([h.episodeB(), makeEpisode("ep-c")])
        h.manager.skipToNext()
        let parked = await waitForCalls(h.resolver, 1)
        XCTAssertTrue(parked, "scaffolding: B's load must be parked in URL resolution")
        h.manager.pause()
        XCTAssertEqual(h.manager.currentItem?.id, "ep-b", "scaffolding: B is the paused current episode")
        var completed: [String] = []
        h.manager.onEpisodeCompleted = { completed.append($0.id) }

        h.manager.skipToNext(intent: .byPosition)

        let advanced = await pollUntil { h.manager.currentItem?.id == "ep-c" }
        XCTAssertTrue(advanced, "Next reloaded B, the episode already current, instead of reaching C")
        XCTAssertEqual(completed, [], "B never played: skipping it is not a completion")
        await h.finish()
    }

    /// gap2-1, failed load. B's enclosure URL does not parse, so its load bails with the
    /// "invalid URL" error and B stays current. Next on the failing episode used to re-target
    /// it forever (it was still `queue[0]`); it must move on to C.
    func test_nextOnAnEpisodeWhoseLoadFailed_goesPastIt() async throws {
        let h = try await SwitchHarness()
        _ = try await h.playOutgoingEpisode(at: 600)
        await h.resolver.releaseAll()
        let broken = QueueItem(
            id: "ep-b", title: "Episode ep-b", podcastTitle: "Pod", audioUrl: "", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 0, podcastUrl: "https://example.com/feed", pubDate: nil
        )
        h.manager.appendToQueue([broken, makeEpisode("ep-c")])
        h.manager.skipToNext()
        let failed = await pollUntil { h.manager.errorMessage != nil && !h.manager.testableIsAdvancingQueue }
        XCTAssertTrue(failed, "scaffolding: B's load must have bailed on its invalid URL")
        XCTAssertEqual(h.manager.currentItem?.id, "ep-b", "scaffolding: B is the current (failed) episode")

        h.manager.skipToNext(intent: .byPosition)

        let advanced = await pollUntil { h.manager.currentItem?.id == "ep-c" }
        XCTAssertTrue(advanced, "Next on the failing episode re-targeted it instead of reaching C")
        await h.finish()
    }

    /// gap2-1, persisted state. Builds up to 26.10 b7 could persist the episode being loaded as
    /// both the saved current item and the head of the saved queue. Restoring both verbatim put
    /// it in the mini player AND at the top of Up Next, uploaded it into server Up Next as well
    /// as the now-playing row, and made Next replay it.
    func test_restoreQueue_dropsAQueueEntryThatIsAlsoTheCurrentItem() async throws {
        let h = try await SwitchHarness()
        h.manager.currentItem = h.episodeB()
        h.manager.replaceQueue([h.episodeB(), makeEpisode("ep-c")])
        _ = try await h.manager.flushQueuePersistence()
        let relaunched = AudioManager(urlResolver: h.resolver, sessionActivator: NoSession(), queueDefaults: h.defaults,
                                      queueSnapshotStore: QueueSnapshotStore(fileURL: h.queueFile))

        try await relaunched.restoreQueue()

        XCTAssertEqual(relaunched.currentItem?.id, "ep-b")
        XCTAssertEqual(relaunched.queue.map(\.id), ["ep-c"], "the current episode was restored into Up Next as well")
    }

    // MARK: - Up Next is upcoming-only while a load is in flight (xsurface-5)

    /// Starts A -> B (B a stream parked in URL resolution) with Up Next [B, C], recording what
    /// every Pro-push trigger would have serialized: `queue` plus the current episode at the
    /// moment `onQueueMembershipChanged` fired (the debounced push reads `audioManager.queue`).
    private func startAdvance(_ h: SwitchHarness, trace: Trace) async throws {
        _ = try await h.playOutgoingEpisode(at: 600)
        h.manager.appendToQueue([h.episodeB(), makeEpisode("ep-c")])
        h.manager.onQueueMembershipChanged = { [weak manager = h.manager] in
            guard let manager else { return }
            trace.pushes.append(manager.queue.map(\.id) + [manager.currentItem.map { "current:" + $0.id } ?? "current:nil"])
        }
        h.manager.skipToNext()
        let parked = await waitForCalls(h.resolver, 1)
        XCTAssertTrue(parked, "scaffolding: B's load must be parked in URL resolution")
        XCTAssertEqual(h.manager.currentItem?.id, "ep-b", "scaffolding: B is the incoming episode")
    }

    @MainActor private final class Trace { var pushes: [[String]] = [] }

    /// xsurface-5 (the sync contract top rule 1: clients must not inject the now-playing episode
    /// into the queue). Up Next is what the Pro push, CarPlay, the Watch and the widget
    /// serialize. During B's load B was both `currentItem` and `queue[0]`, so a push that landed
    /// in the window uploaded B into server Up Next while it was also the now-playing row.
    func test_aProQueuePushDuringALoad_neverContainsTheCurrentEpisode() async throws {
        let h = try await SwitchHarness()
        let trace = Trace()
        try await startAdvance(h, trace: trace)

        XCTAssertEqual(h.manager.queue.map(\.id), ["ep-c"], "the episode being loaded is still listed as upcoming")
        XCTAssertFalse(trace.pushes.isEmpty, "scaffolding: adopting B is a membership change and schedules a push")
        for push in trace.pushes {
            XCTAssertFalse(push.contains("ep-b") && push.contains("current:ep-b"),
                           "a push built at this moment lists the now-playing episode in Up Next: \(push)")
        }
        await h.finish()
    }

    /// The same window, a pause (call, route loss) later. B is the paused current episode and
    /// must not also head Up Next: that duplicate is what CarPlay, the Watch and a restore
    /// would otherwise show, and what Next used to replay.
    func test_pausingMidLoad_leavesTheEpisodeCurrentAndOutOfUpNext() async throws {
        let h = try await SwitchHarness()
        try await startAdvance(h, trace: Trace())

        h.manager.pause()

        XCTAssertEqual(h.manager.currentItem?.id, "ep-b")
        XCTAssertEqual(h.manager.queue.map(\.id), ["ep-c"], "the paused current episode is also listed in Up Next")
        await h.finish()
    }

    /// Stopping while the load is in flight abandons the episode without ever having played it.
    /// It was taken out of Up Next when the load adopted it, so it goes back to the head rather
    /// than vanishing from the listener's queue.
    func test_stoppingMidLoad_putsTheEpisodeBackAtTheHeadOfUpNext() async throws {
        let h = try await SwitchHarness()
        try await startAdvance(h, trace: Trace())

        h.manager.stop()

        XCTAssertNil(h.manager.currentItem)
        XCTAssertEqual(h.manager.queue.map(\.id), ["ep-b", "ep-c"], "the abandoned episode was dropped from Up Next")
        await h.finish()
    }

    /// A newer explicit load that does not preserve the current episode (a Mac menu pick, a
    /// shared-episode preview, an adopt) replaces B while B's load is still in flight. B was taken
    /// out of Up Next at adoption and the listener never heard it, so it goes back to the head:
    /// replacing a load must not silently delete an unheard episode from the queue.
    func test_aNonPreservingLoadThatReplacesALoadInFlight_putsTheUnheardEpisodeBackAtTheHead() async throws {
        let h = try await SwitchHarness()
        try await startAdvance(h, trace: Trace())

        var replacement = makeEpisode("ep-x")
        replacement.localFileUrl = h.fixtureA.url   // loads without a URL resolve, which the harness parks
        await h.manager.playEpisode(replacement, autoPlay: false)

        XCTAssertEqual(h.manager.currentItem?.id, "ep-x")
        XCTAssertEqual(h.manager.queue.map(\.id), ["ep-b", "ep-c"], "the replaced, unheard episode was dropped from Up Next")
        await h.finish()
    }

    /// Control: Next is not a replacement. The listener pressed Next on an episode they picked
    /// from Up Next while it was still loading; skipping it drops it, as skipping any episode does.
    func test_skippingAnEpisodePickedFromUpNextWhileItLoads_doesNotPutItBack() async throws {
        let h = try await SwitchHarness()
        _ = try await h.playOutgoingEpisode(at: 600)
        h.manager.appendToQueue([h.episodeB(), makeEpisode("ep-c"), makeEpisode("ep-d")])
        let parked = await h.startSwitch(to: h.episodeB())
        XCTAssertTrue(parked, "scaffolding: B's load must be parked in URL resolution")
        XCTAssertEqual(h.manager.queue.map(\.id), ["ep-c", "ep-d"], "scaffolding: B left Up Next when its load began")

        h.manager.skipToNext(intent: .byPosition)

        let advanced = await pollUntil { h.manager.currentItem?.id == "ep-c" }
        XCTAssertTrue(advanced, "scaffolding: Next must have moved on to C")
        XCTAssertEqual(h.manager.queue.map(\.id), ["ep-d"], "the skipped episode came back into Up Next")
        await h.finish()
    }

    /// `resumePlayback()` (widget, Siri, the Mac menu) with nothing current starts the head of Up
    /// Next. It used to take the head out of Up Next itself before loading, so the load had
    /// nothing to adopt and a stop during it lost the episode; it now leaves that to the load,
    /// like every other way of starting the head.
    func test_resumePlaybackWithNothingCurrent_leavesTheHeadToTheLoad_soAStopPutsItBack() async throws {
        let h = try await SwitchHarness()
        h.manager.appendToQueue([h.episodeB(), makeEpisode("ep-c")])
        let manager = h.manager
        let resuming = Task { await manager.resumePlayback() }
        let parked = await waitForCalls(h.resolver, 1)
        XCTAssertTrue(parked, "scaffolding: the head's load must be parked in URL resolution")
        XCTAssertEqual(h.manager.currentItem?.id, "ep-b", "scaffolding: B is the incoming episode")

        h.manager.stop()

        XCTAssertEqual(h.manager.queue.map(\.id), ["ep-b", "ep-c"], "the abandoned head was lost from Up Next")
        await h.resolver.releaseAll()
        await resuming.value
        await h.finish()
    }

    /// The put-back belongs to a load that was in flight. Once B has loaded and played, stopping
    /// it is an ordinary stop of the current episode: B must not reappear in Up Next.
    func test_stoppingALoadedEpisode_doesNotRestoreItToUpNext() async throws {
        let h = try await SwitchHarness()
        try await startAdvance(h, trace: Trace())
        await h.resolver.releaseAll()
        let loaded = await pollUntil { h.manager.testablePlayerItemUrl == h.fixtureB.url && !h.manager.testableIsLoadingNewEpisode }
        XCTAssertTrue(loaded, "scaffolding: B must have loaded")

        h.manager.stop()

        XCTAssertEqual(h.manager.queue.map(\.id), ["ep-c"])
        await h.finish()
    }

    /// An episode played from outside Up Next (a list, search) was never in the queue, so
    /// stopping its load must not put anything there.
    func test_stoppingAnExplicitLoadOfAnEpisodeThatWasNotQueued_addsNothingToUpNext() async throws {
        let h = try await SwitchHarness()
        h.manager.appendToQueue([makeEpisode("ep-c")])
        let parked = await h.startSwitch(to: h.episodeB())
        XCTAssertTrue(parked, "scaffolding: B's load must be parked in URL resolution")

        h.manager.stop()

        XCTAssertEqual(h.manager.queue.map(\.id), ["ep-c"])
        await h.finish()
    }

    // MARK: - Cold start from the live position (gap2-2)

    /// gap2-2. `resumePlayback()` (the widget's Play, Siri's "play") cold-started an unloaded current
    /// item from `savedCurrentPosition`, a UserDefaults key `persistQueue` refreshes only on its
    /// 30 s timer (while dirty or playing) and on backgrounding. Two ordinary states leave it
    /// behind the live position: a cross-device adopt (`adoptRemotePosition` writes the in-memory
    /// position only) and a pause during a load (which unloads the player, putting a paused item with
    /// no AVPlayerItem into this branch). The load then seeks there AND stamps this device's playback
    /// clock `now`, so the next push carries a stale position that outranks the newer server state
    /// (the sync contract). `play()`'s own cold start already reads the live `currentPosition`.
    ///
    /// The seed is the seek target and what the next push reads, so it is asserted while the load is
    /// parked in URL resolution, after the position was seeded and the clock stamped.
    func test_resumePlayback_coldStartsFromTheLivePosition_notTheStalePersistedOne() async throws {
        enum Staleness: String, CaseIterable { case adoptedFromAnotherDevice, pausedDuringALoad }
        for staleness in Staleness.allCases {
            let h = try await SwitchHarness()
            let serverStamp = Date(timeIntervalSince1970: 1_000)
            let expected: TimeInterval
            switch staleness {
            case .adoptedFromAnotherDevice:
                // Restored at 13:48 and persisted there; the web player is at 36:07.
                var restored = h.episodeB(position: 828)
                restored.skipIntroSeconds = 0
                h.manager.currentItem = restored
                h.manager.currentPosition = 828
                h.defaults.set(828.0, forKey: "savedCurrentPosition")
                h.manager.adoptRemotePosition(2167, eventTime: serverStamp)
                expected = 2167
            case .pausedDuringALoad:
                // A was at 41:07 when last persisted; the listener tapped B (saved at 10:00) and
                // paused inside the URL-resolution window.
                _ = try await h.playOutgoingEpisode(at: 2467)
                h.defaults.set(2467.0, forKey: "savedCurrentPosition")
                let parked = await h.startSwitch(to: h.episodeB(position: 600))
                XCTAssertTrue(parked, "scaffolding: B's load must be parked in URL resolution")
                h.manager.pause()
                expected = 600
            }
            let callsBefore = await h.resolver.calls
            let resumedAt = Date()

            let manager = h.manager
            let resuming = Task { await manager.resumePlayback() }
            let parked = await waitForCalls(h.resolver, callsBefore + 1)
            XCTAssertTrue(parked, "scaffolding: the cold start must reach URL resolution (\(staleness.rawValue))")

            XCTAssertEqual(manager.currentPosition, expected, accuracy: 0.001,
                           "\(staleness.rawValue): the cold start was seeded from the stale persisted position, which is the seek target and the position the next push carries")
            XCTAssertGreaterThanOrEqual(manager.playbackEventTime, resumedAt,
                                        "\(staleness.rawValue): a local Play stamps the clock now, so the position it carries must be the live one")
            await h.resolver.releaseAll()
            await resuming.value
            await h.finish()
        }
    }

    // MARK: - Seeking an episode that is restored but not loaded (gap4-7)

    /// gap4-7. After a relaunch the current episode is restored into the mini player with nothing
    /// loaded. Siri's skip and restart, the widget's skip buttons, CarPlay and the lock screen all
    /// reach `seek(to:)`, which only drove the (empty) AVQueuePlayer: no position changed, yet the
    /// callers answered success, the widget had already drawn the optimistic position, and the next
    /// Play resumed at the old place. A seek on such an item now moves the position the cold start
    /// loads from (`currentPosition`, the item's own position, and the persisted copy a relaunch
    /// reads), so the answer callers give is true.
    func test_seekOnARestoredButUnloadedItem_movesTheColdStartPosition() async throws {
        let h = try await SwitchHarness()
        var restored = h.episodeB(position: 100)
        restored.skipIntroSeconds = 0
        h.manager.currentItem = restored
        h.manager.currentPosition = 100
        h.manager.testableSetPlaybackState(position: 100, duration: 3600)
        XCTAssertNil(h.manager.testablePlayerItemUrl, "scaffolding: nothing is loaded")

        // (call, expected position): absolute, relative, clamped to the start, clamped to the end.
        let steps: [(String, () -> Void, TimeInterval)] = [
            ("seek(to: 500)", { h.manager.seek(to: 500) }, 500),
            ("seekRelative(+30)", { h.manager.seekRelative(seconds: 30) }, 530),
            ("seekRelative(-9999)", { h.manager.seekRelative(seconds: -9999) }, 0),
            ("seek(to: 99999)", { h.manager.seek(to: 99_999) }, 3600),
            ("seek(to: 500)", { h.manager.seek(to: 500) }, 500),
        ]
        for (label, call, expected) in steps {
            call()
            XCTAssertEqual(h.manager.currentPosition, expected, accuracy: 0.001, "\(label): currentPosition")
            XCTAssertEqual(h.manager.currentItem?.positionSeconds, Int(expected), "\(label): the item's own position")
            _ = try await h.manager.flushQueuePersistence()
            XCTAssertEqual(h.defaults.double(forKey: "savedCurrentPosition"), expected, accuracy: 0.001,
                           "\(label): a relaunch must come back to the sought position")
        }

        // And the next Play really starts there: the cold start seeds from the live position.
        let manager = h.manager
        let resuming = Task { await manager.resumePlayback() }
        let parked = await waitForCalls(h.resolver, 1)
        XCTAssertTrue(parked, "scaffolding: the cold start must reach URL resolution")
        XCTAssertEqual(manager.currentPosition, 500, accuracy: 0.001, "Play resumed at the old position, not the sought one")
        await h.resolver.releaseAll()
        await resuming.value
        await h.finish()
    }

    /// Control: a seek on a LOADED item still goes through the player and writes no position of
    /// its own (the tick reports where the engine really is), so the new branch is not widened.
    func test_seekOnALoadedItem_stillLeavesThePositionToThePlayer() async throws {
        let h = try await SwitchHarness()
        _ = try await h.playOutgoingEpisode(at: 2400)
        let before = h.manager.currentItem?.positionSeconds

        h.manager.seek(to: 100)

        XCTAssertEqual(h.manager.currentItem?.positionSeconds, before, "a loaded seek rewrote the item's position")
        XCTAssertEqual(h.manager.currentPosition, 2400, accuracy: 0.001, "a loaded seek wrote a position the engine never reported")
        await h.finish()
    }

    /// Seeks must not synchronously encode or write Up Next on the main thread.
    /// The awaited receipt later commits the complete snapshot and updates its compatibility mirror.
    func test_seekOnUnloadedEpisode_doesNotRewriteQueue() async throws {
        let h = try await SwitchHarness()
        h.manager.currentItem = h.episodeB(position: 100)
        h.manager.testableSetPlaybackState(position: 100, duration: 3600)
        let saved = WriteInstrumentation.shared
        let writes = WriteInstrumentation(enabled: true)
        WriteInstrumentation.shared = writes
        defer { WriteInstrumentation.shared = saved }

        for target in [500.0, 600, 700] { h.manager.seek(to: target) }

        XCTAssertNil(writes.snapshot().defaultsWrites["queue"], "no queue write per seek")
        _ = try await h.manager.flushQueuePersistence()
        XCTAssertEqual(h.defaults.double(forKey: "savedCurrentPosition"), 700, accuracy: 0.001)
        let item = try XCTUnwrap(h.defaults.data(forKey: "savedCurrentItem"))
        XCTAssertEqual(try JSONDecoder().decode(QueueItem.self, from: item).positionSeconds, 700,
                       "a relaunch comes back to the sought position")
        await h.finish()
    }

    // MARK: - Playing before the download store is ready (gap4-1, gap4-2)

    /// gap4-1. In 26.10 the resolver that finds a downloaded file exists only after the download
    /// store's asynchronous repair (`download.whenReady`). A cold-start Play inside that window
    /// (CarPlay, AirPods, the widget, Siri) made its one-shot local-or-stream decision with no
    /// resolver and streamed an episode that was on disk. A load of an item that carries the
    /// `knownDownloaded` hint now waits, for at most `localResolverWaitSeconds`, for the resolver, then
    /// re-runs the local-file decision. It never waits for an item without the hint.
    func test_aColdStartOfAKnownDownload_waitsBoundedlyForTheResolver_thenPlaysTheFileInsteadOfStreaming() async throws {
        let h = try await SwitchHarness()
        let probe = ResolverWaitProbe()
        h.manager.localResolverWait = { await probe.wait($0) }
        var item = h.episodeB()
        item.knownDownloaded = true
        let manager = h.manager
        let loading = Task { await manager.playEpisode(item) }

        let waiting = await pollUntil { probe.requestedBounds.count == 1 }
        XCTAssertTrue(waiting, "a load of a known download with no resolver yet must wait for it")
        XCTAssertEqual(probe.requestedBounds, [AudioManager.localResolverWaitSeconds])
        XCTAssertEqual(AudioManager.localResolverWaitSeconds, 1, "the bound is part of the contract")
        let streamed = await h.resolver.calls
        XCTAssertEqual(streamed, 0, "the load must not start streaming while it waits")

        let file = h.fixtureA.url
        manager.rehydrateLocalFileUrls { $0.id == "ep-b" ? file : nil }   // the download store is ready
        await h.resolver.releaseAll()   // only a load that streams parks here; keeps a failing run from hanging
        await loading.value

        XCTAssertEqual(manager.testablePlayerItemUrl, file, "the episode was streamed although it is on disk")
        XCTAssertEqual(manager.currentItem?.localFileUrl, file)
        let resolutions = await h.resolver.calls
        XCTAssertEqual(resolutions, 0, "a downloaded episode must never touch the network resolver")
        probe.release()
        await h.finish()
    }

    /// The wait is bounded: when it runs out the load streams exactly as it always did.
    func test_theWaitForTheResolverIsBounded_andTheLoadThenStreams() async throws {
        let h = try await SwitchHarness()
        let probe = ResolverWaitProbe()
        probe.release()   // the bound elapses at once
        h.manager.localResolverWait = { await probe.wait($0) }
        var item = h.episodeB()
        item.knownDownloaded = true
        let manager = h.manager
        let loading = Task { await manager.playEpisode(item) }

        let streaming = await waitForCalls(h.resolver, 1)
        XCTAssertTrue(streaming, "once the bound ran out the load must fall back to streaming")
        await h.resolver.releaseAll()
        await loading.value

        XCTAssertEqual(probe.requestedBounds, [AudioManager.localResolverWaitSeconds])
        XCTAssertEqual(manager.testablePlayerItemUrl, h.fixtureB.url)
        await h.finish()
    }

    /// Streaming is the default and the fallback: the wait is only for an item that is KNOWN to be
    /// downloaded, only while there is no resolver, and never for a verified-source passage (which
    /// owns its own readiness wait).
    func test_noWaitUnlessTheItemIsKnownDownloadedAndThereIsNoResolverYet() async throws {
        struct Row { let label: String; let known: Bool; let resolverInstalled: Bool; let verified: Bool }
        let rows = [
            Row(label: "unknown item, no resolver", known: false, resolverInstalled: false, verified: false),
            Row(label: "known item, resolver installed (says not downloaded)", known: true, resolverInstalled: true, verified: false),
            Row(label: "known verified-source item, no resolver", known: true, resolverInstalled: false, verified: true),
        ]
        for row in rows {
            let h = try await SwitchHarness()
            let probe = ResolverWaitProbe()
            h.manager.localResolverWait = { await probe.wait($0) }
            if row.resolverInstalled { h.manager.rehydrateLocalFileUrls { _ in nil } }
            var item = h.episodeB()
            item.knownDownloaded = row.known
            if row.verified { item.localAudioResolutionPolicy = .verifiedSource; h.manager.refreshLocalAudioSources = {} }
            let manager = h.manager
            let loading = Task { await manager.playEpisode(item) }

            let streaming = await waitForCalls(h.resolver, 1)
            XCTAssertTrue(streaming, "\(row.label): must stream at once")
            XCTAssertEqual(probe.requestedBounds, [], "\(row.label): must not wait")
            await h.resolver.releaseAll()
            await loading.value
            if row.resolverInstalled {
                XCTAssertFalse(manager.currentItem?.knownDownloaded ?? true,
                               "\(row.label): the resolver said there is no file, so the hint must be cleared")
            }
            await h.finish()
        }
    }

    /// A loaded stream keeps its source when a matching download appears (its path is not attached),
    /// but the hint still follows the resolver so the NEXT cold start waits for the file.
    func test_aLoadedStreamKeepsItsSource_butItsDownloadHintFollowsTheResolver() async throws {
        let h = try await SwitchHarness()
        await h.resolver.releaseAll()
        await h.manager.playEpisode(h.episodeB())
        XCTAssertEqual(h.manager.testablePlayerItemUrl, h.fixtureB.url, "scaffolding: B is streaming")
        XCTAssertEqual(h.manager.currentItem?.knownDownloaded, false)

        let file = h.fixtureA.url
        h.manager.rehydrateLocalFileUrls { $0.id == "ep-b" ? file : nil }

        XCTAssertEqual(h.manager.testablePlayerItemUrl, h.fixtureB.url, "a playing stream must not be swapped for the file")
        XCTAssertNil(h.manager.currentItem?.localFileUrl)
        XCTAssertEqual(h.manager.currentItem?.knownDownloaded, true)
        await h.finish()
    }

    /// gap4-2. A stream that failed offline BEFORE the resolver existed parked in "offline, will
    /// retry" with the file on disk: `rehydrateLocalFileUrls` skipped the loaded failed item and nothing
    /// re-entered recovery, which otherwise waits for a disconnected-to-connected transition (minutes
    /// in a tunnel). Installing the resolver now retries from the file when an error is pending and the
    /// current item resolves; with no error pending, or nothing to resolve, it does nothing.
    func test_installingTheResolver_retriesAnOfflineWaitingStreamFromTheFile() async throws {
        struct Row { let label: String; let errorPending: Bool; let resolves: Bool; let recovers: Bool }
        let rows = [
            Row(label: "offline-waiting and the file is there", errorPending: true, resolves: true, recovers: true),
            Row(label: "offline-waiting but no file", errorPending: true, resolves: false, recovers: false),
            Row(label: "nothing wrong", errorPending: false, resolves: true, recovers: false),
        ]
        for row in rows {
            let h = try await SwitchHarness()
            // The first remote load (the harness's "stream" is a playable file) is in the player when it
            // fails offline, before any resolver exists: the state that was found stuck.
            h.manager.networkMonitor = MockNetworkMonitor(isConnected: false)
            await h.manager.playEpisode(h.episodeB())
            XCTAssertEqual(h.manager.testablePlayerItemUrl, h.fixtureB.url, "scaffolding: \(row.label)")
            if row.errorPending {
                h.manager.testableDeliverItemFailure(from: h.manager.testableActivePlayerItem,
                                                     error: NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))
                XCTAssertEqual(h.manager.errorMessage, PlaybackErrorCopy.offlineWillRetry, "scaffolding: \(row.label)")
                XCTAssertFalse(h.manager.isRecoveringForTest, "scaffolding: parked in the offline wait, not retrying")
            }

            let file = h.fixtureA.url
            h.manager.rehydrateLocalFileUrls { row.resolves && $0.id == "ep-b" ? file : nil }

            if row.recovers {
                let recovered = await pollUntil { h.manager.testablePlayerItemUrl == file }
                XCTAssertTrue(recovered, "\(row.label): the stream stayed stuck in the offline wait with the file on disk")
                XCTAssertNil(h.manager.errorMessage, "\(row.label)")
            } else {
                for _ in 0..<20 { await Task.yield() }
                XCTAssertEqual(h.manager.testablePlayerItemUrl, h.fixtureB.url, "\(row.label): nothing may be reloaded")
                XCTAssertNil(h.manager.pendingRecoveryTaskForTest, "\(row.label): no recovery may be scheduled")
                XCTAssertEqual(h.manager.errorMessage, row.errorPending ? PlaybackErrorCopy.offlineWillRetry : nil, "\(row.label)")
            }
            await h.finish()
        }
    }

    // MARK: - An awaitable skip (gap2-3-b)

    /// gap2-3-b. `skipToNext` used to discard the task `startQueueTransition` returns, so a caller
    /// that had to know when the next episode was actually loaded (Siri's "skip", which answers
    /// only after the transition) could observe nothing but the `isAdvancingQueue` latch. It now
    /// returns that task: awaiting it is awaiting the load, and the latch is down when it returns.
    func test_skipToNext_returnsTheTransitionSoACallerCanAwaitTheLoad() async throws {
        let h = try await SwitchHarness()
        _ = try await h.playOutgoingEpisode(at: 600)
        h.manager.appendToQueue([h.episodeB()])

        let transition = try XCTUnwrap(h.manager.skipToNext(intent: .byPosition),
                                       "skipToNext started an advance but handed the caller nothing to await")
        let parked = await waitForCalls(h.resolver, 1)
        XCTAssertTrue(parked, "scaffolding: B's load must be parked in URL resolution")
        XCTAssertTrue(h.manager.testableIsAdvancingQueue, "scaffolding: the advance is in flight")
        await h.resolver.releaseAll()
        await transition.value

        XCTAssertEqual(h.manager.testablePlayerItemUrl, h.fixtureB.url, "the returned task finished before B was loaded")
        XCTAssertEqual(h.manager.currentItem?.id, "ep-b")
        XCTAssertFalse(h.manager.testableIsAdvancingQueue, "the latch must be down when the awaited transition returns")
        await h.finish()
    }

    /// Every call that does not start an advance returns nil rather than a task that would let a
    /// caller believe a transition is under way: a re-entrant skip while one is loading, and
    /// "Next" with nothing in Up Next (which pauses an unfinished episode in place).
    func test_skipToNext_returnsNilWhenNoAdvanceStarts() async throws {
        let h = try await SwitchHarness()
        _ = try await h.playOutgoingEpisode(at: 600)
        XCTAssertNil(h.manager.skipToNext(intent: .byPosition), "an empty Up Next starts no transition")

        _ = try await h.playOutgoingEpisode(at: 600)
        h.manager.appendToQueue([h.episodeB(), makeEpisode("ep-c")])
        let first = h.manager.skipToNext(intent: .byPosition)
        let parked = await waitForCalls(h.resolver, 1)
        XCTAssertTrue(parked, "scaffolding: the first advance must be parked in URL resolution")
        XCTAssertNil(h.manager.skipToNext(intent: .byPosition), "a skip while an advance is loading must be refused")
        await h.resolver.releaseAll()
        await first?.value
        await h.finish()
    }

    // MARK: - Play with nothing current (gap4-4)

    /// gap4-4. The sleep timer's "stop after this episode" (or any `stop()`) leaves Up Next
    /// intact but `currentItem` nil, and a relaunch restores exactly that. Play from AirPods, a
    /// car head unit or the Live Activity calls `play()`, which only knew how to cold-start a
    /// restored current item: with none it started an empty player and set `isPlaying`, so
    /// nothing played, the toggle read "playing", and the next press paused nothing.
    func test_playWithNothingCurrentAndAnUpNextHead_startsTheHead() async throws {
        let h = try await SwitchHarness()
        await h.resolver.releaseAll()
        h.manager.appendToQueue([h.episodeB(), makeEpisode("ep-c")])
        XCTAssertNil(h.manager.currentItem, "scaffolding: nothing is current, Up Next has a head")

        h.manager.play()

        let started = await pollUntil { h.manager.testablePlayerItemUrl == h.fixtureB.url && !h.manager.testableIsLoadingNewEpisode }
        XCTAssertTrue(started, "Play with an Up Next head and nothing current started nothing")
        XCTAssertEqual(h.manager.currentItem?.id, "ep-b")
        XCTAssertEqual(h.manager.queue.map(\.id), ["ep-c"], "the started head left Up Next")
        XCTAssertTrue(h.manager.wantsPlaybackForTest)
        await h.finish()
    }

    /// A second Play before the first one's transition has entered `playEpisode` (a double press
    /// on a head unit) must not start the head twice: the transition is in flight and owns it.
    func test_aSecondPlayWhileTheHeadIsStarting_startsItOnce() async throws {
        let h = try await SwitchHarness()
        h.manager.appendToQueue([h.episodeB(), makeEpisode("ep-c")])

        h.manager.play()
        h.manager.play()
        let parked = await waitForCalls(h.resolver, 1)
        XCTAssertTrue(parked, "scaffolding: the head's load must be parked in URL resolution")

        let resolutions = await h.resolver.calls
        XCTAssertEqual(resolutions, 1, "the head was loaded more than once")
        XCTAssertEqual(h.manager.queue.map(\.id), ["ep-c"], "the second Play started the next head too")
        await h.finish()
    }

    /// gap4-4-rest. With nothing loaded, nothing current AND nothing in Up Next there is nothing to
    /// play, but `play()` still started the (empty) engine and set `isPlaying`: the mini player, the
    /// lock screen and the toggle then read "playing" over silence. It is now a logged no-op that
    /// touches nothing: no engine start, no `isPlaying`, no playback intent, no session claim and no
    /// playback-clock stamp (a Play that did nothing is not a playback event to publish).
    func test_playWithNothingToPlay_isALoggedNoOp_thatChangesNothing() async throws {
        let h = try await SwitchHarness()
        XCTAssertNil(h.manager.currentItem)
        XCTAssertTrue(h.manager.queue.isEmpty)
        XCTAssertNil(h.manager.testablePlayerItemUrl)
        let stampBefore = h.manager.playbackEventTime
        let startsBefore = h.manager.testableEngineStartCount

        h.manager.play()
        for _ in 0..<20 { await Task.yield() }   // and nothing deferred starts one either

        XCTAssertFalse(h.manager.isPlaying, "Play with nothing to play reported playing")
        XCTAssertEqual(h.manager.testableEngineStartCount, startsBefore, "Play started an empty engine")
        XCTAssertFalse(h.manager.wantsPlaybackForTest, "Play recorded an intent to play nothing")
        XCTAssertEqual(h.manager.playbackEventTime, stampBefore, "a Play that did nothing stamped the playback clock")
        await h.finish()
    }

    /// The no-op is only for "truly nothing". Each of the three things that give Play something to do
    /// still gets it: an item in the engine, a restored current item, an Up Next head.
    func test_playIsNotANoOp_whenAnythingIsLoadedCurrentOrQueued() async throws {
        enum Something: String, CaseIterable { case loadedInTheEngine, restoredCurrentItem, upNextHead }
        for something in Something.allCases {
            let h = try await SwitchHarness()
            await h.resolver.releaseAll()
            switch something {
            case .loadedInTheEngine: _ = try await h.playOutgoingEpisode(at: 10)
            case .restoredCurrentItem: h.manager.currentItem = h.episodeB()
            case .upNextHead: h.manager.appendToQueue([h.episodeB()])
            }
            h.manager.play()
            XCTAssertTrue(h.manager.wantsPlaybackForTest, something.rawValue)
            if something == .loadedInTheEngine {
                XCTAssertTrue(h.manager.isPlaying, something.rawValue)
            } else {
                let started = await pollUntil { h.manager.testablePlayerItemUrl == h.fixtureB.url && !h.manager.testableIsLoadingNewEpisode }
                XCTAssertTrue(started, "\(something.rawValue): Play must still load and start it")
            }
            await h.finish()
        }
    }

    // MARK: - Play during the switch window (extra-1)

    /// extra-1. A is loaded and paused, the listener taps B, and a Play lands (AirPods, an
    /// interruption ending, the lock screen) while B resolves its URL. The engine still holds A,
    /// so `play()` started A's audio under B's title, set `isPlaying`, and A kept playing until
    /// B's load replaced it seconds later. The load starts B itself when it is ready.
    func test_playWhileTheIncomingEpisodeResolves_doesNotResumeTheOutgoingEpisode() async throws {
        let h = try await SwitchHarness()
        _ = try await h.playOutgoingEpisode(at: 600)
        let parked = await h.startSwitch(to: h.episodeB())
        XCTAssertTrue(parked, "scaffolding: B's load must be parked in URL resolution")
        let startsBefore = h.manager.testableEngineStartCount

        h.manager.play()
        for _ in 0..<50 { await Task.yield() }   // let play()'s deferred session kick run too

        XCTAssertEqual(h.manager.testableEngineStartCount, startsBefore,
                       "Play started the engine while it still held the outgoing episode")
        XCTAssertFalse(h.manager.isPlaying, "Play reported playing for an episode that has not loaded")
        XCTAssertTrue(h.manager.wantsPlaybackForTest, "the listener's intent to play must stand")

        await h.resolver.releaseAll()
        await h.loadingB?.value
        XCTAssertEqual(h.manager.testablePlayerItemUrl, h.fixtureB.url, "scaffolding: B must have loaded")
        XCTAssertGreaterThan(h.manager.testableEngineStartCount, startsBefore, "B's own load must start it")
        await h.finish()
    }

    /// extra-1, paused load. The cross-device hand-off loads paused (`autoPlay: false`); a Play
    /// that lands mid-load is the listener's request and must not be swallowed: the load honors
    /// it when it finishes.
    func test_playWhileAPausedLoadResolves_startsItWhenItFinishes() async throws {
        let h = try await SwitchHarness()
        _ = try await h.playOutgoingEpisode(at: 600)
        let parked = await h.startSwitch(to: h.episodeB(), autoPlay: false)
        XCTAssertTrue(parked, "scaffolding: B's load must be parked in URL resolution")
        let startsBefore = h.manager.testableEngineStartCount
        XCTAssertFalse(h.manager.wantsPlaybackForTest, "scaffolding: a paused hand-off load wants no playback")

        h.manager.play()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(h.manager.testableEngineStartCount, startsBefore,
                       "Play started the engine while it still held the outgoing episode")

        await h.resolver.releaseAll()
        await h.loadingB?.value
        XCTAssertEqual(h.manager.testablePlayerItemUrl, h.fixtureB.url, "scaffolding: B must have loaded")
        XCTAssertGreaterThan(h.manager.testableEngineStartCount, startsBefore,
                             "the Play that landed mid-load was lost when the load finished paused")
        await h.finish()
    }

    // MARK: - Outgoing item's failures (gap3-3)

    /// gap3-3. The listener is on a stalling stream A and taps B. A's stall times out while
    /// B resolves, and the failure used to be attributed to B: recovery armed at A's playhead,
    /// stayed armed through B's healthy load ("Reconnecting..." on CarPlay) and reloaded B
    /// at A's offset when the retry woke.
    func test_aFailureFromTheOutgoingItem_isNotAttributedToTheIncomingEpisode() async throws {
        let h = try await SwitchHarness()
        let outgoing = try await h.playOutgoingEpisode(at: 2400)
        var reported: [String?] = []
        h.manager.onPlaybackError = { _, id, _, _, _ in reported.append(id) }
        let parked = await h.startSwitch(to: h.episodeB())
        XCTAssertTrue(parked, "scaffolding: B's load must be parked in URL resolution")

        h.manager.testableDeliverItemFailure(from: outgoing, error: NSError(domain: "test", code: -1))

        XCTAssertFalse(h.manager.isRecoveringForTest, "A's failure armed stream recovery for episode B")
        XCTAssertEqual(h.manager.recoveryAttemptsForTest, 0, "A's failure spent one of B's retries")
        XCTAssertNil(h.manager.pendingRecoveryTaskForTest, "a retry for B is parked at A's playhead")
        XCTAssertEqual(reported, [], "A's failure was reported to telemetry against B")

        await h.resolver.releaseAll()
        await h.loadingB?.value
        XCTAssertFalse(h.manager.isRecoveringForTest, "B loaded healthily but still shows Reconnecting...")
        await h.finish()
    }

    /// Control: a failure from the item the load actually inserted still starts recovery.
    /// Attribution must never swallow a real failure, or a dead stream stalls silently.
    func test_aFailureFromTheLoadedItem_stillStartsRecovery() async throws {
        let h = try await SwitchHarness()
        _ = try await h.playOutgoingEpisode(at: 2400)
        _ = await h.startSwitch(to: h.episodeB())
        await h.resolver.releaseAll()
        await h.loadingB?.value
        let loaded = try XCTUnwrap(h.manager.testableActivePlayerItem)
        XCTAssertEqual(h.manager.testablePlayerItemUrl, h.fixtureB.url, "scaffolding: B must be the loaded item")

        h.manager.testableDeliverItemFailure(from: loaded, error: NSError(domain: "test", code: -2))

        XCTAssertTrue(h.manager.isRecoveringForTest, "a failure of the loaded episode must still arm recovery")
        XCTAssertEqual(h.manager.recoveryAttemptsForTest, 1)
        await h.finish()
    }

    // MARK: - Persistence at the switch (hotpath-7)

    /// hotpath-7. `currentItem = B` triggers the feed-privacy pass, which persists the queue when it
    /// resolves B's verdict. `currentPosition` still held A's playhead at that instant, so a kill
    /// during the load relaunched B at A's offset. Persisted state must describe B at B's own position.
    ///
    /// Since hotpath-6 the pass persists only when a verdict moved, so the feed is read first: its
    /// credential answer is then cached, and B (same feed, unresolved) is resolved by the pass in the
    /// same synchronous step as the switch. That write is the one observed here.
    func test_switchingEpisodes_neverPersistsTheIncomingEpisodeAtTheOutgoingPosition() async throws {
        let h = try await SwitchHarness()
        h.manager.feedCredentialPresenceResolver = { _ in .absent }
        h.manager.rehydrateFeedPrivacy(subscriptions: ["https://example.com/feed": false], binding: "test-binding")
        var a = h.episodeA()
        a.localFileUrl = nil
        h.manager.currentItem = a
        await h.manager.feedPrivacyTask?.value
        XCTAssertEqual(h.manager.currentItem?.isPrivateFeed, false, "scaffolding: the feed's answer is cached")
        h.manager.testableSetPlaybackState(position: 2700, duration: 3600)

        let parked = await h.startSwitch(to: h.episodeB(duration: 1200, position: 120))
        XCTAssertTrue(parked, "scaffolding: B's load must be parked in URL resolution")

        _ = try await h.manager.flushQueuePersistence()
        let persistedPosition = h.defaults.double(forKey: "savedCurrentPosition")
        let data = try XCTUnwrap(h.defaults.data(forKey: "savedCurrentItem"), "nothing was persisted for the current item")
        let persisted = try JSONDecoder().decode(QueueItem.self, from: data)
        XCTAssertEqual(persisted.id, "ep-b", "scaffolding: the persisted current item is the incoming episode")
        XCTAssertEqual(persisted.positionSeconds, 120, "B was persisted at episode A's position (45:00)")
        XCTAssertEqual(persistedPosition, 120, accuracy: 0.001, "the persisted playhead is episode A's (45:00)")
        XCTAssertEqual(persisted.isPrivateFeed, false, "scaffolding: this is the privacy pass's own write")
        await h.finish()
    }

    // MARK: - Media-services reset (gap3-2)

    /// gap3-2, paused start. The player is idle, the listener taps B (`wantsPlayback` true,
    /// `isPlaying` still false) and mediaserverd restarts while B's load is parked. The
    /// reset aborts the load; it must then reload B, as the intent says, not leave silence.
    /// Two resets in a row reload once: the first reload is superseded before it resolves.
    func test_mediaServicesResetDuringALoadStartedFromPaused_reloadsTheEpisodeOnce() async throws {
        for resets in [1, 2] {
            let h = try await SwitchHarness()
            let parked = await h.startSwitch(to: h.episodeB())
            XCTAssertTrue(parked, "scaffolding: B's load must be parked in URL resolution (\(resets) resets)")
            XCTAssertFalse(h.manager.isPlaying, "scaffolding: nothing is playing yet")
            XCTAssertTrue(h.manager.wantsPlaybackForTest, "scaffolding: the listener wants B")

            for _ in 0..<resets { h.manager.testableHandleMediaServicesReset() }

            let reloaded = await waitForCalls(h.resolver, 2, timeout: 3)
            XCTAssertTrue(reloaded, "the reset aborted B's load and nothing restarted it: silence until the listener taps Play again (\(resets) resets)")
            await h.resolver.releaseAll()
            await h.loadingB?.value
            _ = await pollUntil { h.manager.testablePlayerItemUrl == h.fixtureB.url }
            XCTAssertEqual(h.manager.testablePlayerItemUrl, h.fixtureB.url, "B must end up loaded on the rebuilt player (\(resets) resets)")
            let resolutions = await h.resolver.calls
            XCTAssertEqual(resolutions, 2, "\(resets) resets must reload once: the original load and one reload")
            XCTAssertFalse(h.manager.testableIsLoadingNewEpisode)
            await h.finish()
        }
    }

    /// gap3-2, advance edge. Episode A ended and its advance is waiting on session
    /// activation; `isPlaying` still reads true. The reset used to reload the FINISHED
    /// episode (`currentItem`) and abandon the advance. It must carry on to the next one.
    func test_mediaServicesResetBetweenAnEndAndItsAdvance_advancesToTheNextEpisode() async throws {
        let f = try await AdvanceFixture(isPlaying: true)
        // With restoration complete, the end event returns its owned advance task.
        // The reset cancels/replaces it; verify the replacement's observable end state below.
        let advance = await f.openAdvanceWindow()
        XCTAssertNotNil(advance, "scaffolding: the ready queue exposes the interrupted advance task")

        f.manager.testableHandleMediaServicesReset()
        f.activator.drain()
        await advance?.value

        let advanced = await pollUntil(timeout: 5) {
            f.manager.currentItem?.id == "ep-b" && f.manager.testablePlayerItemUrl == f.fixtureB.url
                && !f.manager.testableIsAdvancingQueue
        }
        XCTAssertTrue(advanced, "the finished episode was replayed instead of advancing to B")
        XCTAssertEqual(f.manager.currentItem?.id, "ep-b")
        XCTAssertEqual(f.completed, ["ep-a"], "A must be reported finished exactly once")
        // The interrupted advance and the one the reset re-issued each own one background-task
        // assertion, and each releases exactly its own.
        let released = await pollUntil { f.lease.counts == [2, 2] }
        XCTAssertTrue(released, "background-task assertions (begun, ended): \(f.lease.counts)")
        await f.finish()
    }

    // MARK: - Up Next's head changes while an advance waits (xsurface-3)

    /// xsurface-3, before the load. A ended and its advance is parked in session activation (100s
    /// of ms after the session was deactivated). A Play Next lands ahead of B meanwhile. The
    /// transition fenced itself on `queue.first == B` and returned silently: A stayed current,
    /// the engine stayed empty, nothing logged. The advance must go to whoever is first now.
    func test_aHeadChangeWhileAnAdvanceWaitsOnTheSession_advancesToTheNewHead() async throws {
        let f = try await AdvanceFixture(isPlaying: true)
        _ = await f.openAdvanceWindow()

        f.manager.insertNext([f.localEpisode("ep-d")])
        f.activator.drain()

        let advanced = await pollUntil(timeout: 5) {
            f.manager.currentItem?.id == "ep-d" && f.manager.testablePlayerItemUrl == f.fixtureB.url
        }
        XCTAssertTrue(advanced, "the head change silenced the advance: the finished episode stayed current and nothing played")
        XCTAssertEqual(f.completed, ["ep-a"], "A must be reported finished exactly once")
        XCTAssertEqual(f.manager.queue.map(\.id), ["ep-b"], "B was not played, so it stays upcoming")
        XCTAssertTrue(f.manager.wantsPlaybackForTest)
        await f.finish()
    }

    /// xsurface-3, emptied. The same wait, but Up Next is emptied (clear, or the last item removed
    /// by a sync). There is nothing to advance to: the advance ends like "queue finished", with
    /// nothing current and no phantom play intent, rather than leaving a finished episode that
    /// looks resumable.
    func test_anAdvanceWhoseUpNextWasEmptiedWhileItWaited_stopsCleanly() async throws {
        let f = try await AdvanceFixture(isPlaying: true)
        _ = await f.openAdvanceWindow()

        f.manager.clearQueue()
        f.activator.drain()
        let stopped = await pollUntil { f.manager.currentItem == nil }

        XCTAssertTrue(stopped, "the finished episode must not be left current with nothing queued")
        XCTAssertFalse(f.manager.wantsPlaybackForTest)
        XCTAssertFalse(f.manager.isPlaying)
        XCTAssertFalse(f.manager.testableIsAdvancingQueue)
        XCTAssertEqual(f.completed, ["ep-a"])
        await f.finish()
    }

    // MARK: - End-to-advance window (gap3-4)

    /// gap3-4. Episode A ended; its advance is waiting on session activation (the engine
    /// stopped, so the UI reads paused). A lock-screen / AirPods Play lands here. It used to
    /// cold-start the FINISHED episode, which superseded the advance, ended again at once,
    /// and reported A's completion a second time.
    func test_playBetweenAnEpisodeEndAndItsAdvance_doesNotReplayTheFinishedEpisode() async throws {
        let f = try await AdvanceFixture(isPlaying: false)
        let advance = await f.openAdvanceWindow()

        f.manager.play()
        f.activator.drain()
        await advance?.value

        let advanced = await pollUntil(timeout: 5) { f.manager.testablePlayerItemUrl == f.fixtureB.url }
        XCTAssertTrue(advanced, "Play in the advance window replayed episode A instead of starting B")
        XCTAssertEqual(f.manager.currentItem?.id, "ep-b")
        XCTAssertEqual(f.completed, ["ep-a"], "A was reported finished twice (duplicate completion, actions, stats)")
        await f.finish()
    }

    /// gap3-4, pause variant. A pause (call, route loss, sleep timer) cancels the advance and
    /// leaves A as `currentItem` with B parked at the head of Up Next. The next Play used to
    /// replay A's last instant and complete it twice. It must start B.
    func test_pauseBetweenAnEpisodeEndAndItsAdvance_thenPlay_startsTheNextEpisode_notTheFinishedOne() async throws {
        let f = try await AdvanceFixture(isPlaying: false)
        let advance = await f.openAdvanceWindow()

        f.manager.pause()
        f.activator.drain()
        await advance?.value
        f.manager.play()

        let advanced = await pollUntil(timeout: 5) { f.manager.testablePlayerItemUrl == f.fixtureB.url }
        XCTAssertTrue(advanced, "resuming after the interrupted advance replayed the finished episode A")
        XCTAssertEqual(f.manager.currentItem?.id, "ep-b")
        XCTAssertEqual(f.completed, ["ep-a"], "A was reported finished twice (duplicate completion, actions, stats)")
        await f.finish()
    }

    /// gap3-4 guard. The redirect is for a finished episode that is still at its end. If the
    /// playhead was moved back into it while the advance was cancelled (a position adopted
    /// from another device, a conflict resolution), Play resumes THAT episode where it now is;
    /// sending the listener to Up Next instead would drop the place they just chose.
    func test_playAfterTheFinishedEpisodeIsMovedBack_resumesItInsteadOfStartingTheNextOne() async throws {
        let f = try await AdvanceFixture(isPlaying: false)
        let advance = await f.openAdvanceWindow()
        f.manager.pause()
        f.activator.drain()
        await advance?.value
        f.manager.testableSetPlaybackState(position: 0.5, duration: 3600)

        f.manager.play()

        let resumed = await pollUntil(timeout: 3) { f.manager.testablePlayerItemUrl == f.fixtureA.url }
        XCTAssertTrue(resumed, "Play sent the listener to the next episode although they had moved back into A")
        XCTAssertEqual(f.manager.currentItem?.id, "ep-a")
        XCTAssertEqual(f.completed, ["ep-a"])
        await f.finish()
    }

    /// A tapped clip run over an A that ended and whose advance never took over (a pause cancelled it)
    /// parks A with its completion already reported for the transition in flight. The session records that, so the hand-over
    /// neither returns A (a finished episode is never returned) nor completes it a second time (one completion per
    /// transition), although `QueueItem.isPlayed` can still read false there. An A whose playhead was then moved back out of the
    /// finished zone is the listener's chosen place: it keeps today's return, as the cold-start redirect above does.
    func test_aSessionBegunInTheEndToAdvanceWindow_recordsTheCompletionAsAlreadyReported_unlessAWasMovedBack_table() async throws {
        let rows: [(name: String, move: @MainActor (AudioManager) -> Void, expected: UltraParkedCompletion)] = [
            ("A still at its end", { _ in }, .alreadyReported),
            ("A moved back into the episode", { $0.testableSetPlaybackState(position: 0.5, duration: 3600) }, .notReached),
        ]
        for row in rows {
            let f = try await AdvanceFixture(isPlaying: false)
            let advance = await f.openAdvanceWindow()
            f.manager.pause()
            f.activator.drain()
            await advance?.value
            row.move(f.manager)

            f.manager.beginSegmentSession()

            XCTAssertEqual(f.manager.segmentSession?.item?.id, "ep-a", "\(row.name): precondition: A is parked")
            XCTAssertEqual(f.manager.segmentSession?.parkedCompletion, row.expected, row.name)
            XCTAssertEqual(f.completed, ["ep-a"], "\(row.name): nothing is completed again at the park")
            f.manager.endSegmentSession()
            await f.finish()
        }
    }

    // MARK: - What was heard since the episode started

    /// The heard count runs from the episode's last START. A
    /// pause is not a stop, a seek is not a start, and a reload of the loaded episode (the cold start, stream recovery)
    /// is the same listen, so all three keep the count. A tap play of the episode, another episode starting, and any return of
    /// the episode to the player from a clip run, playing or paused (the run's end, a Stop during the clip), start it again.
    func test_heardSinceStart_survivesPauseSeekAndReload_andRestartsOnAStart() async throws {
        let h = try await SwitchHarness()
        _ = try await h.playOutgoingEpisode(at: 600)
        h.manager.setHeardSinceStartForTest(40)

        // Positions inside the 120 s fixture, so the reload's seek cannot run the file to its end.
        let keeps: [(name: String, act: @MainActor () async -> Void)] = [
            ("a pause is not a start", { h.manager.setWantsPlaybackForTest(true); h.manager.pause() }),
            ("a seek is not a start", { h.manager.seek(to: 90) }),
            ("reloading the loaded episode, as a cold start or stream recovery does, is not a start",
             { await h.manager.playEpisode(h.episodeA(), initialPosition: 90, autoPlay: false) }),
        ]
        for row in keeps {
            await row.act()
            XCTAssertEqual(h.manager.heardSinceStart, 40, row.name)
        }

        let starts: [(name: String, act: @MainActor () async -> Void)] = [
            ("a tap of the loaded episode is a start",
             { await h.manager.playEpisode(h.episodeA(), preserveCurrent: true, autoPlay: false) }),
            ("a clip run's end gives the episode back: a start",
             { h.manager.beginSegmentSession(); h.manager.endSegmentSession() }),
            ("a Stop during the clip gives the episode back paused: a start",
             { h.manager.beginSegmentSession(); h.manager.stop() }),
        ]
        for row in starts {
            h.manager.setHeardSinceStartForTest(40)
            await row.act()
            XCTAssertEqual(h.manager.currentItem?.id, "ep-a", "scaffolding: \(row.name) leaves the episode current")
            XCTAssertEqual(h.manager.heardSinceStart, 0, row.name)
        }

        h.manager.setHeardSinceStartForTest(40)
        let parked = await h.startSwitch(to: h.episodeB())
        XCTAssertTrue(parked, "scaffolding: B must be parked in URL resolution")
        XCTAssertEqual(h.manager.currentItem?.id, "ep-b", "scaffolding: B is the current episode")
        XCTAssertEqual(h.manager.heardSinceStart, 0, "another episode started")
        await h.finish()
    }

    /// The count is saved with the loaded episode on the existing persistence cadence (the 30 s timer's `persistQueue`, and
    /// `persistQueueToDisk` at background, never a tick), and a relaunch that restores the same episode keeps it: the exact
    /// rule says the count MUST persist with the loaded episode. A count saved for one episode is never applied to another.
    func test_heardSinceStart_isSavedWithTheLoadedEpisode_andARelaunchKeepsIt() async throws {
        let h = try await SwitchHarness()
        _ = try await h.playOutgoingEpisode(at: 600)
        h.manager.setHeardSinceStartForTest(42)

        _ = try await h.manager.flushQueuePersistence()
        let relaunched = AudioManager(urlResolver: h.resolver, sessionActivator: NoSession(), queueDefaults: h.defaults,
                                      queueSnapshotStore: QueueSnapshotStore(fileURL: h.queueFile))
        try await relaunched.restoreQueue()

        XCTAssertEqual(relaunched.currentItem?.id, "ep-a", "scaffolding: the relaunch restores the loaded episode")
        XCTAssertEqual(relaunched.heardSinceStart, 42, "a relaunch restoring the same loaded episode keeps what was heard")

        // EDGE: the saved current item is another episode's, so the count saved beside it is not its count.
        h.defaults.set(try JSONEncoder().encode(h.episodeB()), forKey: "savedCurrentItem")
        let third = AudioManager(urlResolver: h.resolver, sessionActivator: NoSession(), queueDefaults: h.defaults)
        try await third.restoreQueue()
        XCTAssertEqual(third.currentItem?.id, "ep-b", "scaffolding: the third launch restores B")
        XCTAssertEqual(third.heardSinceStart, 0, "a count saved for another episode is not applied")
        await h.finish()
    }

    // MARK: - Outgoing item's duration

    /// The duration KVO hops to the main queue before it writes `currentDuration`. Invalidating the observation at a
    /// switch stops future callbacks, but it cannot cancel a block a firing has already enqueued, so A's length could land
    /// after the switch to B and stand as B's: the completion threshold, Skip Outro's mark and the pushed `durationSec` then
    /// judged B against another episode's length until B published its own. A's duration is now dropped, as its clock and
    /// its failures are, and B's own still lands. Each reading is asserted with no suspension after it is delivered, so the
    /// real files' own durations (120 s) cannot land in between.
    func test_aDurationTheOutgoingItemPublishesLate_doesNotLandOnTheIncomingEpisode_butItsOwnDoes() async throws {
        let h = try await SwitchHarness()
        let outgoing = try await h.playOutgoingEpisode(at: 600)
        let parked = await h.startSwitch(to: h.episodeB(duration: 1200))
        XCTAssertTrue(parked, "scaffolding: B's load must be parked in URL resolution")

        h.manager.testableApplyPublishedDuration(3600, from: outgoing)

        XCTAssertEqual(h.manager.currentDuration, 1200, accuracy: 0.001,
                       "A's length (60:00) landed on episode B, whose own is 20:00")

        await h.resolver.releaseAll()
        await h.loadingB?.value
        let loaded = try XCTUnwrap(h.manager.testableActivePlayerItem)
        XCTAssertEqual(h.manager.testablePlayerItemUrl, h.fixtureB.url, "scaffolding: B must be the loaded item")

        h.manager.testableApplyPublishedDuration(1180, from: loaded)

        XCTAssertEqual(h.manager.currentDuration, 1180, accuracy: 0.001, "B's own published length still replaces its feed value")
        await h.finish()
    }

    // MARK: - Item events belong to the item the load inserted

    func test_endOfItem_advances_whenPlayerAlreadyDroppedItemBeforeNotificationArrives() async throws {
        let fixture = try PlayableAudioFixture()
        defer { fixture.cleanUp() }
        let manager = AudioManager(urlResolver: ParkingResolver(), sessionActivator: NoSession())
        try await manager.awaitQueueRestoration()
        var item = makeEpisode("ending", duration: 1800)
        item.localFileUrl = fixture.url   // local: no resolution
        await manager.playEpisode(item, autoPlay: false)
        let loaded = try XCTUnwrap(manager.testableActivePlayerItem)   // strong: activePlayerItem is weak
        manager.testableSetPlaybackState(position: 1800, duration: 1800)
        var completed: [String] = []
        manager.onEpisodeCompleted = { completed.append($0.id) }

        manager.testableRemoveAllPlayerItems()   // `.advance` dropped the finished item before the main-queue sink ran
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: loaded)

        let finished = await pollUntil { completed == ["ending"] }
        XCTAssertTrue(finished, "the end of the item this load inserted is the episode's end")
        XCTAssertEqual(completed, ["ending"], "exactly one completion")
    }

    /// Guard for the fix (passes before it): one end of one item can reach both observers, the `currentItem → nil`
    /// fallback first and then the notification. The second delivery must not act again. For a clip that ends with its
    /// episode, acting again would complete the episode and advance past the clip's pause.
    func test_endOfItem_deliveredByBothObservers_isHandledOnce() async throws {
        let fixture = try PlayableAudioFixture()
        defer { fixture.cleanUp() }
        let manager = AudioManager(urlResolver: ParkingResolver(), sessionActivator: NoSession())
        try await manager.awaitQueueRestoration()
        var item = makeEpisode("clipped", duration: 1800)
        item.localFileUrl = fixture.url
        await manager.playEpisode(item, autoPlay: false, clip: PlaybackClipRange(startSec: 30, endSec: 1800))
        let loaded = try XCTUnwrap(manager.testableActivePlayerItem)
        manager.testableSetPlaybackState(position: 1800, duration: 1800)
        XCTAssertTrue(manager.clipState.isArmed(for: "clipped"), "precondition: the clip is armed")
        var completed: [String] = []
        manager.onEpisodeCompleted = { completed.append($0.id) }

        manager.testableRemoveAllPlayerItems()
        manager.testableDeliverEndOfItem()   // the fallback's delivery: the clip ends, not the episode
        XCTAssertFalse(manager.clipState.isArmed(for: "clipped"), "precondition: the first delivery ended the clip")
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: loaded)
        for _ in 0..<200 { await Task.yield() }   // let the main-queue sink run

        XCTAssertEqual(completed, [], "the same end, delivered again, completes nothing")
        XCTAssertEqual(manager.currentItem?.id, "clipped")
        manager.stop()
    }

    func test_outgoingItemsBufferCallback_doesNotClearTheIncomingLoadsBuffering() async throws {
        let fixture = try PlayableAudioFixture()
        defer { fixture.cleanUp() }
        let resolver = ParkingResolver()
        let manager = AudioManager(urlResolver: resolver, sessionActivator: NoSession())
        try await manager.awaitQueueRestoration()
        var outgoing = makeEpisode("A")
        outgoing.localFileUrl = fixture.url
        await manager.playEpisode(outgoing, autoPlay: false)
        let itemA = try XCTUnwrap(manager.testableActivePlayerItem)
        let load = Task { await manager.playEpisode(makeEpisode("B"), autoPlay: false) }
        let parked = await waitForCalls(resolver, 1)
        XCTAssertTrue(parked, "precondition: B is resolving and the engine still holds A")
        XCTAssertTrue(manager.isBuffering, "precondition: the load marks B as connecting")

        manager.testableDeliverLikelyToKeepUp(from: itemA, likely: true)

        XCTAssertTrue(manager.isBuffering, "A's buffer state says nothing about B")
        await resolver.releaseAll()
        await load.value
        manager.stop()
    }
}

// MARK: - Fixtures

private struct NoSession: AudioSessionActivating { func activate() async {} }

private func makeEpisode(_ id: String, duration: Int = 3600, position: Int = 0, skipOutro: Int = 0) -> QueueItem {
    QueueItem(
        id: id, title: "Episode \(id)", podcastTitle: "Pod",
        audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil,
        durationSeconds: duration, positionSeconds: position,
        podcastUrl: "https://example.com/feed", pubDate: nil,
        skipOutroSeconds: skipOutro
    )
}

/// Poll until `condition` holds or `timeout` elapses, yielding to the main actor between
/// checks. No real-time sleeps.
@MainActor
private func pollUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
        await Task.yield()
    }
    return condition()
}

@MainActor
private func waitForCalls(_ resolver: ParkingResolver, _ count: Int, timeout: TimeInterval = 5) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    var calls = await resolver.calls
    while calls < count && Date() < deadline {
        await Task.yield()
        calls = await resolver.calls
    }
    return calls >= count
}

/// Resolves every URL to itself, but parks each call until `releaseAll()`. Counts calls, so
/// a test can tell a reload from the original load.
private actor ParkingResolver: EpisodeURLResolving {
    private(set) var calls = 0
    private var open = false
    private var parked: [CheckedContinuation<Void, Never>] = []

    func resolveUrl(_ originalUrl: String, headers: [String: String]?) async -> String {
        calls += 1
        if !open { await withCheckedContinuation { parked.append($0) } }
        return originalUrl
    }

    func invalidate(_ url: String) async {}

    func releaseAll() {
        open = true
        let waiting = parked
        parked = []
        waiting.forEach { $0.resume() }
    }
}

/// Stands in for `AudioManager.localResolverWait`: records the bound it was asked for and parks until
/// `release()` (a release before the wait makes the bound elapse at once). No real sleep.
@MainActor
private final class ResolverWaitProbe {
    private(set) var requestedBounds: [TimeInterval] = []
    private let gate = ParkedLookup()
    func wait(_ seconds: TimeInterval) async {
        requestedBounds.append(seconds)
        await gate.wait()
    }
    func release() { gate.release() }
}

/// Parks every caller of `wait()` until `release()`.
private final class ParkedLookup: @unchecked Sendable {
    // Concurrency-safety: both fields are only touched under `lock`.
    private struct State {
        var released = false
        var waiting: [CheckedContinuation<Void, Never>] = []
    }
    private let lock = OSAllocatedUnfairLock(initialState: State())

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { state -> Bool in
                if state.released { return true }
                state.waiting.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func release() {
        let waiting = lock.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.released = true
            let waiting = state.waiting
            state.waiting = []
            return waiting
        }
        waiting.forEach { $0.resume() }
    }
}

/// Activates immediately until `hold()`, then parks every activation until `drain()`.
private final class GatedActivator: AudioSessionActivating, @unchecked Sendable {
    // Concurrency-safety: every field is read and written under `lock`.
    private struct State {
        var holding = false
        var calls = 0
        var pending: [CheckedContinuation<Void, Never>] = []
    }
    private let lock = OSAllocatedUnfairLock(initialState: State())

    var callCount: Int { lock.withLock { $0.calls } }
    var pendingCount: Int { lock.withLock { $0.pending.count } }
    func hold() { lock.withLock { $0.holding = true } }

    /// Counted and gated like an activation, so init's `configure()` is the call that must land before `hold()`.
    func configure() async { await activate() }

    func activate() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { state -> Bool in
                state.calls += 1
                guard state.holding else { return true }
                state.pending.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func drain() {
        let waiting = lock.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.holding = false
            let waiting = state.pending
            state.pending = []
            return waiting
        }
        waiting.forEach { $0.resume() }
    }
}

/// Episode A loaded and ticking; episode B a stream parked in URL resolution.
@MainActor
private final class SwitchHarness {
    let manager: AudioManager
    let resolver = ParkingResolver()
    let fixtureA: PlayableAudioFixture
    let fixtureB: PlayableAudioFixture
    let defaults: UserDefaults
    let queueFile = FileManager.default.temporaryDirectory.appendingPathComponent("SwitchQueue-\(UUID()).json")
    private let defaultsName = "AudioManagerEpisodeSwitch-\(UUID().uuidString)"
    private(set) var loadingB: Task<Void, Never>?

    init() async throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        // Long files: B is started with autoPlay, so a 1 s file ends (and completes) while a starved main actor
        // has not yet polled for its URL. Nothing here relies on a fixture ending.
        fixtureA = try PlayableAudioFixture(seconds: 120, sampleRate: 8000)
        fixtureB = try PlayableAudioFixture(seconds: 120, sampleRate: 8000)
        manager = AudioManager(urlResolver: resolver, sessionActivator: NoSession(), queueDefaults: defaults,
                               queueSnapshotStore: QueueSnapshotStore(fileURL: queueFile))
        try await manager.awaitQueueRestoration()
    }

    /// A is backed by a playable local file, so its load completes with no URL resolution.
    func episodeA() -> QueueItem {
        var item = makeEpisode("ep-a")
        item.localFileUrl = fixtureA.url
        return item
    }

    /// B is a stream whose URL resolves to the playable fixture once the resolver releases it.
    func episodeB(duration: Int = 3600, position: Int = 0, skipOutro: Int = 0) -> QueueItem {
        QueueItem(
            id: "ep-b", title: "Episode ep-b", podcastTitle: "Pod",
            audioUrl: fixtureB.url.absoluteString, artworkUrl: nil,
            durationSeconds: duration, positionSeconds: position,
            podcastUrl: "https://example.com/feed", pubDate: nil,
            skipOutroSeconds: skipOutro
        )
    }

    /// Load A paused through the production path, then tick it to `seconds`. Returns the
    /// AVPlayerItem the engine holds for A: the one that keeps ticking during the switch.
    func playOutgoingEpisode(at seconds: TimeInterval) async throws -> AVPlayerItem {
        try await manager.awaitQueueRestoration()
        await manager.playEpisode(episodeA(), autoPlay: false)
        XCTAssertEqual(manager.testablePlayerItemUrl, fixtureA.url, "scaffolding: A must be the loaded item")
        let outgoing = try XCTUnwrap(manager.testableActivePlayerItem, "scaffolding: A's player item")
        manager.testableDeliverPlayerClock(seconds, from: outgoing)
        return outgoing
    }

    /// Start loading B and wait until it is parked in URL resolution: the engine still holds
    /// A (if it was loaded) while `currentItem` names B.
    func startSwitch(to incoming: QueueItem, preserveCurrent: Bool = false, clip: PlaybackClipRange? = nil,
                     autoPlay: Bool = true) async -> Bool {
        let manager = manager
        loadingB = Task { await manager.playEpisode(incoming, preserveCurrent: preserveCurrent, autoPlay: autoPlay, clip: clip) }
        return await waitForCalls(resolver, 1)
    }

    func finish() async {
        manager.stop()
        await resolver.releaseAll()
        await loadingB?.value
        _ = try? await manager.flushQueuePersistence()
        try? FileManager.default.removeItem(at: queueFile)
        fixtureA.cleanUp()
        fixtureB.cleanUp()
        defaults.removePersistentDomain(forName: defaultsName)
    }
}

/// Counts the background-task assertions an advance acquires and releases.
private final class TransitionLease: @unchecked Sendable {
    // Concurrency-safety: `counts` is only touched under `lock`.
    private let lock = OSAllocatedUnfairLock(initialState: [0, 0])
    func acquire(_ name: String) -> (@Sendable () -> Void)? {
        lock.withLock { $0[0] += 1 }
        return { [self] in lock.withLock { $0[1] += 1 } }
    }
    /// `[begun, ended]`
    var counts: [Int] { lock.withLock { $0 } }
}

/// Episode A has ended with episode B queued. The advance is suspended in session
/// activation, with A still `currentItem` and the engine empty.
@MainActor
private final class AdvanceFixture {
    let manager: AudioManager
    let activator = GatedActivator()
    let fixtureA: PlayableAudioFixture
    let fixtureB: PlayableAudioFixture
    let lease = TransitionLease()
    private let defaults: UserDefaults
    private let defaultsName = "AudioManagerAdvanceWindow-\(UUID().uuidString)"
    private(set) var completed: [String] = []

    /// `isPlaying` is the lagging KVO mirror: still true at the end of an AVQueuePlayer
    /// queue, already false when the engine has stopped.
    init(isPlaying: Bool) async throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        // Long files: the advanced-to episode really plays (autoPlay), and the polls that look for it observe a
        // state that, with a 1 s file, lasted ~1.3 s and was gone by the first poll under main-actor starvation.
        fixtureA = try PlayableAudioFixture(seconds: 120, sampleRate: 8000)
        fixtureB = try PlayableAudioFixture(seconds: 120, sampleRate: 8000)
        let lease = lease
        manager = AudioManager(sessionActivator: activator, queueDefaults: defaults,
                               queueTransitionProtection: { lease.acquire($0) })
        try await manager.awaitQueueRestoration()
        var a = makeEpisode("ep-a")
        a.localFileUrl = fixtureA.url
        var b = makeEpisode("ep-b", duration: 1800)
        b.localFileUrl = fixtureB.url
        manager.currentItem = a
        manager.appendToQueue([b])
        manager.testableSetPlaybackState(position: 3599, duration: 3600)
        manager.setWantsPlaybackForTest(true)
        manager.isPlaying = isPlaying
        manager.onEpisodeCompleted = { [weak self] item in self?.completed.append(item.id) }
    }

    /// A queueable episode backed by the same playable file as B (the tests tell them apart by id).
    func localEpisode(_ id: String) -> QueueItem {
        var item = makeEpisode(id, duration: 1800)
        item.localFileUrl = fixtureB.url
        return item
    }

    /// Deliver A's real end-of-item and wait until its advance is parked in activation.
    func openAdvanceWindow() async -> Task<Void, Never>? {
        // `init` kicks one session operation of its own (its configure); let it finish before holding.
        let initDone = await pollUntil { self.activator.callCount >= 1 }
        XCTAssertTrue(initDone, "scaffolding: the manager's own session configuration must have run")
        activator.hold()
        let advance = manager.testableDeliverEndOfItem()
        let parked = await pollUntil { self.activator.pendingCount >= 1 }
        XCTAssertTrue(parked, "scaffolding: the advance must be parked in session activation")
        XCTAssertEqual(manager.currentItem?.id, "ep-a", "scaffolding: the finished episode is still current")
        XCTAssertTrue(manager.testableIsAdvancingQueue, "scaffolding: the advance is in flight")
        XCTAssertFalse(manager.testableIsLoadingNewEpisode, "scaffolding: playEpisode has not been entered")
        XCTAssertEqual(completed, ["ep-a"], "scaffolding: A's completion was reported once at its end")
        return advance
    }

    func finish() async {
        activator.drain()
        manager.stop()
        fixtureA.cleanUp()
        fixtureB.cleanUp()
        defaults.removePersistentDomain(forName: defaultsName)
    }
}
