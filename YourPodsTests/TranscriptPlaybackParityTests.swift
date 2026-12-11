import XCTest
import SwiftData
@testable import YourPods

@MainActor
final class TranscriptPlaybackParityTests: XCTestCase {
    func test_wholeEpisodeSnapshot_usesCanonicalRelistenSettingsAndSavedPosition() async throws {
        for played in [false, true] {
            try await withCanonicalPlaybackFixture(played: played) { f in
                await f.armExistingClipAndQueue()
                let snapshot = try await f.snapshot()
                let accepted = await f.player.playResolvedEpisode(snapshot)
                XCTAssertTrue(accepted)
                await f.drainHandoff()

                XCTAssertFalse(f.actualAssetURLs.isEmpty, "The selected episode must reach the real engine")
                XCTAssertEqual(f.audio.currentItem?.id, "shared")
                XCTAssertEqual(f.audio.currentItem?.podcastUrl, "https://one.example/feed")
                XCTAssertEqual(f.audio.currentPosition, played ? 9 : 17, accuracy: 0.001)
                XCTAssertTrue(f.episode.isInteracted)
                XCTAssertFalse(f.episode.isPlayed)
                XCTAssertEqual(f.audio.currentItem?.privacyMode, true)
                XCTAssertEqual(f.audio.playbackRate, 1.5)
                XCTAssertTrue(f.audio.voiceBoostEnabled)
                XCTAssertTrue(f.audio.volumeBoostEnabled)
                XCTAssertEqual(f.audio.clipState, .none)
                XCTAssertEqual(f.audio.queue.map(\.id), ["outgoing", "later"])
                await f.drainRelisten()
                let uncompleted = await f.spy.uncompletedGUIDs.filter { $0 != "barrier" }
                XCTAssertEqual(uncompleted, played ? ["shared"] : [])
            }
        }
    }

    /// The checked-source proof (`.verifiedSource`) exists for passage timing, where the bytes that were
    /// transcribed matter. A whole-episode play has no such need: it must find the download the way an
    /// ordinary tap on the episode does, or an episode downloaded before the provenance manifest existed
    /// streams instead, and never starts offline.
    func test_wholeEpisodeSnapshot_resolvesTheDownloadLikeAnOrdinaryPlay() async throws {
        try await withCanonicalPlaybackFixture(played: false) { f in
            let download = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp3")
            try Data(count: 8).write(to: download)
            defer { try? FileManager.default.removeItem(at: download) }
            // The app's resolver (YourPodsApp): a proof for `.verifiedSource`, the GUID lookup otherwise.
            f.audio.rehydrateLocalFileUrls(using: { item in item.localAudioResolutionPolicy == .verifiedSource ? nil : download })
            let snapshot = try await f.snapshot()

            let accepted = await f.player.playResolvedEpisode(snapshot)
            await f.drainHandoff()

            XCTAssertTrue(accepted)
            XCTAssertEqual(f.audio.currentItem?.localAudioResolutionPolicy, .legacyGUID)
            XCTAssertEqual(f.actualAssetURLs, [download], "the episode streamed instead of playing the download")
        }
    }

    func test_wholeEpisodeSnapshot_dropsSupersededRequestBeforeAnyMutation() async throws {
        try await withCanonicalPlaybackFixture(played: true) { f in
            await f.armExistingClipAndQueue()
            let snapshot = try await f.snapshot()
            let before = f.captureObservableState()
            var ownsRequest = true
            let request = Task {
                await f.player.playResolvedEpisode(snapshot, requiringCurrentRequest: { ownsRequest })
            }
            ownsRequest = false
            let accepted = await request.value
            XCTAssertFalse(accepted)
            await f.drainHandoff()
            XCTAssertEqual(f.captureObservableState(), before)
            XCTAssertTrue(f.actualAssetURLs.isEmpty)
            XCTAssertFalse(f.episode.isInteracted)
            XCTAssertTrue(f.episode.isPlayed)
        }
    }

    func test_wholeEpisodeSnapshot_rejectsNonAbsoluteAudioBeforePreparation() async throws {
        try await withCanonicalPlaybackFixture(played: true) { f in
            await f.armExistingClipAndQueue()
            let invalid = PlaybackEpisodeSnapshot(queueItem: transcriptItem(audio: "relative-audio.mp3"))
            let before = f.captureObservableState()
            let accepted = await f.player.playResolvedEpisode(invalid)
            XCTAssertFalse(accepted)
            await f.drainHandoff()
            XCTAssertEqual(f.captureObservableState(), before)
            XCTAssertTrue(f.episode.isPlayed)
            XCTAssertFalse(f.episode.isInteracted)
        }
    }

