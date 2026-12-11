import XCTest
@testable import YourPods

@MainActor
final class TranscriptPlaybackCollisionTests: XCTestCase {
    func test_currentAndEveryQueueItemAreCheckedBeforeAcceptingSharedGUID() {
        let target = transcriptItem()
        let other = transcriptItem(feed: "https://other.example/feed")
        let unknown = transcriptItem(feed: "")
        let unrelated = transcriptItem(id: "different", feed: "")
        let cases: [(QueueItem?, [QueueItem], Bool)] = [
            (nil, [], true), (target, [unrelated], true), (unrelated, [target], true),
            (other, [], false), (unknown, [], false), (nil, [other], false),
            (nil, [unknown], false), (target, [unrelated, other], false)
        ]
        for (current, queue, expected) in cases {
            XCTAssertEqual(TranscriptPlaybackCollisionPolicy.permits(target, current: current, queue: queue), expected)
        }
    }

    func test_rejectedCollisionDoesNotMutatePlaybackOrQueue() async throws {
        for isCurrent in [false, true] {
            for feed in ["https://other.example/feed", ""] {
                try await withCanonicalPlaybackFixture(played: true) { f in
                    await f.armExistingClipAndQueue()
                    let collision = transcriptItem(feed: feed)
                    if isCurrent { f.audio.currentItem = collision }
                    else { f.audio.replaceQueue(f.audio.queue + [collision]) }
                    let snapshot = try await f.snapshot()
                    let before = f.captureObservableState()
                    XCTAssertFalse(f.player.playTranscriptResult(snapshot, at: 42.75, localAudio: .missing))
                    await f.drainHandoff()
                    XCTAssertEqual(f.captureObservableState(), before)
                    XCTAssertTrue(f.episode.isPlayed)
                    XCTAssertFalse(f.episode.isInteracted)
                    XCTAssertTrue(f.actualAssetURLs.isEmpty)
                    XCTAssertTrue(f.settingsObservations.isEmpty)
                    await f.drainRelisten()
                    let full = await f.spy.uncompletedGUIDs.filter { $0 != "barrier" }
                    let actions = await f.spy.newActionGUIDs.filter { $0 != "barrier" }
                    XCTAssertTrue(full.isEmpty)
                    XCTAssertTrue(actions.isEmpty)
                }
            }
        }
    }

    func test_wholeEpisodeSnapshotRejectsSameGUIDFromAnotherFeedBeforeRelisten() async throws {
        try await withCanonicalPlaybackFixture(played: true) { f in
            await f.armExistingClipAndQueue()
            f.audio.replaceQueue(f.audio.queue + [transcriptItem(feed: "https://other.example/feed")])
            let snapshot = try await f.snapshot()
            let before = f.captureObservableState()
            let accepted = await f.player.playResolvedEpisode(snapshot)
            XCTAssertFalse(accepted)
            await f.drainHandoff()
            XCTAssertEqual(f.captureObservableState(), before)
            XCTAssertTrue(f.episode.isPlayed)
            XCTAssertFalse(f.episode.isInteracted)
        }
    }

    func test_collisionArrivingBeforeDeferredTaskRejectsBeforePreparation() async throws {
        try await withCanonicalPlaybackFixture(played: true) { f in
            await f.armExistingClipAndQueue()
            let snapshot = try await f.snapshot()
            XCTAssertTrue(f.player.playTranscriptResult(snapshot, at: 42.75, localAudio: .missing))
            f.audio.replaceQueue(f.audio.queue + [transcriptItem(feed: "https://other.example/feed")])
            let before = f.captureObservableState()
            await f.drainHandoff()
            XCTAssertEqual(f.captureObservableState(), before)
            XCTAssertTrue(f.actualAssetURLs.isEmpty)
            XCTAssertTrue(f.settingsObservations.isEmpty)
        }
    }
}
