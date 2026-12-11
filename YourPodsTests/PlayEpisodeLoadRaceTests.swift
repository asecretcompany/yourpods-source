import XCTest
@testable import YourPods

// MARK: - Overlapping playEpisode loads

/// `playEpisode` assigns `currentItem` before it suspends (URL resolution, seek) and swaps
/// the `AVQueuePlayer` item after. Two overlapping calls therefore interleave: the last one
/// to *assign* wins `currentItem`, the last one to *resume* wins the player — and those can
/// be different calls.
///
/// The field report this came from: an episode added from search (streamed, so it sits in a
/// redirect HEAD) overlapped with Pro sync adopting the server's now-playing episode
/// (downloaded, so it skips resolution entirely and finishes first). The player held the
/// search episode while `currentItem` held the subscribed one, so the audio was one episode
/// and the progress writes, the now-playing push and the whole mini player were the other's.
@MainActor
final class PlayEpisodeLoadRaceTests: XCTestCase {

    // MARK: - Fixtures

    private func makeItem(id: String, audioUrl: String, positionSeconds: Int = 0) -> QueueItem {
        QueueItem(
            id: id,
            title: "Episode \(id)",
            podcastTitle: "Podcast \(id)",
            audioUrl: audioUrl,
            artworkUrl: nil,
            durationSeconds: 1800,
            positionSeconds: positionSeconds,
            podcastUrl: "https://example.com/\(id)/feed.xml",
            pubDate: nil
        )
    }

    // MARK: - Scenario: the two-load interleave

    /// Scenario: streamed load starts first and is still resolving when a second load
    /// (no resolution step) runs to completion. Whichever episode wins, `currentItem` and
    /// the loaded asset must name the SAME one.
    func test_currentItemMatchesLoadedAsset_whenASlowLoadIsOvertakenByALaterOne() async {
        let resolver = GatedURLResolver()
        let manager = AudioManager(urlResolver: resolver)

        let streamed = makeItem(id: "search-episode", audioUrl: "https://cdn.example.com/new.mp3")
        let downloaded = makeItem(id: "subscribed-episode", audioUrl: "https://cdn.example.com/old.mp3")

        await resolver.hold(streamed.audioUrl)

        // The user's tap. Suspends in redirect resolution and stays there.
        let firstLoad = Task { await manager.playEpisode(streamed) }
        await resolver.waitUntilHolding(streamed.audioUrl)

        // Pro sync adopting the server's now-playing episode, mid-flight.
        await manager.playEpisode(downloaded, preserveCurrent: false, autoPlay: false)

        // The redirect finally answers; the first load resumes into a player that has
        // moved on without it.
        await resolver.release(streamed.audioUrl)
        _ = await firstLoad.value

        XCTAssertEqual(
            manager.currentItem?.audioUrl,
            manager.testableLoadedAssetUrl(),
            "currentItem names '\(manager.currentItem?.title ?? "nil")' but the player is loaded with a different asset — every progress write and now-playing push will be attributed to the wrong episode"
        )
    }

    /// The newer load owns the player: a superseded load must not swap its asset in behind
    /// the one that overtook it. (Same interleave as above, stated as the ownership rule
    /// rather than the consistency invariant, so a fix that merely re-assigns `currentItem`
    /// from the losing load can't satisfy it.)
    func test_supersededLoadDoesNotReplaceTheNewerEpisode() async {
        let resolver = GatedURLResolver()
        let manager = AudioManager(urlResolver: resolver)

        let streamed = makeItem(id: "search-episode", audioUrl: "https://cdn.example.com/new.mp3")
        let downloaded = makeItem(id: "subscribed-episode", audioUrl: "https://cdn.example.com/old.mp3")

        await resolver.hold(streamed.audioUrl)
        let firstLoad = Task { await manager.playEpisode(streamed) }
        await resolver.waitUntilHolding(streamed.audioUrl)

        await manager.playEpisode(downloaded, preserveCurrent: false, autoPlay: false)

        await resolver.release(streamed.audioUrl)
        _ = await firstLoad.value

        XCTAssertEqual(manager.currentItem?.id, downloaded.id, "the later load should own currentItem")
        XCTAssertEqual(
            manager.testableLoadedAssetUrl(),
            downloaded.audioUrl,
            "the superseded load swapped its asset into the player after being overtaken"
        )
    }

