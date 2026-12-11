import XCTest
import MediaPlayer
@testable import YourPods

/// `MPMediaItemArtwork`'s request handler is a block MediaPlayer calls on its own queue, and the
/// block is not `NS_SWIFT_SENDABLE` (MPMediaItem.h). Written inside `AudioManager` (`@MainActor`),
/// a plain closure inherits main-actor isolation, and Swift 6 mode (SE-0423) then traps at runtime
/// when that block runs off the main thread: `BUG IN CLIENT OF LIBDISPATCH: Block was expected to
/// execute on queue [com.apple.main-thread]`, SIGTRAP, a killed test host. Found when the iOS app
/// moved to Swift 6: the full Smoke plan wedged `xcodebuild` four times.
@MainActor
final class NowPlayingArtworkHandlerTests: XCTestCase {

    override func setUp() async throws {
        // The Now Playing center is process-global: start clean so the artwork read below is this
        // test's own.
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    func test_nowPlayingArtworkHandler_runsOffTheMainThread_withoutTrapping() async {
        let manager = AudioManager()
        manager.networkMonitor = MockNetworkMonitor(isConnected: false)
        // No cached or fetchable artwork: `AudioManager` applies its placeholder, through the same
        // `MPMediaItemArtwork` construction every artwork goes through.
        await manager.playEpisode(QueueItem(
            id: "artwork-handler-ep", title: "Episode", podcastTitle: "Podcast",
            audioUrl: "https://unreachable.invalid/episode.mp3", artworkUrl: nil,
            durationSeconds: 1800, positionSeconds: 0,
            podcastUrl: "https://example.com/feed", pubDate: nil))

        let applied = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] != nil
        }, object: nil)
        await fulfillment(of: [applied], timeout: 10)
        guard let artwork = MPNowPlayingInfoCenter.default()
            .nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork else {
            return XCTFail("no artwork reached the Now Playing center")
        }

        // `image(at:)` runs the request handler on the calling thread. Call it the way MediaPlayer
        // does: from a queue that is not main.
        // Concurrency-safety: `artwork` is only read, by this one block, while the test awaits it.
        nonisolated(unsafe) let queuedArtwork = artwork
        let produced: Bool = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: queuedArtwork.image(at: CGSize(width: 30, height: 30)) != nil)
            }
        }
        XCTAssertTrue(produced, "the handler must hand back the image when MediaPlayer asks off the main thread")
    }
}