    func test_completedAndUnplayedEpisodesUseCanonicalPreparationAtBothEntries() async throws {
        for transcriptEntry in [false, true] {
            for played in [false, true] {
                try await withCanonicalPlaybackFixture(played: played) { f in
                    await f.armExistingClipAndQueue()
                    let outgoing = try XCTUnwrap(f.audio.currentItem)
                    let queued = f.audio.queue
                    let snapshot = try await f.snapshot()
                    if transcriptEntry {
                        XCTAssertTrue(f.player.playTranscriptResult(snapshot, at: 42.75, localAudio: .missing))
                    } else {
                        f.player.playEpisode(f.episode, position: 42.75)
                    }
                    await f.drainHandoff()
                    XCTAssertFalse(f.actualAssetURLs.isEmpty, "Must reach the real engine asset factory")
                    XCTAssertTrue(f.episode.isInteracted)
                    XCTAssertFalse(f.episode.isPlayed)
                    XCTAssertEqual(f.audio.currentItem?.id, f.episode.guid)
                    XCTAssertEqual(f.audio.currentItem?.title, snapshot.queueItem.title)
                    XCTAssertEqual(f.audio.currentItem?.chaptersJSON, snapshot.queueItem.chaptersJSON)
                    XCTAssertEqual(f.audio.currentItem?.transcriptType, snapshot.queueItem.transcriptType)
                    XCTAssertEqual(f.audio.currentPosition, 42.75, accuracy: 0.001)
                    XCTAssertEqual(f.audio.clipState, .none)
                    XCTAssertEqual(f.audio.queue.map(\.id), [outgoing.id] + queued.map(\.id))
                    XCTAssertEqual(f.audio.queue.first?.positionSeconds, 20)
                    XCTAssertEqual(f.audio.skipIntroSeconds, 9)
                    XCTAssertEqual(f.audio.skipOutroSeconds, 17)
                    XCTAssertEqual(f.audio.playbackRate, 1.5)
                    XCTAssertEqual(f.audio.currentItem?.privacyMode, true)
                    XCTAssertTrue(f.audio.voiceBoostEnabled)
                    XCTAssertTrue(f.audio.volumeBoostEnabled)
                    XCTAssertEqual(f.audio.nextTrackAction, f.settings.nextTrackAction)
                    XCTAssertEqual(f.audio.previousTrackAction, f.settings.previousTrackAction)
                    // This callback executes during actual settings preparation, before clip drop.
                    let prepared = try XCTUnwrap(f.settingsObservations.first)
                    XCTAssertTrue(prepared.interacted)
                    XCTAssertFalse(prepared.played)
                    XCTAssertEqual(prepared.pendingRelisten, played)
                    XCTAssertTrue(prepared.clipStillArmed)
                    await f.drainRelisten()
                    let full = await f.spy.uncompletedGUIDs.filter { $0 != "barrier" }
                    let actions = await f.spy.newActionGUIDs.filter { $0 != "barrier" }
                    XCTAssertEqual(full, played ? [f.episode.guid] : [])
                    XCTAssertEqual(actions, played ? [f.episode.guid] : [])
                }
            }
        }
    }

    func test_deferredTaskRechecksRequestBeforeAnyPreparation() async throws {
        try await withCanonicalPlaybackFixture(played: true) { f in
            await f.armExistingClipAndQueue()
            let snapshot = try await f.snapshot()
            let before = f.captureObservableState()
            var current = true
            XCTAssertTrue(f.player.playTranscriptResult(snapshot, at: 42.75, localAudio: .missing,
                                                       requiringCurrentRequest: { current }))
            current = false // same actor turn: deferred handoff cannot have run yet
            await f.drainHandoff()
            XCTAssertEqual(f.captureObservableState(), before)
            XCTAssertEqual(f.actualAssetURLs.count, 0)
            XCTAssertEqual(f.settingsObservations.count, 0)
            await f.drainRelisten()
            let full = await f.spy.uncompletedGUIDs.filter { $0 != "barrier" }
            let actions = await f.spy.newActionGUIDs.filter { $0 != "barrier" }
            XCTAssertTrue(full.isEmpty)
            XCTAssertTrue(actions.isEmpty)
        }
    }

    func test_canonicalEntryRejectsAlreadyInvalidRequestSynchronously() async throws {
        try await withCanonicalPlaybackFixture(played: true) { f in
            await f.armExistingClipAndQueue()
            let snapshot = try await f.snapshot()
            let before = f.captureObservableState()
            XCTAssertFalse(f.player.playTranscriptResult(snapshot, at: 42.75, localAudio: .missing,
                                                        requiringCurrentRequest: { false }))
            await f.drainHandoff()
            XCTAssertEqual(f.captureObservableState(), before)
            XCTAssertTrue(f.actualAssetURLs.isEmpty)
        }
    }