    /// EDGE: a superseded load must not leave the buffering flag stuck on. `isBuffering`
    /// gates the now-playing rate (`nowPlayingRate`), so a load that abandons without
    /// clearing it leaves the lock screen reporting a paused rate over playing audio.
    func test_EDGE_supersededLoadLeavesBufferingOwnedByTheWinner() async {
        let resolver = GatedURLResolver()
        let manager = AudioManager(urlResolver: resolver)

        let streamed = makeItem(id: "search-episode", audioUrl: "https://cdn.example.com/new.mp3")
        let downloaded = makeItem(id: "subscribed-episode", audioUrl: "https://cdn.example.com/old.mp3")

        await resolver.hold(streamed.audioUrl)
        let firstLoad = Task { await manager.playEpisode(streamed) }
        await resolver.waitUntilHolding(streamed.audioUrl)

        await manager.playEpisode(downloaded, preserveCurrent: false, autoPlay: false)
        await resolver.release(streamed.audioUrl)
        _ = await firstLoad.value

        XCTAssertFalse(
            manager.isInEpisodeTransition,
            "the winning load finished, so no episode transition should still be in progress"
        )
    }

    /// EDGE: a superseded load that ends in the invalid-URL bail must not clear the
    /// transition flag — the load that overtook it is still using it. Everything that defers
    /// to `isInEpisodeTransition` (now-playing reconciliation, `syncProgress`) would read
    /// "idle" over a player that is mid-load, which is the exact window this whole fix exists
    /// to close.
    func test_EDGE_supersededLoadFailingItsUrlDoesNotClearTheWinnersTransition() async {
        let resolver = GatedURLResolver()
        let manager = AudioManager(urlResolver: resolver)

        let doomed = makeItem(id: "doomed-episode", audioUrl: "https://cdn.example.com/doomed.mp3")
        let winner = makeItem(id: "winning-episode", audioUrl: "https://cdn.example.com/winner.mp3")

        // The doomed load resolves to something URL(string:) rejects, but only after the
        // second load has taken over.
        await resolver.hold(doomed.audioUrl)
        await resolver.stub(doomed.audioUrl, resolvesTo: "")
        let doomedLoad = Task { await manager.playEpisode(doomed) }
        await resolver.waitUntilHolding(doomed.audioUrl)

        await resolver.hold(winner.audioUrl)
        let winningLoad = Task { await manager.playEpisode(winner) }
        await resolver.waitUntilHolding(winner.audioUrl)

        await resolver.release(doomed.audioUrl)
        _ = await doomedLoad.value

        XCTAssertTrue(
            manager.isInEpisodeTransition,
            "the superseded load cleared the transition flag while the load that overtook it was still resolving"
        )

        await resolver.release(winner.audioUrl)
        _ = await winningLoad.value

        XCTAssertFalse(manager.isInEpisodeTransition, "the winning load finished — the flag is its to clear")
        XCTAssertEqual(manager.currentItem?.id, winner.id)
    }

    /// A single load is unaffected — the guard must not break the ordinary path.
    func test_singleLoad_leavesCurrentItemAndAssetAgreeing() async {
        let resolver = GatedURLResolver()
        let manager = AudioManager(urlResolver: resolver)
        let item = makeItem(id: "only-episode", audioUrl: "https://cdn.example.com/only.mp3")

        await manager.playEpisode(item, preserveCurrent: false, autoPlay: false)

        XCTAssertEqual(manager.currentItem?.id, item.id)
        XCTAssertEqual(manager.testableLoadedAssetUrl(), item.audioUrl)
        XCTAssertFalse(manager.isInEpisodeTransition)
    }
}