    func test_deferredTaskRechecksCommandRevisionFenceFromComposition() async throws {
        // The iOS harness exercises the canonical fence; the Mac scene supplies
        // the real existing command revision through this closure.
        try await withCanonicalPlaybackFixture(played: true) { f in
            await f.armExistingClipAndQueue()
            let snapshot = try await f.snapshot()
            var revision: UInt64 = 7
            let captured = revision
            XCTAssertTrue(f.player.playTranscriptResult(snapshot, at: 42.75, localAudio: .missing,
                requiringCurrentRequest: { revision == captured }))
            revision += 1
            f.audio.pause()
            let afterCommand = f.captureObservableState()
            await f.drainHandoff()
            XCTAssertEqual(f.captureObservableState(), afterCommand)
            XCTAssertTrue(f.actualAssetURLs.isEmpty)
            XCTAssertTrue(f.settingsObservations.isEmpty)
        }
    }

    func test_wholeEpisodeResolvedPlay_suppressesExactEventBeforeSourceRefresh_andStopWins() async throws {
        let suppressionGate = TranscriptTestGate()
        try await withCanonicalPlaybackFixture(played: true, discoverySuppressionWillCommit: {
            await suppressionGate.hold()
        }) { f in
            let feed = f.podcast.url
            let otherFeed = "https://other.example/feed"
            let otherPodcast = Podcast(url: otherFeed, title: "Other feed")
            f.container.mainContext.insert(otherPodcast)
            try f.container.mainContext.save()
            f.podcasts.subscriptions.append(otherPodcast)
            let guid = "resolved-\(UUID().uuidString)"
            func feedResult(_ url: String, audio: String) -> FeedFetchResult {
                var parsed = ParsedPodcast(); parsed.title = "Resolved discovery"
                var row = ParsedEpisode(); row.guid = guid; row.title = guid; row.audioUrl = audio
                return FeedFetchResult(url: url, authHeader: nil, parsed: parsed, episodes: [row])
            }
            let owner = try XCTUnwrap(f.podcasts.discoveryOwnerKey)
            let seed = SyncStore(container: f.container)
            let seeded = await seed.applyFeedResults([
                feedResult(feed, audio: "https://one.example/resolved.mp3"),
                feedResult(otherFeed, audio: "https://other.example/resolved.mp3")
            ], discoveryOwner: owner)
            XCTAssertTrue(seeded.persisted)
            let initial = await seed.pendingEpisodeWork(owner: owner, limit: 100)
            let target = try XCTUnwrap(initial.first { $0.feedURL == feed && $0.episodeGUID == guid })
            let twin = try XCTUnwrap(initial.first { $0.feedURL == otherFeed && $0.episodeGUID == guid })
            f.container.mainContext.refreshAllFromStore()
            let discoveredRows = try f.container.mainContext.fetch(FetchDescriptor<Episode>())
            guard let discovered = discoveredRows.first(where: {
                $0.persistentModelID == target.episodeID
            }) else { XCTFail("exact feed episode must materialize"); return }
            discovered.isPlayed = true
            XCTAssertTrue(f.container.mainContext.safeSave())
            guard let item = QueueItem.from(episode: discovered) else { XCTFail("episode must project"); return }
            let snapshot = PlaybackEpisodeSnapshot(queueItem: item)
            let sourceGate = TranscriptTestGate()
            defer { suppressionGate.open(); sourceGate.open() }
            f.audio.refreshLocalAudioSources = { await sourceGate.hold() }
            let request = Task { await f.player.playResolvedEpisode(snapshot) }

            let parkedAtSuppression = await transcriptPoll("resolved play suppression entry") {
                suppressionGate.arrived
            }
            XCTAssertTrue(parkedAtSuppression,
                          "resolved Siri/whole-episode play reserves and enters real discovery suppression")
            XCTAssertFalse(discovered.isInteracted)
            XCTAssertTrue(discovered.isPlayed)
            XCTAssertTrue(f.actualAssetURLs.isEmpty)
            suppressionGate.open()
            let parkedAtSource = await transcriptPoll("resolved local source refresh") { sourceGate.arrived }
            XCTAssertTrue(parkedAtSource)
            if parkedAtSource {
                let during = await seed.pendingEpisodeWork(owner: owner, limit: 100)
                if let settledTarget = during.first(where: { $0.episodeID == target.episodeID }) {
                    XCTAssertEqual(settledTarget.work.queue, .suppressed)
                    XCTAssertEqual(settledTarget.work.download, .suppressed)
                    XCTAssertEqual(settledTarget.work.notification, .pending)
                } else { XCTFail("exact event remains addressable after suppression") }
                XCTAssertEqual(during.first { $0.episodeID == twin.episodeID }, twin,
                               "same GUID in another feed remains independent")
                f.audio.stop()
                sourceGate.open()
            }
            suppressionGate.open()
            sourceGate.open()
            let accepted = await request.value
            await f.drainHandoff()
            XCTAssertFalse(accepted, "a Stop during source resolution defeats this older listener reservation")
            XCTAssertNil(f.audio.currentItem)
            XCTAssertTrue(f.actualAssetURLs.isEmpty, "superseded resolved playback never reaches the engine")
            XCTAssertFalse(discovered.isInteracted)
            XCTAssertTrue(discovered.isPlayed)
        }
    }

}
